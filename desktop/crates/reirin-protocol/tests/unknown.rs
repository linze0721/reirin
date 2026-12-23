use reirin_protocol::*;
use serde_json::{Value, json};

#[test]
fn future_block_preserves_raw_payload_and_stable_identity() {
    let raw = json!({
        "block_id":"stable-block", "kind":"future_diagram", "turn_id":"turn-1", "created_at_ms":5,
        "diagram":{"nodes":[1,"two",null], "future":true}, "nullable":null
    });
    let block: Block = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(block.block_id, "stable-block");
    assert_eq!(block.turn_id.as_deref(), Some("turn-1"));
    let BlockPayload::Unknown(payload) = &block.payload else {
        panic!("future block must be Unknown")
    };
    assert_eq!(payload["kind"], "future_diagram");
    assert_eq!(payload["diagram"], raw["diagram"]);
    assert!(payload.get("nullable").unwrap().is_null());
    assert_eq!(serde_json::to_value(block).unwrap(), raw);
}

#[test]
fn explicit_unknown_block_preserves_nested_raw_object() {
    let raw = json!({"block_id":"b", "kind":"unknown", "created_at_ms":0,
        "raw":{"kind":"future_block", "text":"保存原始内容", "nullable":null}});
    let block: Block = serde_json::from_value(raw.clone()).unwrap();
    assert!(matches!(block.payload, BlockPayload::Unknown(_)));
    assert_eq!(serde_json::to_value(block).unwrap(), raw);
}

#[test]
fn future_session_event_preserves_its_envelope_and_raw_fields() {
    let raw = json!({"session_id":"s", "seq":42, "type":"future_metric",
        "metric":{"value":1.25,"unit":"ms","missing":null}, "samples":[1,2,3]});
    let event: SessionEvent = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(event.session_id, "s");
    assert_eq!(event.seq, 42);
    let SessionEventPayload::Unknown(payload) = &event.payload else {
        panic!("future session event must be Unknown")
    };
    assert_eq!(payload["type"], "future_metric");
    assert_eq!(serde_json::to_value(event).unwrap(), raw);
}

#[test]
fn future_daemon_event_preserves_raw_fields() {
    let raw =
        json!({"seq":7, "type":"future_profile", "profile":{"optional":null}, "enabled":true});
    let event: DaemonEvent = serde_json::from_value(raw.clone()).unwrap();
    assert!(matches!(event.payload, DaemonEventPayload::Unknown(_)));
    assert_eq!(serde_json::to_value(event).unwrap(), raw);
}

#[test]
fn future_interaction_preserves_identity_origin_and_raw_fields() {
    let raw = json!({"interaction_id":"i", "kind":"future_slider", "scope":"turn", "title":"Choose a threshold",
        "origin":{"kind":"root"}, "created_at_ms":9, "range":[0,100], "default":null});
    let interaction: Interaction = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(interaction.interaction_id, "i");
    assert!(matches!(
        interaction.payload,
        InteractionPayload::Unknown(_)
    ));
    assert_eq!(serde_json::to_value(interaction).unwrap(), raw);
}

#[test]
fn future_command_outcome_preserves_raw_object() {
    let raw = json!({"kind":"future_window", "geometry":{"width":800,"height":600}, "state":null});
    let outcome: CommandOutcome = serde_json::from_value(raw.clone()).unwrap();
    assert!(matches!(outcome, CommandOutcome::Unknown(_)));
    assert_eq!(serde_json::to_value(outcome).unwrap(), raw);
}

#[test]
fn elicitation_preserves_arbitrary_acp_schema_fields() {
    let raw = json!({"interaction_id":"e", "kind":"elicitation", "scope":"turn", "title":"Details",
        "created_at_ms":3, "origin":{"kind":"child","label":"Research"},
        "message":"Enter details", "requestedSchema":{"type":"object",
        "properties":{"answer":{"type":"string","enum":["yes","no"]}},"required":["answer"]},
        "_meta":{"future":{"nullable":null}}});
    let interaction: Interaction = serde_json::from_value(raw.clone()).unwrap();
    let InteractionPayload::Elicitation(payload) = &interaction.payload else {
        panic!("expected elicitation")
    };
    assert_eq!(payload.fields["requestedSchema"], raw["requestedSchema"]);
    assert_eq!(serde_json::to_value(interaction).unwrap(), raw);
}

#[test]
fn open_string_enums_preserve_future_values() {
    let status: Status =
        serde_json::from_value(json!({"phase":"future_wait","label":"Waiting"})).unwrap();
    assert_eq!(status.phase, StatusPhase::Unknown("future_wait".into()));
    assert_eq!(
        serde_json::to_value(status).unwrap()["phase"],
        "future_wait"
    );
    let field: FormField = serde_json::from_value(
        json!({"id":"color","label":"Color","type":"color","required":false}),
    )
    .unwrap();
    assert_eq!(field.field_type, FormFieldType::Unknown("color".into()));
    assert_eq!(serde_json::to_value(field).unwrap()["type"], "color");
}

#[test]
fn malformed_known_payloads_are_not_misclassified_as_unknown() {
    assert!(
        serde_json::from_value::<Block>(
            json!({"block_id":"b","kind":"assistant","created_at_ms":0,"text":"missing streaming"})
        )
        .is_err()
    );
    assert!(
        serde_json::from_value::<SessionEvent>(
            json!({"session_id":"s","seq":1,"type":"draft","draft":{}})
        )
        .is_err()
    );
    assert!(serde_json::from_value::<Interaction>(json!({"interaction_id":"i","kind":"secret","scope":"app","purpose":"sign_in","title":"Secret","created_at_ms":0,"origin":{"kind":"root"}})).is_err());
    assert!(serde_json::from_value::<CommandOutcome>(json!({"kind":"text"})).is_err());
    assert!(
        serde_json::from_value::<DaemonEvent>(json!({"seq":1,"type":"session_changed"})).is_err()
    );
}

#[test]
fn unknown_usage_is_absent_rather_than_zero() {
    let usage: Usage = serde_json::from_value(json!({})).unwrap();
    assert_eq!(usage.input_tokens, None);
    assert_eq!(usage.output_tokens, None);
    assert_eq!(usage.cost_usd, None);
    assert_eq!(serde_json::to_value(usage).unwrap(), json!({}));
    let zero: Usage = serde_json::from_value(json!({"input_tokens":0,"cost_usd":0.0})).unwrap();
    assert_eq!(zero.input_tokens, Some(0));
    assert_eq!(zero.cost_usd, Some(0.0));
}

#[test]
fn known_payloads_ignore_unrecognized_fields() {
    let block: Block =
        serde_json::from_value(json!({"block_id":"b","kind":"assistant","created_at_ms":0,
        "text":"answer","streaming":false,"future_field":{"ignored":true}}))
        .unwrap();
    assert!(matches!(block.payload, BlockPayload::Assistant(_)));
    assert!(
        serde_json::to_value(block)
            .unwrap()
            .get("future_field")
            .is_none()
    );
}

#[test]
fn localized_rpc_error_keeps_stable_code_and_structured_data() {
    let raw = json!({"code":-32000,"message":"草稿发生冲突", "data":{"code":"draft_conflict",
        "draft":{"revision":4,"text":"server draft","attachments":[],"skills":[]}, "future":null}});
    let error: RpcError = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(error.application_code(), Some(ErrorCode::DraftConflict));
    assert!(error.to_string().contains("草稿发生冲突"));
    let _: &dyn std::error::Error = &error;
    assert_eq!(serde_json::to_value(error).unwrap(), raw);
    let future: RpcError = serde_json::from_value(
        json!({"code":-32000,"message":"Future", "data":{"code":"future_failure"}}),
    )
    .unwrap();
    assert_eq!(
        future.application_code(),
        Some(ErrorCode::Unknown("future_failure".into()))
    );
}

#[test]
fn deferred_submission_errors_preserve_merged_draft_and_terminal_codes() {
    let merged = json!({"revision":6,"text":"Frozen original\n\nNewer shared draft",
        "attachments":[],"skills":["review"],"skill_tokens":[]});
    let raw = json!({"code":-32000,"message":"草稿发生冲突",
        "data":{"code":"submission_superseded","draft":merged}});
    let error: RpcError = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(
        error.application_code(),
        Some(ErrorCode::SubmissionSuperseded)
    );
    assert_eq!(error.data.as_ref().unwrap()["draft"]["revision"], 6);
    assert_eq!(serde_json::to_value(error).unwrap(), raw);

    let raw = json!({"code":-32000,"message":"交互已关闭",
        "data":{"code":"submission_cancelled"}});
    let error: RpcError = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(
        error.application_code(),
        Some(ErrorCode::SubmissionCancelled)
    );
    assert_eq!(serde_json::to_value(error).unwrap(), raw);
}

#[test]
fn request_ids_preserve_integer_and_string_wire_values() {
    for raw in [
        json!(-1),
        json!(7),
        json!(u64::MAX),
        json!("client-request"),
    ] {
        let id: RequestId = serde_json::from_value(raw.clone()).unwrap();
        assert_eq!(serde_json::to_value(id).unwrap(), raw);
    }
    for raw in [Value::Null, json!(1.5), json!(true)] {
        assert!(serde_json::from_value::<RequestId>(raw).is_err());
    }
}

#[test]
fn common_interaction_description_survives_known_and_unknown_payloads() {
    for kind in ["secret", "future_wizard"] {
        let value = json!({"interaction_id":"wizard","kind":kind,"scope":"app","purpose":"provider_addition","title":"Provider key",
            "description":"Configure authentication for this provider.",
            "origin":{"kind":"root"},"created_at_ms":1,
            "prompt":"Enter the API key","field_label":"API key"});
        let interaction: Interaction = serde_json::from_value(value.clone()).unwrap();
        assert_eq!(interaction.title, "Provider key");
        assert_eq!(
            interaction.description.as_deref(),
            Some("Configure authentication for this provider.")
        );
        assert_eq!(serde_json::to_value(interaction).unwrap(), value);
    }
    let value = json!({"interaction_id":"wizard","kind":"secret","scope":"app","purpose":"provider_addition","title":"Provider key",
        "origin":{"kind":"root"},"created_at_ms":1,"prompt":"Enter the API key","field_label":"API key"});
    let interaction: Interaction = serde_json::from_value(value.clone()).unwrap();
    assert!(interaction.description.is_none());
    assert_eq!(serde_json::to_value(interaction).unwrap(), value);
}
