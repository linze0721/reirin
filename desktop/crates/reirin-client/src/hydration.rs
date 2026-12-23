//! Pure, sequential materialization of explicit blob-backed RPC results.
//!
//! The transport owns the original descriptor and its delivery lease. This module
//! only copies small reference metadata; buffers grow when an admitted job appends
//! a chunk. A successful append consumes the borrowed chunk completely, allowing
//! its lease to be released immediately, before requesting the next chunk.

use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde_json::{Value, json};

use crate::{Error, Result};

const CHUNK_BYTES: usize = 192 * 1024;
const MAX_HYDRATION_BLOB_BYTES: usize = 64 * 1024 * 1024;
const MAX_INITIAL_CAPACITY: usize = 16 * 1024 * 1024;
const DETAIL_FIELDS: [(&str, &str, &str); 3] = [
    ("output", "output_blob", "text/plain"),
    ("raw_input", "raw_input_blob", "application/json"),
    ("raw_result", "raw_result_blob", "text/plain"),
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ResponseKind {
    Attach,
    ChildSnapshot,
    /// `_reirin/session/background_snapshot`: inline `{turn_id, seq, blocks}`.
    BackgroundSnapshot,
    BlockDetail,
    /// `_reirin/interaction/file_review`: inline `lines`, or one `review_blob`.
    FileReview,
}

#[derive(Debug)]
pub(crate) enum Hydrated {
    /// Attach retains its descriptor separately; child and background replies
    /// become this value.
    Snapshot(Value),
    /// Move these strings into the original detail and remove their ref fields.
    Detail(Vec<DetailReplacement>),
    /// The blob body is the inline review object; it replaces the descriptor.
    Review(Value),
}

#[derive(Debug)]
pub(crate) struct DetailReplacement {
    pub(crate) inline_field: &'static str,
    pub(crate) blob_field: &'static str,
    pub(crate) text: String,
}

#[derive(Debug)]
struct Resource {
    blob_id: String,
    size: usize,
    replacement: Option<(&'static str, &'static str)>,
    bytes: Vec<u8>,
}

#[derive(Debug)]
pub(crate) struct Job {
    kind: ResponseKind,
    target_id: Option<String>,
    snapshot_seq: Option<u64>,
    resources: Vec<Resource>,
    active: usize,
    failed: bool,
}

/// Detect a descriptor without moving or cloning its result or allocating a
/// resource-sized buffer. Explicit references are accepted at every size.
pub(crate) fn begin(
    kind: ResponseKind,
    descriptor: &Value,
    expected_target: Option<&str>,
) -> Result<Option<Job>> {
    let object = descriptor
        .as_object()
        .ok_or_else(|| invalid("result must be an object"))?;
    match kind {
        ResponseKind::Attach | ResponseKind::ChildSnapshot => {
            let target_field = if kind == ResponseKind::Attach {
                "session_id"
            } else {
                "child_session_id"
            };
            // Attach always carries its resolved id, including inline/replay.
            let attach_target = if kind == ResponseKind::Attach {
                let target = required_id(descriptor, target_field)?;
                check_target(target, expected_target)?;
                Some(target)
            } else {
                None
            };
            let Some(reference) = object.get("snapshot_blob") else {
                if object.contains_key("snapshot_seq")
                    || (kind == ResponseKind::ChildSnapshot
                        && object.contains_key("child_session_id"))
                {
                    return Err(invalid("incomplete snapshot blob descriptor"));
                }
                if kind == ResponseKind::ChildSnapshot
                    && let Some(expected) = expected_target
                {
                    let actual = descriptor
                        .get("session")
                        .and_then(|session| session.get("session_id"))
                        .and_then(Value::as_str)
                        .ok_or_else(|| invalid("inline child snapshot has no session id"))?;
                    check_target(actual, Some(expected))?;
                }
                return Ok(None);
            };
            let inline_field = if kind == ResponseKind::Attach {
                "snapshot"
            } else {
                "session"
            };
            if object.contains_key(inline_field) {
                return Err(invalid("snapshot and snapshot_blob are mutually exclusive"));
            }
            let target = match attach_target {
                Some(target) => target,
                None => {
                    let target = required_id(descriptor, target_field)?;
                    check_target(target, expected_target)?;
                    target
                }
            };
            let seq = descriptor
                .get("snapshot_seq")
                .and_then(Value::as_u64)
                .ok_or_else(|| invalid("snapshot_seq must be an unsigned integer"))?;
            let resource = resource(reference, "application/json", None)?;
            Ok(Some(Job {
                kind,
                target_id: Some(target.to_owned()),
                snapshot_seq: Some(seq),
                resources: vec![resource],
                active: 0,
                failed: false,
            }))
        }
        ResponseKind::BackgroundSnapshot => {
            // Both forms carry the turn id, so it is checked before dispatch.
            let target = required_id(descriptor, "turn_id")?;
            check_target(target, expected_target)?;
            let Some(reference) = object.get("snapshot_blob") else {
                if object.contains_key("snapshot_seq") {
                    return Err(invalid("incomplete snapshot blob descriptor"));
                }
                return Ok(None);
            };
            if object.contains_key("blocks") || object.contains_key("seq") {
                return Err(invalid(
                    "inline background snapshot and snapshot_blob are mutually exclusive",
                ));
            }
            let seq = descriptor
                .get("snapshot_seq")
                .and_then(Value::as_u64)
                .ok_or_else(|| invalid("snapshot_seq must be an unsigned integer"))?;
            Ok(Some(Job {
                kind,
                target_id: Some(target.to_owned()),
                snapshot_seq: Some(seq),
                resources: vec![resource(reference, "application/json", None)?],
                active: 0,
                failed: false,
            }))
        }
        ResponseKind::BlockDetail => {
            let mut resources = Vec::new();
            for (inline, blob, mime) in DETAIL_FIELDS {
                let inline_value = object.get(inline);
                if let Some(reference) = object.get(blob) {
                    if inline_value.is_some() {
                        return Err(invalid(format_args!(
                            "{inline} and {blob} are mutually exclusive"
                        )));
                    }
                    resources.push(resource(reference, mime, Some((inline, blob)))?);
                } else if inline_value.is_some_and(|value| !value.is_string()) {
                    return Err(invalid(format_args!("{inline} must be a string")));
                }
            }
            if resources.is_empty() {
                return Ok(None);
            }
            Ok(Some(Job {
                kind,
                target_id: None,
                snapshot_seq: None,
                resources,
                active: 0,
                failed: false,
            }))
        }
        ResponseKind::FileReview => {
            let Some(reference) = object.get("review_blob") else {
                if !object.get("lines").is_some_and(Value::is_array) {
                    return Err(invalid("inline file review needs a lines array"));
                }
                return Ok(None);
            };
            if object.contains_key("lines") {
                return Err(invalid("lines and review_blob are mutually exclusive"));
            }
            Ok(Some(Job {
                kind,
                target_id: None,
                snapshot_seq: None,
                resources: vec![resource(reference, "application/json", None)?],
                active: 0,
                failed: false,
            }))
        }
    }
}

impl Job {
    pub(crate) fn kind(&self) -> ResponseKind {
        self.kind
    }

    pub(crate) fn target_id(&self) -> Option<&str> {
        self.target_id.as_deref()
    }

    pub(crate) fn snapshot_seq(&self) -> Option<u64> {
        self.snapshot_seq
    }

    /// Parameters for the next same-connection `_reirin/blob/get` request.
    pub(crate) fn next_params(&self) -> Option<Value> {
        if self.failed {
            return None;
        }
        self.resources.get(self.active).map(|resource| {
            json!({"blob_id":resource.blob_id,"offset":resource.bytes.len(),"length":CHUNK_BYTES})
        })
    }

    /// Decode directly into the active resource. `true` means all resources have
    /// reached a size-matching EOF, not merely the current detail field.
    pub(crate) fn append(&mut self, chunk: &Value) -> Result<bool> {
        if self.failed {
            return Err(invalid("job has already failed"));
        }
        let result = self.append_chunk(chunk);
        if result.is_err() {
            self.failed = true;
            // Invalid chunks cannot be retried against a partially changed buffer.
            self.resources.clear();
        }
        result
    }

    fn append_chunk(&mut self, chunk: &Value) -> Result<bool> {
        let resource = self
            .resources
            .get_mut(self.active)
            .ok_or_else(|| invalid("chunk received after completion"))?;
        let data = chunk
            .get("data_b64")
            .and_then(Value::as_str)
            .ok_or_else(|| invalid("blob chunk has no string data_b64"))?;
        let eof = chunk
            .get("eof")
            .and_then(Value::as_bool)
            .ok_or_else(|| invalid("blob chunk has no boolean eof"))?;
        if data.len() > CHUNK_BYTES / 3 * 4 {
            return Err(invalid("blob chunk exceeds requested length"));
        }
        if data.len() % 4 != 0 {
            return Err(invalid("invalid padded base64 chunk length"));
        }
        // STANDARD is padded base64. Compute the exact size before decoding so
        // untrusted chunks cannot grow the buffer beyond the declared resource.
        // The decoder still validates the alphabet, padding and trailing bits.
        let padding = data
            .as_bytes()
            .iter()
            .rev()
            .take(2)
            .take_while(|byte| **byte == b'=')
            .count();
        let decoded = data.len() / 4 * 3 - padding;
        let before = resource.bytes.len();
        if decoded > resource.size - before {
            return Err(invalid("blob chunk exceeds declared size"));
        }
        let after = before + decoded;
        if decoded == 0 && !eof {
            return Err(invalid("empty non-final blob chunk"));
        }
        if eof != (after == resource.size) {
            return Err(invalid("blob EOF does not match declared size"));
        }
        if resource.bytes.is_empty() && resource.bytes.capacity() == 0 && resource.size > 0 {
            resource.bytes = Vec::with_capacity(resource.size.min(MAX_INITIAL_CAPACITY));
        }
        STANDARD
            .decode_vec(data, &mut resource.bytes)
            .map_err(|error| invalid(format_args!("invalid base64 chunk: {error}")))?;
        if resource.bytes.len() != after {
            return Err(invalid("decoded chunk size mismatch"));
        }
        if eof {
            self.active += 1;
        }
        Ok(self.active == self.resources.len())
    }

    /// UTF-8 is validated only after all chunks, so code points may span chunks.
    /// Snapshot JSON is parsed exactly once; detail strings are never JSON parsed.
    pub(crate) fn finish(self) -> Result<Hydrated> {
        if self.failed {
            return Err(invalid("job has already failed"));
        }
        if self.active != self.resources.len() {
            return Err(invalid("cannot finish an incomplete blob"));
        }
        match self.kind {
            ResponseKind::Attach | ResponseKind::ChildSnapshot => {
                let resource = self
                    .resources
                    .into_iter()
                    .next()
                    .ok_or_else(|| invalid("snapshot resource is missing"))?;
                let text = std::str::from_utf8(&resource.bytes)
                    .map_err(|error| invalid(format_args!("snapshot is not UTF-8: {error}")))?;
                let snapshot: Value = serde_json::from_str(text)?;
                let target = snapshot
                    .get("session")
                    .and_then(|session| session.get("session_id"))
                    .and_then(Value::as_str);
                if target != self.target_id.as_deref() {
                    return Err(invalid("snapshot session id differs from descriptor"));
                }
                if snapshot.get("seq").and_then(Value::as_u64) != self.snapshot_seq {
                    return Err(invalid("snapshot sequence differs from descriptor"));
                }
                Ok(Hydrated::Snapshot(snapshot))
            }
            ResponseKind::BackgroundSnapshot => {
                let resource = self
                    .resources
                    .into_iter()
                    .next()
                    .ok_or_else(|| invalid("snapshot resource is missing"))?;
                let snapshot: Value = serde_json::from_slice(&resource.bytes)?;
                if snapshot.get("turn_id").and_then(Value::as_str) != self.target_id.as_deref() {
                    return Err(invalid("snapshot turn id differs from descriptor"));
                }
                if snapshot.get("seq").and_then(Value::as_u64) != self.snapshot_seq {
                    return Err(invalid("snapshot sequence differs from descriptor"));
                }
                Ok(Hydrated::Snapshot(snapshot))
            }
            ResponseKind::BlockDetail => {
                let replacements = self
                    .resources
                    .into_iter()
                    .map(|resource| {
                        let (inline_field, blob_field) = resource
                            .replacement
                            .ok_or_else(|| invalid("detail field metadata is missing"))?;
                        let text = String::from_utf8(resource.bytes).map_err(|error| {
                            invalid(format_args!("{inline_field} is not UTF-8: {error}"))
                        })?;
                        Ok(DetailReplacement {
                            inline_field,
                            blob_field,
                            text,
                        })
                    })
                    .collect::<Result<Vec<_>>>()?;
                Ok(Hydrated::Detail(replacements))
            }
            ResponseKind::FileReview => {
                let resource = self
                    .resources
                    .into_iter()
                    .next()
                    .ok_or_else(|| invalid("review resource is missing"))?;
                let review: Value = serde_json::from_slice(&resource.bytes)?;
                if !review.get("lines").is_some_and(Value::is_array) {
                    return Err(invalid("file review blob needs a lines array"));
                }
                Ok(Hydrated::Review(review))
            }
        }
    }
}

fn resource(
    reference: &Value,
    expected_mime: &str,
    replacement: Option<(&'static str, &'static str)>,
) -> Result<Resource> {
    let blob_id = required_id(reference, "blob_id")?;
    if reference.get("mime_type").and_then(Value::as_str) != Some(expected_mime) {
        return Err(invalid(format_args!("blob MIME must be {expected_mime}")));
    }
    let size = reference
        .get("size")
        .and_then(Value::as_u64)
        .ok_or_else(|| invalid("blob size must be an unsigned integer"))?;
    let size =
        usize::try_from(size).map_err(|_| invalid("blob size does not fit this platform"))?;
    if size > MAX_HYDRATION_BLOB_BYTES {
        return Err(invalid(format_args!(
            "blob size {size} exceeds {} MiB limit",
            MAX_HYDRATION_BLOB_BYTES / (1024 * 1024)
        )));
    }
    if reference
        .get("name")
        .is_some_and(|name| !name.is_null() && !name.is_string())
    {
        return Err(invalid("blob name must be a string"));
    }
    Ok(Resource {
        blob_id: blob_id.to_owned(),
        size,
        replacement,
        bytes: Vec::new(),
    })
}

fn required_id<'a>(value: &'a Value, field: &str) -> Result<&'a str> {
    value
        .get(field)
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())
        .ok_or_else(|| invalid(format_args!("{field} must be a nonempty string")))
}

fn check_target(actual: &str, expected: Option<&str>) -> Result<()> {
    if expected.is_some_and(|expected| expected != actual) {
        return Err(invalid(
            "descriptor session id differs from requested target",
        ));
    }
    Ok(())
}

fn invalid(message: impl std::fmt::Display) -> Error {
    Error::Protocol(format!("large payload hydration: {message}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn blob(id: &str, mime: &str, size: usize) -> Value {
        json!({"blob_id":id,"mime_type":mime,"size":size,"name":"payload"})
    }

    fn chunk(bytes: &[u8], eof: bool) -> Value {
        json!({"data_b64":STANDARD.encode(bytes),"eof":eof})
    }

    fn snapshot() -> Value {
        json!({"session":{"session_id":"s"},"seq":7,"blocks":[{"text":"λ\ntext"}]})
    }

    fn descriptor(kind: ResponseKind, size: usize) -> Value {
        let mut result = json!({"snapshot_seq":7,
            "snapshot_blob":blob("snapshot", "application/json", size)});
        let key = match kind {
            ResponseKind::Attach => "session_id",
            ResponseKind::ChildSnapshot => "child_session_id",
            ResponseKind::BackgroundSnapshot
            | ResponseKind::BlockDetail
            | ResponseKind::FileReview => panic!("not a session snapshot kind"),
        };
        result[key] = json!("s");
        result
    }

    fn snapshot_kinds() -> [ResponseKind; 2] {
        [ResponseKind::Attach, ResponseKind::ChildSnapshot]
    }

    fn hydrate_snapshot(kind: ResponseKind, bytes: &[u8]) -> Result<Hydrated> {
        let descriptor = descriptor(kind, bytes.len());
        let mut job = begin(kind, &descriptor, Some("s"))?.unwrap();
        job.append(&chunk(bytes, true))?;
        job.finish()
    }

    #[test]
    fn inline_and_replayed_results_need_no_job() {
        for value in [
            json!({"session_id":"s","snapshot":snapshot(),"crew":{"xp":1}}),
            json!({"session_id":"s","replay_from":7}),
        ] {
            assert!(
                begin(ResponseKind::Attach, &value, Some("s"))
                    .unwrap()
                    .is_none()
            );
        }
        assert!(
            begin(ResponseKind::ChildSnapshot, &snapshot(), Some("s"))
                .unwrap()
                .is_none()
        );
        let inline = json!({"output":"inline","raw_input":" {not JSON} ","raw_result":"null"});
        assert!(
            begin(ResponseKind::BlockDetail, &inline, None)
                .unwrap()
                .is_none()
        );
        assert_eq!(inline["raw_input"], " {not JSON} ");
    }

    #[test]
    fn both_snapshot_kinds_materialize_from_actual_decoded_offsets() {
        let expected = snapshot();
        let bytes = serde_json::to_vec(&expected).unwrap();
        for kind in snapshot_kinds() {
            let descriptor = descriptor(kind, bytes.len());
            let mut job = begin(kind, &descriptor, Some("s")).unwrap().unwrap();
            assert_eq!(job.kind(), kind);
            assert_eq!(job.target_id(), Some("s"));
            assert_eq!(job.snapshot_seq(), Some(7));
            let mut offset = 0;
            for part in bytes.chunks(3) {
                assert_eq!(
                    job.next_params(),
                    Some(json!({
                        "blob_id":"snapshot","offset":offset,"length":192 * 1024
                    }))
                );
                offset += part.len();
                let eof = offset == bytes.len();
                let mut response = chunk(part, eof);
                response["future_field"] = json!(true);
                assert_eq!(job.append(&response).unwrap(), eof);
            }
            assert!(job.next_params().is_none());
            let Hydrated::Snapshot(actual) = job.finish().unwrap() else {
                panic!("expected snapshot");
            };
            assert_eq!(actual, expected);
            assert!(descriptor.get("snapshot_blob").is_some());
            assert!(descriptor.get("snapshot").is_none());
        }
    }

    #[test]
    fn all_detail_fields_hydrate_sequentially_without_json_quoting() {
        let fields = [
            ("output", "output_blob", "text/plain", "out\nλ"),
            (
                "raw_input",
                "raw_input_blob",
                "application/json",
                "  {\"x\": [1]}\n",
            ),
            (
                "raw_result",
                "raw_result_blob",
                "text/plain",
                "\"result\"\n",
            ),
        ];
        let mut descriptor = json!({"other":{"preserved":true}});
        for (inline, reference, mime, text) in fields {
            descriptor[reference] = blob(inline, mime, text.len());
        }
        let mut job = begin(ResponseKind::BlockDetail, &descriptor, None)
            .unwrap()
            .unwrap();
        assert_eq!(job.kind(), ResponseKind::BlockDetail);
        assert_eq!(job.target_id(), None);
        assert_eq!(job.snapshot_seq(), None);
        for (index, (inline, _, _, text)) in fields.into_iter().enumerate() {
            assert_eq!(
                job.next_params(),
                Some(json!({
                    "blob_id":inline,"offset":0,"length":192 * 1024
                }))
            );
            let bytes = text.as_bytes();
            assert!(!job.append(&chunk(&bytes[..1], false)).unwrap());
            assert_eq!(job.next_params().unwrap()["offset"], 1);
            assert_eq!(job.append(&chunk(&bytes[1..], true)).unwrap(), index == 2);
        }
        let Hydrated::Detail(replacements) = job.finish().unwrap() else {
            panic!("expected detail replacements");
        };
        assert_eq!(replacements.len(), 3);
        for (replacement, (inline, reference, _, text)) in replacements.into_iter().zip(fields) {
            assert_eq!(replacement.inline_field, inline);
            assert_eq!(replacement.blob_field, reference);
            assert_eq!(replacement.text, text);
            let object = descriptor.as_object_mut().unwrap();
            object.remove(replacement.blob_field);
            object.insert(
                replacement.inline_field.into(),
                Value::String(replacement.text),
            );
        }
        assert_eq!(descriptor["raw_input"], "  {\"x\": [1]}\n");
        assert_eq!(descriptor["other"], json!({"preserved":true}));
        assert!(descriptor.get("output_blob").is_none());
    }

    #[test]
    fn mixed_inline_and_small_raw_input_ref_preserve_exact_non_json_text() {
        let text = "\t{not valid JSON}\n";
        let descriptor = json!({"output":"inline","raw_result":"inline result",
            "raw_input_blob":blob("input", "application/json", text.len())});
        let mut job = begin(ResponseKind::BlockDetail, &descriptor, None)
            .unwrap()
            .unwrap();
        assert!(job.append(&chunk(text.as_bytes(), true)).unwrap());
        let Hydrated::Detail(mut replacements) = job.finish().unwrap() else {
            panic!("expected detail replacements");
        };
        assert_eq!(replacements.len(), 1);
        let replacement = replacements.pop().unwrap();
        assert_eq!(replacement.inline_field, "raw_input");
        assert_eq!(replacement.text, text);
        assert_eq!(descriptor["output"], "inline");
        assert_eq!(descriptor["raw_result"], "inline result");
    }

    #[test]
    fn zero_size_detail_refs_still_require_final_chunks() {
        for (inline, reference, mime) in DETAIL_FIELDS {
            let mut descriptor = json!({});
            descriptor[reference] = blob("empty", mime, 0);
            let mut job = begin(ResponseKind::BlockDetail, &descriptor, None)
                .unwrap()
                .unwrap();
            assert_eq!(job.next_params().unwrap()["offset"], 0);
            assert!(job.append(&chunk(b"", true)).unwrap());
            let Hydrated::Detail(replacements) = job.finish().unwrap() else {
                panic!("expected detail replacements");
            };
            assert_eq!(replacements[0].inline_field, inline);
            assert_eq!(replacements[0].text, "");
        }
        for kind in snapshot_kinds() {
            assert!(hydrate_snapshot(kind, b"").is_err());
        }
    }

    #[test]
    fn attach_requires_resolved_nonempty_matching_id_even_without_blob() {
        for value in [
            json!({}),
            json!({"session_id":""}),
            json!({"session_id":1}),
            json!({"session_id":"other"}),
        ] {
            assert!(
                begin(ResponseKind::Attach, &value, Some("s")).is_err(),
                "{value}"
            );
        }
    }

    #[test]
    fn malformed_snapshot_descriptors_are_not_inline_fallbacks() {
        for kind in snapshot_kinds() {
            let valid = descriptor(kind, 5);
            for missing in ["snapshot_seq", "snapshot_blob"] {
                let mut malformed = valid.clone();
                malformed.as_object_mut().unwrap().remove(missing);
                assert!(begin(kind, &malformed, Some("s")).is_err(), "{malformed}");
            }
            for seq in [Value::Null, json!(-1), json!("7"), json!(1.5)] {
                let mut malformed = valid.clone();
                malformed["snapshot_seq"] = seq;
                assert!(begin(kind, &malformed, Some("s")).is_err(), "{malformed}");
            }
            let mut mixed = valid.clone();
            mixed[if kind == ResponseKind::Attach {
                "snapshot"
            } else {
                "session"
            }] = snapshot();
            assert!(begin(kind, &mixed, Some("s")).is_err());
            assert!(begin(kind, &valid, Some("other")).is_err());
        }
        for target in [Value::Null, json!(""), json!(3)] {
            let mut child = descriptor(ResponseKind::ChildSnapshot, 5);
            child["child_session_id"] = target;
            assert!(begin(ResponseKind::ChildSnapshot, &child, None).is_err());
        }
    }

    #[test]
    fn invalid_blob_metadata_is_rejected_for_every_detail_field() {
        for (_, reference, mime) in DETAIL_FIELDS {
            let valid = blob("id", mime, 1);
            let mut invalid = vec![Value::Null, json!([])];
            for key in ["blob_id", "mime_type", "size"] {
                let mut missing = valid.clone();
                missing.as_object_mut().unwrap().remove(key);
                invalid.push(missing);
            }
            for (key, value) in [
                ("blob_id", json!("")),
                ("blob_id", json!(4)),
                ("mime_type", json!("application/octet-stream")),
                ("size", json!(-1)),
                ("size", json!(1.5)),
                ("size", json!("1")),
                ("name", json!(7)),
            ] {
                let mut malformed = valid.clone();
                malformed[key] = value;
                invalid.push(malformed);
            }
            for malformed in invalid {
                let mut descriptor = json!({});
                descriptor[reference] = malformed;
                assert!(
                    begin(ResponseKind::BlockDetail, &descriptor, None).is_err(),
                    "{descriptor}"
                );
            }
        }
        for kind in snapshot_kinds() {
            let mut wrong_mime = descriptor(kind, 1);
            wrong_mime["snapshot_blob"]["mime_type"] = json!("text/plain");
            assert!(begin(kind, &wrong_mime, Some("s")).is_err());
        }
    }

    #[test]
    fn field_pairs_are_exclusive_and_inline_detail_values_are_strings() {
        for (inline, reference, mime) in DETAIL_FIELDS {
            let mut mixed = json!({});
            mixed[inline] = json!("inline");
            mixed[reference] = blob("id", mime, 1);
            assert!(begin(ResponseKind::BlockDetail, &mixed, None).is_err());
            mixed.as_object_mut().unwrap().remove(reference);
            mixed[inline] = json!({"not":"a string"});
            assert!(begin(ResponseKind::BlockDetail, &mixed, None).is_err());
        }
        for kind in [
            ResponseKind::Attach,
            ResponseKind::ChildSnapshot,
            ResponseKind::BlockDetail,
        ] {
            assert!(begin(kind, &Value::Null, None).is_err());
        }
    }

    #[test]
    fn detail_utf8_code_points_may_cross_decoded_chunk_boundaries() {
        let text = "漢字かな\n";
        let bytes = text.as_bytes();
        for (inline, reference, mime) in DETAIL_FIELDS {
            let mut descriptor = json!({});
            descriptor[reference] = blob("utf8", mime, bytes.len());
            let mut job = begin(ResponseKind::BlockDetail, &descriptor, None)
                .unwrap()
                .unwrap();
            assert!(!job.append(&chunk(&bytes[..1], false)).unwrap());
            assert!(!job.append(&chunk(&bytes[1..4], false)).unwrap());
            assert!(job.append(&chunk(&bytes[4..], true)).unwrap());
            let Hydrated::Detail(replacements) = job.finish().unwrap() else {
                panic!("expected detail replacements");
            };
            assert_eq!(replacements[0].inline_field, inline);
            assert_eq!(replacements[0].text, text);
        }
    }

    #[test]
    fn invalid_chunks_poison_and_release_partial_resources() {
        let invalid = [
            chunk(b"abc", true), // exceeds declared size
            chunk(b"a", true),   // premature EOF
            chunk(b"ab", false), // exhausted size without EOF
            chunk(b"", false),   // no progress
            json!({"eof":true}),
            json!({"data_b64":"YWI="}),
            json!({"data_b64":5,"eof":true}),
            json!({"data_b64":"YWI=","eof":1}),
            json!({"data_b64":"!!I=","eof":true}),
            json!({"data_b64":"YQ","eof":true}),
            json!({"data_b64":"YWJ=","eof":true}), // noncanonical trailing bits
        ];
        for response in invalid {
            let descriptor = json!({"output_blob":blob("out", "text/plain", 2)});
            let mut job = begin(ResponseKind::BlockDetail, &descriptor, None)
                .unwrap()
                .unwrap();
            assert!(job.append(&response).is_err(), "{response}");
            assert!(job.next_params().is_none());
            assert!(job.append(&chunk(b"ab", true)).is_err());
            assert!(job.finish().is_err());
        }
        let descriptor = json!({"output_blob":blob("out", "text/plain", 3)});
        let mut job = begin(ResponseKind::BlockDetail, &descriptor, None)
            .unwrap()
            .unwrap();
        assert!(!job.append(&chunk(b"a", false)).unwrap());
        assert!(job.append(&json!({"data_b64":"!!I=","eof":true})).is_err());
        assert!(job.next_params().is_none());
        assert!(job.finish().is_err());
    }

    #[test]
    fn oversized_chunk_is_rejected() {
        let bytes = vec![b'x'; CHUNK_BYTES + 1];
        let descriptor = json!({"output_blob":blob("out", "text/plain", bytes.len())});
        let mut job = begin(ResponseKind::BlockDetail, &descriptor, None)
            .unwrap()
            .unwrap();
        assert!(job.append(&chunk(&bytes, true)).is_err());
    }

    #[test]
    fn incomplete_job_cannot_finish() {
        let descriptor = json!({"output_blob":blob("out", "text/plain", 3)});
        let job = begin(ResponseKind::BlockDetail, &descriptor, None)
            .unwrap()
            .unwrap();
        assert!(job.finish().is_err());
        let mut job = begin(ResponseKind::BlockDetail, &descriptor, None)
            .unwrap()
            .unwrap();
        assert!(!job.append(&chunk(b"a", false)).unwrap());
        assert_eq!(job.next_params().unwrap()["offset"], 1);
        assert!(job.finish().is_err());
        let bytes = serde_json::to_vec(&snapshot()).unwrap();
        for kind in snapshot_kinds() {
            let descriptor = self::descriptor(kind, bytes.len());
            let mut job = begin(kind, &descriptor, Some("s")).unwrap().unwrap();
            assert!(!job.append(&chunk(&bytes[..1], false)).unwrap());
            assert!(job.finish().is_err());
        }
    }

    #[test]
    fn completed_job_cannot_accept_another_chunk() {
        let descriptor = json!({"output_blob":blob("out", "text/plain", 1)});
        let mut job = begin(ResponseKind::BlockDetail, &descriptor, None)
            .unwrap()
            .unwrap();
        assert!(job.append(&chunk(b"x", true)).unwrap());
        assert!(job.append(&chunk(b"", true)).is_err());
        assert!(job.finish().is_err());
    }

    #[test]
    fn invalid_utf8_is_never_lossily_materialized() {
        for (_, reference, mime) in DETAIL_FIELDS {
            let mut descriptor = json!({});
            descriptor[reference] = blob("out", mime, 1);
            let mut job = begin(ResponseKind::BlockDetail, &descriptor, None)
                .unwrap()
                .unwrap();
            assert!(job.append(&chunk(&[0xff], true)).unwrap());
            assert!(job.finish().is_err());
        }
        for kind in snapshot_kinds() {
            assert!(hydrate_snapshot(kind, &[0xff]).is_err());
        }
    }

    #[test]
    fn snapshots_require_valid_json_exact_id_and_exact_sequence() {
        let invalid = [
            b"not JSON".as_slice(),
            b"{\"session\":".as_slice(),
            b"[]".as_slice(),
            br#"{"session":{"session_id":"other"},"seq":7}"#.as_slice(),
            br#"{"session":{"session_id":"s"},"seq":8}"#.as_slice(),
            br#"{"session":{"session_id":"s"},"seq":"7"}"#.as_slice(),
            br#"{"session":{"session_id":"s"}}"#.as_slice(),
            br#"{"seq":7}"#.as_slice(),
        ];
        for kind in snapshot_kinds() {
            for bytes in invalid {
                assert!(hydrate_snapshot(kind, bytes).is_err(), "{bytes:?}");
            }
        }
    }

    #[test]
    fn inline_file_review_needs_no_job_and_malformed_forms_are_rejected() {
        let inline = json!({"lines":[{"op":"addition","new_line":1,"text":"λ","elision_count":0}],
            "additions":1,"deletions":0});
        assert!(
            begin(ResponseKind::FileReview, &inline, None)
                .unwrap()
                .is_none()
        );
        let reference = blob("review", "application/json", 4);
        for malformed in [
            json!({}),
            json!({"lines":{}}),
            json!({"lines":[],"review_blob":reference}),
            json!({"review_blob":blob("review", "text/plain", 4)}),
            Value::Null,
        ] {
            assert!(
                begin(ResponseKind::FileReview, &malformed, None).is_err(),
                "{malformed}"
            );
        }
    }

    #[test]
    fn file_review_blob_materializes_the_inline_review_object_across_chunks() {
        let review = json!({"lines":[
            {"op":"deletion","old_line":1,"new_line":null,"text":"漢字","elision_count":0},
            {"op":"elision","old_line":null,"new_line":null,"text":"","elision_count":9}],
            "additions":0,"deletions":1});
        let bytes = serde_json::to_vec(&review).unwrap();
        let descriptor = json!({"review_blob":blob("review", "application/json", bytes.len())});
        let mut job = begin(ResponseKind::FileReview, &descriptor, None)
            .unwrap()
            .unwrap();
        assert_eq!(job.kind(), ResponseKind::FileReview);
        let split = bytes.len() / 2;
        assert!(!job.append(&chunk(&bytes[..split], false)).unwrap());
        assert_eq!(job.next_params().unwrap()["offset"], split);
        assert!(job.append(&chunk(&bytes[split..], true)).unwrap());
        let Hydrated::Review(actual) = job.finish().unwrap() else {
            panic!("expected review");
        };
        assert_eq!(actual, review);
        for body in [&b"{\"additions\":1}"[..], b"not json"] {
            let descriptor = json!({"review_blob":blob("review", "application/json", body.len())});
            let mut job = begin(ResponseKind::FileReview, &descriptor, None)
                .unwrap()
                .unwrap();
            assert!(job.append(&chunk(body, true)).unwrap());
            assert!(job.finish().is_err());
        }
    }

    #[test]
    fn background_snapshot_blob_materializes_the_inline_object_for_its_turn() {
        let inline = json!({"turn_id":"t1","seq":9,"blocks":[{"block_id":"b","text":"λ"}]});
        assert!(
            begin(ResponseKind::BackgroundSnapshot, &inline, Some("t1"))
                .unwrap()
                .is_none()
        );
        assert!(begin(ResponseKind::BackgroundSnapshot, &inline, Some("t2")).is_err());
        let bytes = serde_json::to_vec(&inline).unwrap();
        let descriptor = json!({"turn_id":"t1","snapshot_seq":9,
            "snapshot_blob":blob("background", "application/json", bytes.len())});
        let mut job = begin(ResponseKind::BackgroundSnapshot, &descriptor, Some("t1"))
            .unwrap()
            .unwrap();
        assert_eq!(job.kind(), ResponseKind::BackgroundSnapshot);
        assert_eq!(job.target_id(), Some("t1"));
        assert_eq!(job.snapshot_seq(), Some(9));
        let split = bytes.len() / 2;
        assert!(!job.append(&chunk(&bytes[..split], false)).unwrap());
        assert!(job.append(&chunk(&bytes[split..], true)).unwrap());
        let Hydrated::Snapshot(actual) = job.finish().unwrap() else {
            panic!("expected background snapshot");
        };
        assert_eq!(actual, inline);

        for malformed in [
            json!({"turn_id":"t1","snapshot_seq":9}),
            json!({"snapshot_seq":9,"snapshot_blob":blob("b", "application/json", 1)}),
            json!({"turn_id":"t1","snapshot_blob":blob("b", "application/json", 1)}),
            json!({"turn_id":"t1","snapshot_seq":9,"snapshot_blob":blob("b", "text/plain", 1)}),
            json!({"turn_id":"t1","snapshot_seq":9,"seq":9,
                "snapshot_blob":blob("b", "application/json", 1)}),
        ] {
            assert!(
                begin(ResponseKind::BackgroundSnapshot, &malformed, Some("t1")).is_err(),
                "{malformed}"
            );
        }
        for body in [
            json!({"turn_id":"t2","seq":9,"blocks":[]}),
            json!({"turn_id":"t1","seq":8,"blocks":[]}),
        ] {
            let bytes = serde_json::to_vec(&body).unwrap();
            let descriptor = json!({"turn_id":"t1","snapshot_seq":9,
                "snapshot_blob":blob("background", "application/json", bytes.len())});
            let mut job = begin(ResponseKind::BackgroundSnapshot, &descriptor, Some("t1"))
                .unwrap()
                .unwrap();
            assert!(job.append(&chunk(&bytes, true)).unwrap());
            assert!(job.finish().is_err(), "{body}");
        }
    }

    #[test]
    fn declared_blob_size_is_bounded_and_preallocated_on_first_chunk() {
        let oversized = json!({
            "output_blob": blob("huge", "text/plain", MAX_HYDRATION_BLOB_BYTES + 1)
        });
        assert!(begin(ResponseKind::BlockDetail, &oversized, None).is_err());

        let snapshot_oversized = descriptor(ResponseKind::Attach, MAX_HYDRATION_BLOB_BYTES + 1);
        assert!(begin(ResponseKind::Attach, &snapshot_oversized, Some("s")).is_err());

        let declared = 4096;
        let descriptor = json!({
            "output_blob": blob("prealloc", "text/plain", declared)
        });
        let mut job = begin(ResponseKind::BlockDetail, &descriptor, None)
            .unwrap()
            .unwrap();
        assert_eq!(job.resources[0].bytes.capacity(), 0);
        assert!(!job.append(&chunk(b"abcd", false)).unwrap());
        assert!(job.resources[0].bytes.capacity() >= declared);
    }
}
