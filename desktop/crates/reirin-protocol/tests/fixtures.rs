use reirin_protocol::*;
use serde::{Serialize, de::DeserializeOwned};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::OsStr,
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
};

fn collect_files(directory: &Path, files: &mut Vec<PathBuf>) {
    for entry in fs::read_dir(directory).unwrap_or_else(|error| {
        panic!(
            "cannot read {}: {error}; generate fixtures with zig build protocol-fixtures",
            directory.display()
        )
    }) {
        let entry = entry.expect("read fixture directory entry");
        let kind = entry.file_type().expect("read fixture file type");
        if kind.is_dir() {
            collect_files(&entry.path(), files);
        } else {
            assert!(
                kind.is_file(),
                "fixture is not a regular file: {}",
                entry.path().display()
            );
            files.push(entry.path());
        }
    }
}

fn jsonl_filenames<'a>(directory: &Path, files: &'a [PathBuf]) -> BTreeSet<&'a OsStr> {
    files
        .iter()
        .filter(|file| {
            file.parent() == Some(directory) && file.extension() == Some(OsStr::new("jsonl"))
        })
        .filter_map(|file| file.file_name())
        .collect()
}

fn assert_locale_layout(root: &Path, files: &[PathBuf]) {
    match fs::symlink_metadata(root.join("en")) {
        Ok(_) => panic!(
            "English fixtures must remain at {}; an en directory or alias is forbidden",
            root.display()
        ),
        Err(error) if error.kind() == ErrorKind::NotFound => {}
        Err(error) => panic!(
            "cannot inspect English fixture alias at {}: {error}",
            root.display()
        ),
    }
    let english = jsonl_filenames(root, files);
    assert!(
        !english.is_empty(),
        "{} has no root English JSONL fixtures",
        root.display()
    );
    for locale in ["zh", "ja"] {
        let translated = jsonl_filenames(&root.join(locale), files);
        assert_eq!(
            translated, english,
            "{locale} JSONL fixture filenames must exactly match root English fixtures"
        );
    }
}

fn roundtrip<T: DeserializeOwned + Serialize>(source: &Value, context: &str) {
    let typed: T = serde_json::from_value(source.clone()).unwrap_or_else(|error| {
        panic!(
            "{context}: cannot decode {}: {error}",
            std::any::type_name::<T>()
        )
    });
    let encoded = serde_json::to_value(typed).unwrap_or_else(|error| {
        panic!(
            "{context}: cannot encode {}: {error}",
            std::any::type_name::<T>()
        )
    });
    assert_eq!(
        &encoded,
        source,
        "{context}: typed semantic roundtrip for {}",
        std::any::type_name::<T>()
    );
}

fn params(method: &str, value: &Value, context: &str) {
    macro_rules! decode {
        ($ty:ty) => {
            roundtrip::<$ty>(value, context)
        };
    }
    match method {
        "initialize" => decode!(InitializeParams),
        "_reirin/connection/configure" => decode!(ConnectionConfigureParams),
        "_reirin/connection/eof" => decode!(ConnectionEofParams),
        "_reirin/daemon/event" => decode!(DaemonEvent),
        "_reirin/interaction/changed" => decode!(AppInteractionsChanged),
        "_reirin/session/event" => {
            decode!(SessionEvent);
            if value["type"] == "crew" {
                let event: SessionEvent = serde_json::from_value(value.clone()).unwrap();
                assert!(
                    matches!(event.payload, SessionEventPayload::Crew(_)),
                    "{context}: crew fixture must decode as the known event variant"
                );
            }
        }
        "_reirin/daemon/status" => decode!(DaemonStatusParams),
        "_reirin/daemon/stop" => decode!(DaemonStopParams),
        "_reirin/daemon/subscribe" => decode!(DaemonSubscribeParams),
        "_reirin/daemon/autostart" => decode!(DaemonAutostartParams),
        "_reirin/session/list" => decode!(SessionListParams),
        "_reirin/session/create" => decode!(SessionCreateParams),
        "_reirin/session/attach" => decode!(SessionAttachParams),
        "_reirin/session/detach" => decode!(SessionDetachParams),
        "_reirin/session/rename" => decode!(SessionRenameParams),
        "_reirin/session/remove" => decode!(SessionRemoveParams),
        "_reirin/session/fork" => decode!(SessionForkParams),
        "_reirin/session/tree" => decode!(SessionTreeParams),
        "_reirin/workspace/folders" => decode!(WorkspaceFoldersParams),
        "_reirin/workspace/add_folder" | "_reirin/workspace/remove_folder" => {
            decode!(WorkspaceFolderParams)
        }
        "_reirin/session/child_snapshot" => decode!(SessionChildSnapshotParams),
        "_reirin/session/background_snapshot" => decode!(SessionBackgroundSnapshotParams),
        "_reirin/session/background_unsubscribe" => decode!(SessionBackgroundUnsubscribeParams),
        "_reirin/providers/list" => decode!(ProvidersListParams),
        "_reirin/providers/add" => decode!(ProvidersAddParams),
        "_reirin/providers/use" => decode!(ProvidersUseParams),
        "_reirin/auth/login" => decode!(AuthLoginParams),
        "_reirin/auth/status" => decode!(AuthStatusParams),
        "_reirin/auth/logout" => decode!(AuthLogoutParams),
        "_reirin/update/respond" => decode!(UpdateRespondParams),
        "_reirin/services/run" => decode!(ServicesRunParams),
        "_reirin/permissions/acknowledge_full_access" => {
            decode!(PermissionsAcknowledgeFullAccessParams)
        }
        "_reirin/session/tree_action" => decode!(SessionTreeActionParams),
        "_reirin/session/block_detail" => decode!(SessionBlockDetailParams),
        "_reirin/interaction/respond" => decode!(InteractionRespondParams),
        "_reirin/interaction/cancel" => decode!(InteractionCancelParams),
        "_reirin/interaction/file_review" => decode!(InteractionFileReviewParams),
        "_reirin/draft/update" => decode!(DraftUpdateParams),
        "_reirin/turn/submit" => decode!(TurnSubmitParams),
        "_reirin/turn/cancel" => decode!(TurnCancelParams),
        "_reirin/turn/retract" => decode!(TurnRetractParams),
        "_reirin/turn/background" => decode!(TurnBackgroundParams),
        "_reirin/turn/cancel_background" => decode!(TurnCancelBackgroundParams),
        "_reirin/child/cancel" => decode!(ChildCancelParams),
        "_reirin/command/list" => decode!(CommandListParams),
        "_reirin/command/execute" => decode!(CommandExecuteParams),
        "_reirin/usage/get" => decode!(UsageGetParams),
        "_reirin/mcp/catalog" => decode!(McpCatalogParams),
        "_reirin/mcp/preview" => decode!(McpPreviewParams),
        "_reirin/mcp/complete" => decode!(McpCompleteParams),
        "_reirin/mcp/action" => decode!(McpActionParams),
        "_reirin/mcp/confirm" => decode!(McpConfirmParams),
        "_reirin/skills/list" => decode!(SkillsListParams),
        "_reirin/complete" => decode!(CompleteParams),
        "_reirin/suggest" => decode!(SuggestParams),
        "_reirin/history/list" => decode!(HistoryListParams),
        "_reirin/history/record" => decode!(HistoryRecordParams),
        "_reirin/settings/get" => decode!(SettingsGetParams),
        "_reirin/settings/set" => decode!(SettingsSetParams),
        "_reirin/models/list" => decode!(ModelsListParams),
        "_reirin/crew/get" => decode!(CrewGetParams),
        "_reirin/clipboard/image" => decode!(ClipboardImageParams),
        "_reirin/blob/put" => decode!(BlobPutParams),
        "_reirin/blob/chunk" => decode!(BlobChunkParams),
        "_reirin/blob/get" => decode!(BlobGetParams),
        "_reirin/remote/machines" => decode!(RemoteMachinesParams),
        "_reirin/remote/forget" => decode!(RemoteForgetParams),
        "_reirin/remote/connect" => decode!(RemoteConnectParams),
        "_reirin/visual/dispatch" => decode!(VisualDispatchParams),
        "_reirin/visual/query" => decode!(VisualQueryParams),
        "_reirin/visual/raster" => decode!(VisualRasterParams),
        other => panic!("{context}: add typed fixture coverage for method {other}"),
    }
}

fn result(method: &str, value: &Value, context: &str) {
    macro_rules! decode {
        ($ty:ty) => {
            roundtrip::<$ty>(value, context)
        };
    }
    match method {
        "initialize" => decode!(InitializeResult),
        "_reirin/connection/configure" => decode!(ConnectionConfigureResult),
        "_reirin/daemon/status" => decode!(DaemonStatusResult),
        "_reirin/daemon/subscribe" => decode!(DaemonSubscribeResult),
        "_reirin/daemon/autostart" => decode!(DaemonAutostartResult),
        "_reirin/session/list" => decode!(SessionListResult),
        "_reirin/session/create" => decode!(SessionCreateResult),
        "_reirin/session/attach" => decode!(SessionAttachResult),
        "_reirin/session/detach" => decode!(SessionDetachResult),
        "_reirin/session/fork" => decode!(SessionForkResult),
        "_reirin/session/tree" => decode!(SessionTree),
        "_reirin/workspace/folders"
        | "_reirin/workspace/add_folder"
        | "_reirin/workspace/remove_folder" => decode!(WorkspaceSnapshot),
        "_reirin/session/child_snapshot" => decode!(SessionChildSnapshotResult),
        "_reirin/session/background_snapshot" => decode!(SessionBackgroundSnapshotResult),
        "_reirin/session/background_unsubscribe" => decode!(SessionBackgroundUnsubscribeResult),
        "_reirin/providers/list" => decode!(ProvidersListResult),
        "_reirin/providers/add" => decode!(ProvidersAddResult),
        "_reirin/auth/login" => decode!(AuthLoginResult),
        "_reirin/auth/status" => decode!(AuthStatusResult),
        "_reirin/auth/logout" => decode!(Empty),
        "_reirin/update/respond" => decode!(UpdateStatus),
        "_reirin/providers/use" | "_reirin/services/run" => command_outcome(value, context),
        "_reirin/permissions/acknowledge_full_access" => {
            decode!(PermissionsAcknowledgeFullAccessResult)
        }
        "_reirin/session/tree_action" => decode!(SessionTreeActionResult),
        "_reirin/session/block_detail" => decode!(SessionBlockDetailResult),
        "_reirin/interaction/file_review" => decode!(InteractionFileReviewResult),
        "_reirin/draft/update" => decode!(DraftUpdateResult),
        "_reirin/turn/submit" => decode!(TurnSubmitResult),
        "_reirin/turn/cancel" => decode!(TurnCancelResult),
        "_reirin/turn/retract" => decode!(TurnRetractResult),
        "_reirin/turn/background" => decode!(TurnBackgroundResult),
        "_reirin/command/list" => decode!(CommandListResult),
        "_reirin/command/execute" => command_outcome(value, context),
        "_reirin/usage/get" => decode!(UsageSnapshot),
        "_reirin/mcp/catalog" => decode!(McpCatalogResult),
        "_reirin/mcp/preview" => decode!(McpPreviewResult),
        "_reirin/mcp/complete" => decode!(McpCompleteResult),
        "_reirin/mcp/action" => decode!(McpActionResponse),
        "_reirin/mcp/confirm" => decode!(McpActionResult),
        "_reirin/skills/list" => decode!(SkillsListResult),
        "_reirin/complete" => decode!(CompleteResult),
        "_reirin/suggest" => decode!(Suggestion),
        "_reirin/history/list" => decode!(HistoryListResult),
        "_reirin/settings/get" | "_reirin/settings/set" => decode!(SettingsSnapshot),
        "_reirin/models/list" => decode!(ModelListSnapshot),
        "_reirin/crew/get" => decode!(CrewSnapshot),
        "_reirin/blob/put" => decode!(BlobPutResult),
        "_reirin/blob/get" => decode!(BlobGetResult),
        "_reirin/remote/machines" => decode!(RemoteMachinesResult),
        "_reirin/remote/connect" => decode!(RemoteConnectResult),
        "_reirin/visual/dispatch" => decode!(VisualDispatchResult),
        "_reirin/visual/query" => decode!(VisualQueryResult),
        "_reirin/visual/raster" => decode!(VisualRasterResult),
        "_reirin/interaction/respond" if value["snapshot_type"] == "session" => {
            command_outcome(value, context);
        }
        "_reirin/daemon/stop"
        | "_reirin/session/rename"
        | "_reirin/session/remove"
        | "_reirin/interaction/respond"
        | "_reirin/interaction/cancel"
        | "_reirin/turn/cancel_background"
        | "_reirin/child/cancel"
        | "_reirin/clipboard/image"
        | "_reirin/blob/chunk"
        | "_reirin/history/record"
        | "_reirin/remote/forget" => decode!(Empty),
        other => panic!("{context}: add typed result fixture coverage for method {other}"),
    }
}

fn command_outcome(value: &Value, context: &str) {
    roundtrip::<CommandOutcome>(value, context);
    if value["kind"] == "snapshot" {
        let snapshot = &value["snapshot"];
        match value["snapshot_type"].as_str() {
            Some("usage") => roundtrip::<UsageSnapshot>(snapshot, context),
            Some("session") => roundtrip::<SessionSummary>(snapshot, context),
            Some("permissions") => roundtrip::<PermissionsSnapshot>(snapshot, context),
            Some("trace") => roundtrip::<BlobRef>(snapshot, context),
            Some("models") => roundtrip::<ModelListSnapshot>(snapshot, context),
            Some("crew") => roundtrip::<CrewSnapshot>(snapshot, context),
            Some("settings") => roundtrip::<SettingsSnapshot>(snapshot, context),
            Some("tree") => roundtrip::<SessionTree>(snapshot, context),
            _ => {} // Other host-owned snapshots remain lossless JSON passthroughs.
        }
    }
}

fn unpaired_result(value: &Value, context: &str) {
    // The generator intentionally includes standalone command outcomes and a
    // daemon status result without preceding requests. Require a concrete known
    // result shape; never fall back to generic Value roundtrips.
    if value.get("kind").is_some() {
        match value["kind"].as_str() {
            Some("models") => roundtrip::<ModelListSnapshot>(value, context),
            Some("crew") => roundtrip::<CrewSnapshot>(value, context),
            Some("permissions") => roundtrip::<PermissionsSnapshot>(value, context),
            _ => command_outcome(value, context),
        }
    } else if value.get("protocolVersion").is_some() || value.get("_meta").is_some() {
        roundtrip::<InitializeResult>(value, context);
    } else if value.get("started_at_ms").is_some() && value.get("remote").is_some() {
        roundtrip::<DaemonStatusResult>(value, context);
    } else {
        panic!("{context}: standalone result needs a typed fixture mapping: {value}");
    }
}

/// Every permission interaction anywhere in `value` (events, snapshots, replay)
/// that carries a version 1 presentation decodes it as the typed variant, never
/// as a future passthrough. Returns whether one was found.
fn typed_permission_presentations(value: &Value, context: &str) -> bool {
    match value {
        Value::Array(items) => items.iter().fold(false, |seen, item| {
            typed_permission_presentations(item, context) | seen
        }),
        Value::Object(fields) => {
            let mut seen = false;
            if fields.get("kind").and_then(Value::as_str) == Some("permission")
                && fields.contains_key("interaction_id")
                && value["presentation"]["version"] == 1
            {
                let interaction: Interaction = serde_json::from_value(value.clone())
                    .unwrap_or_else(|error| panic!("{context}: permission interaction: {error}"));
                let InteractionPayload::Permission(permission) = &interaction.payload else {
                    panic!("{context}: permission fixture must decode as the known variant")
                };
                assert!(
                    permission
                        .presentation
                        .as_ref()
                        .is_some_and(|presentation| presentation.v1().is_some()),
                    "{context}: version 1 presentation must decode as the typed variant"
                );
                seen = true;
            }
            fields.values().fold(seen, |seen, field| {
                typed_permission_presentations(field, context) | seen
            })
        }
        _ => false,
    }
}

#[test]
fn every_protocol_fixture_roundtrips_through_typed_payloads() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../fixtures/protocol");
    let mut files = Vec::new();
    collect_files(&root, &mut files);
    files.sort();
    assert!(!files.is_empty(), "protocol fixture directory is empty");
    assert_locale_layout(&root, &files);
    let mut total = 0;
    let mut menu_methods_seen = BTreeSet::new();
    let mut crew_event_seen = false;
    let mut crew_query_seen = false;
    let mut crew_snapshot_seen = false;
    let mut attach_inline_seen = false;
    let mut attach_blob_seen = false;
    let mut child_inline_seen = false;
    let mut child_blob_seen = false;
    let mut background_inline_seen = false;
    let mut background_blob_seen = false;
    let mut background_unsubscribe_seen = false;
    let mut detail_inline_seen = false;
    let mut detail_blob_seen = false;
    let mut review_inline_seen = false;
    let mut review_blob_seen = false;
    let mut presentation_seen = false;
    for file in files {
        let text = fs::read_to_string(&file).expect("read UTF-8 protocol fixture");
        assert!(
            text.ends_with('\n'),
            "{} must be newline terminated",
            file.display()
        );
        let mut requests = BTreeMap::new();
        let mut count = 0;
        for (index, line) in text.lines().enumerate() {
            let context = format!("{}:{}", file.display(), index + 1);
            assert!(!line.is_empty(), "{context}: empty fixture line");
            assert!(
                line.len() <= MAX_LINE_BYTES,
                "{context}: oversized protocol line"
            );
            let value: Value =
                serde_json::from_str(line).unwrap_or_else(|error| panic!("{context}: {error}"));
            assert_eq!(value["jsonrpc"], "2.0", "{context}: JSON-RPC version");
            roundtrip::<RpcMessage>(&value, &context);
            presentation_seen |= typed_permission_presentations(&value, &context);
            if let Some(method) = value.get("method").and_then(Value::as_str) {
                if method.starts_with("_reirin/mcp/")
                    || matches!(
                        method,
                        "_reirin/skills/list"
                            | "_reirin/usage/get"
                            | "_reirin/auth/login"
                            | "_reirin/services/run"
                    )
                {
                    menu_methods_seen.insert(method.to_owned());
                    if method == "_reirin/mcp/action" && value["params"]["env"].is_object() {
                        menu_methods_seen.insert("_reirin/mcp/action env".to_owned());
                    }
                }
                if method == "_reirin/session/event" && value["params"]["type"] == "crew" {
                    crew_event_seen = true;
                }
                if let Some(id) = value.get("id") {
                    requests.insert(serde_json::to_string(id).unwrap(), method.to_owned());
                }
                params(
                    method,
                    value.get("params").unwrap_or(&serde_json::json!({})),
                    &context,
                );
            } else if let Some(error) = value.get("error") {
                roundtrip::<RpcError>(error, &context);
                if let Some(data) = error.get("data") {
                    match data.get("code").and_then(Value::as_str) {
                        Some("daemon_version_mismatch") => {
                            roundtrip::<DaemonVersionMismatchData>(data, &context)
                        }
                        Some("draft_conflict") => roundtrip::<DraftConflictData>(data, &context),
                        _ => {}
                    }
                }
            } else {
                let value_result = value
                    .get("result")
                    .unwrap_or_else(|| panic!("{context}: missing result or error"));
                let id = serde_json::to_string(&value["id"]).unwrap();
                if let Some(method) = requests.get(&id) {
                    result(method, value_result, &context);
                    if method == "_reirin/crew/get" {
                        crew_query_seen = true;
                    }
                    if method == "_reirin/session/attach" {
                        crew_snapshot_seen |= value_result["snapshot"].get("crew").is_some();
                        attach_inline_seen |= value_result.get("snapshot").is_some();
                        attach_blob_seen |= value_result.get("snapshot_blob").is_some();
                        if value_result.get("snapshot_blob").is_some() {
                            assert!(
                                value_result.get("snapshot").is_none(),
                                "{context}: blob attach must omit the inline snapshot"
                            );
                            assert!(
                                value_result
                                    .get("snapshot_seq")
                                    .and_then(Value::as_u64)
                                    .is_some(),
                                "{context}: blob attach requires snapshot_seq"
                            );
                        }
                    }
                    if method == "_reirin/session/child_snapshot" {
                        child_inline_seen |= value_result.get("session").is_some();
                        child_blob_seen |= value_result.get("snapshot_blob").is_some();
                        if value_result.get("snapshot_blob").is_some() {
                            assert!(
                                value_result.get("session").is_none(),
                                "{context}: blob child result must omit the direct snapshot"
                            );
                        }
                    }
                    if method == "_reirin/session/background_snapshot" {
                        background_inline_seen |= value_result.get("blocks").is_some();
                        background_blob_seen |= value_result.get("snapshot_blob").is_some();
                        if value_result.get("snapshot_blob").is_some() {
                            assert!(
                                value_result.get("blocks").is_none(),
                                "{context}: blob background result must omit the direct snapshot"
                            );
                        }
                    }
                    if method == "_reirin/session/background_unsubscribe" {
                        background_unsubscribe_seen = true;
                        assert_eq!(
                            value_result,
                            &serde_json::json!({}),
                            "{context}: unsubscribe result"
                        );
                    }
                    if method == "_reirin/session/block_detail" {
                        for (inline, blob) in [
                            ("output", "output_blob"),
                            ("raw_input", "raw_input_blob"),
                            ("raw_result", "raw_result_blob"),
                        ] {
                            let has_inline = value_result.get(inline).is_some();
                            let has_blob = value_result.get(blob).is_some();
                            assert!(
                                !(has_inline && has_blob),
                                "{context}: {inline} and {blob} are mutually exclusive"
                            );
                            detail_inline_seen |= has_inline;
                            detail_blob_seen |= has_blob;
                        }
                    }
                    if method == "_reirin/interaction/file_review" {
                        let has_inline = value_result.get("lines").is_some();
                        let has_blob = value_result.get("review_blob").is_some();
                        assert!(
                            has_inline != has_blob,
                            "{context}: file review is exactly one of inline lines or review_blob"
                        );
                        review_inline_seen |= has_inline;
                        review_blob_seen |= has_blob;
                    }
                } else {
                    unpaired_result(value_result, &context);
                }
            }
            count += 1;
        }
        assert!(count > 0, "{} has no fixture envelopes", file.display());
        total += count;
    }
    assert!(total > 0, "no protocol fixture envelopes were exercised");
    assert!(crew_event_seen, "no crew event fixture was exercised");
    assert!(crew_query_seen, "no crew/get fixture was exercised");
    assert!(
        crew_snapshot_seen,
        "no initial snapshot crew fixture was exercised"
    );
    assert!(attach_inline_seen, "no inline attach fixture was exercised");
    assert!(attach_blob_seen, "no blob attach fixture was exercised");
    assert!(
        child_inline_seen,
        "no inline child snapshot fixture was exercised"
    );
    assert!(
        child_blob_seen,
        "no blob child snapshot fixture was exercised"
    );
    assert!(
        background_inline_seen,
        "no inline background snapshot fixture was exercised"
    );
    assert!(
        background_blob_seen,
        "no blob background snapshot fixture was exercised"
    );
    assert!(
        background_unsubscribe_seen,
        "no background unsubscribe fixture was exercised"
    );
    assert!(
        detail_inline_seen,
        "no inline block detail fixture was exercised"
    );
    assert!(
        detail_blob_seen,
        "no blob block detail fixture was exercised"
    );
    assert!(
        review_inline_seen,
        "no inline interaction file review fixture was exercised"
    );
    assert!(
        review_blob_seen,
        "no blob interaction file review fixture was exercised"
    );
    assert!(
        presentation_seen,
        "no version 1 permission presentation fixture was exercised"
    );
    for method in [
        "_reirin/mcp/catalog",
        "_reirin/mcp/preview",
        "_reirin/mcp/complete",
        "_reirin/mcp/action",
        "_reirin/mcp/confirm",
        "_reirin/skills/list",
        "_reirin/usage/get",
        "_reirin/auth/login",
        "_reirin/services/run",
        "_reirin/mcp/action env",
    ] {
        assert!(
            menu_methods_seen.contains(method),
            "no {method} fixture was exercised; regenerate protocol fixtures"
        );
    }
}
