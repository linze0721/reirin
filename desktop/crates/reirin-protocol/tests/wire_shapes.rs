use reirin_protocol::*;
use serde::{Serialize, de::DeserializeOwned};
use serde_json::{Value, json};

fn wire<T: Serialize + DeserializeOwned>(value: Value) {
    let decoded: T = serde_json::from_value(value.clone())
        .unwrap_or_else(|error| panic!("{}: {error}", std::any::type_name::<T>()));
    assert_eq!(
        serde_json::to_value(decoded).unwrap(),
        value,
        "{}",
        std::any::type_name::<T>()
    );
}

fn summary() -> Value {
    json!({"session_id":"s","title":"Review","workspace_root":"/workspace","created_at_ms":1,
        "updated_at_ms":2,"running":false,"background_turns":0,"attention":0,"model":"model",
        "attached_clients":1,"history_len":4,"parent_session_id":"parent"})
}

fn draft() -> Value {
    json!({"revision":3,"text":"Review protocol","attachments":[],"skills":["review"]})
}

#[test]
fn session_list_actionable_filter_is_optional_and_typed() {
    wire::<SessionListParams>(json!({}));
    wire::<SessionListParams>(json!({"workspace_root":"/workspace","actionable_for":"current"}));
    let ordinary: SessionListParams = serde_json::from_value(json!({})).unwrap();
    assert!(ordinary.actionable_for.is_none());
    let actionable: SessionListParams =
        serde_json::from_value(json!({"actionable_for":"current"})).unwrap();
    assert_eq!(actionable.actionable_for.as_deref(), Some("current"));
    assert!(serde_json::from_value::<SessionListParams>(json!({"actionable_for":42})).is_err());
}

#[test]
fn daemon_optional_services_preserve_unavailability_without_changing_healthy_shapes() {
    let healthy = json!({"version":"1","pid":10,"started_at_ms":1,"connections":1,
        "sessions_open":1,"turns_running":0,"interactions_pending":0,
        "remote":{"online":false,"controllers":0,"connections":0},"autostart":false,
        "update":{"current_version":"1","state":"idle"}});
    wire::<DaemonStatusResult>(healthy.clone());
    let decoded: DaemonStatusResult = serde_json::from_value(healthy.clone()).unwrap();
    assert!(decoded.remote.unavailable.is_none());
    assert!(decoded.autostart_unavailable.is_none());
    for cause in [
        "durable_path_unsafe",
        "private_state_permissions_unsupported",
    ] {
        let mut degraded = healthy.clone();
        degraded["remote"]["unavailable"] = json!(cause);
        degraded["autostart_unavailable"] = json!(cause);
        wire::<DaemonStatusResult>(degraded.clone());
        let decoded: DaemonStatusResult = serde_json::from_value(degraded).unwrap();
        assert_eq!(decoded.remote.unavailable.as_deref(), Some(cause));
        assert_eq!(decoded.autostart_unavailable.as_deref(), Some(cause));
    }
    let mut invalid = healthy;
    invalid["remote"]["unavailable"] = json!(true);
    assert!(serde_json::from_value::<DaemonStatusResult>(invalid).is_err());
}

#[test]
fn draft_skill_paths_roundtrip_independently_of_display_tokens() {
    let mut value = draft();
    value["skill_paths"] = json!([{"name":"review","path":"/selected/review/SKILL.md"}]);
    wire::<Draft>(value.clone());
    value["skill_paths"] = json!([]);
    wire::<Draft>(value);
    wire::<Draft>(draft());
    wire::<DraftUpdateParams>(json!({"session_id":"s","base_revision":3,
        "text":"$review","attachments":[],"skills":["review"],
        "skill_tokens":[{"start":0,"end":7,"name":"review","path":"/display/only",
            "owns_trailing_separator":false}],
        "skill_paths":[{"name":"REVIEW","path":"/selected/review/SKILL.md"}]}));
    let legacy: Draft = serde_json::from_value(draft()).unwrap();
    assert!(legacy.skill_paths.is_none());
    assert!(
        serde_json::from_value::<DraftUpdateParams>(json!({"session_id":"s",
        "base_revision":3,"text":"","attachments":[],"skills":[],
        "skill_paths":[{"name":"review","path":7}]}))
        .is_err()
    );
}

#[test]
fn status_segments_preserve_unknown_and_observed_zero() {
    wire::<Status>(json!({"phase":"idle","label":"Ready"}));
    wire::<Status>(json!({"phase":"answering","label":"Answering","segments":{
        "context_used":0,"context_size":200000,"workspace":"reirin (main)"
    }}));
    wire::<Status>(json!({"phase":"thinking","label":"Thinking","segments":{
        "workspace":"reirin"
    }}));
    let status: Status = serde_json::from_value(json!({"phase":"idle","label":"Ready"})).unwrap();
    assert!(status.segments.is_none());
}

#[test]
fn live_activity_clocks_and_exact_progress_metadata_roundtrip() {
    wire::<Status>(
        json!({"phase":"waiting","label":"Waiting","elapsed_ms":2500,
        "elapsed_running":false}),
    );
    wire::<Status>(
        json!({"phase":"compacting","label":"Compacting","elapsed_ms":0,
        "elapsed_running":true}),
    );
    wire::<Activity>(json!({"id":"child-1","kind":"subagent","title":"review",
        "elapsed_ms":2500,"target":"Reading changes","phase":"running","steps":3,
        "failed_steps":1,"tokens":1200,"cost":0.01,"last_sentence":"The API is consistent."}));
    wire::<Activity>(json!({"id":"legacy","kind":"subagent","title":"review","elapsed_ms":0}));
    wire::<Progress>(
        json!({"nodes":[{"id":"opaque-1","title":"Verify","state":"blocked",
        "kind":"intent","started_ms":0,"ended_ms":3000,"deps":["opaque-2"],
        "layer":2,"readiness":"blocked","points":5}],"plan_status":"ready"}),
    );
    wire::<ProgressNode>(json!({"id":"opaque-2","title":"Prepare","state":"done",
        "kind":"intent","started_ms":1000,"deps":[],"layer":0,"readiness":"done","points":0}));
    wire::<Progress>(json!({"nodes":[]}));
    let legacy: Status = serde_json::from_value(json!({"phase":"idle","label":"Ready"})).unwrap();
    assert!(legacy.elapsed_running.is_none());
}

#[test]
fn status_services_and_child_wait_activity_roundtrip_with_forward_compatibility() {
    let raw = json!({"phase":"idle","label":"Ready","services":[
        {"kind":"review","elapsed_ms":4000,"stage":"retrieving","scanned_files":12},
        {"kind":"plan","elapsed_ms":2000},
        {"kind":"comic","elapsed_ms":900,"page":1,"total_pages":3},
        {"kind":"retro","elapsed_ms":300,"stage":"analyzing"},
        {"kind":"future_service","elapsed_ms":0}
    ]});
    wire::<Status>(raw.clone());
    let status: Status = serde_json::from_value(raw).unwrap();
    let services = status.services.unwrap();
    assert_eq!(services[0].kind, ServiceKind::Review);
    assert_eq!(services[0].scanned_files, Some(12));
    assert_eq!(services[1].kind, ServiceKind::Plan);
    assert_eq!(services[2].total_pages, Some(3));
    assert_eq!(
        services[4].kind,
        ServiceKind::Unknown("future_service".into())
    );
    wire::<ServiceProgress>(json!({"kind":"review","elapsed_ms":4000,"outcome":"No findings."}));
    let legacy: Status = serde_json::from_value(json!({"phase":"idle","label":"Ready"})).unwrap();
    assert!(legacy.services.is_none());
    let wait = json!({"id":"t1-tool-call-wait","kind":"child_wait","title":"Waiting for agents",
        "target":"review","elapsed_ms":0});
    wire::<Activity>(wait.clone());
    let decoded: Activity = serde_json::from_value(wait).unwrap();
    assert_eq!(decoded.kind, ActivityKind::ChildWait);
}

fn legacy_crew() -> Value {
    json!({"kind":"crew","workspace_root":"/workspace","level":1,"xp":10,"level_xp":0,"next_level_xp":100,
        "counters":{"tests_fixed":1,"stages_cleared":0,"files_committed":0,"turns_completed":2,"approvals_granted":1},
        "streak":2,"achievements":[{"id":"first_green","unlocked_at_ms":-1}],
        "recent_awards":[{"kind":"test_fixed","xp":10,"label":"Fixed test","at_ms":2}]})
}

fn enriched_crew() -> Value {
    let mut value = legacy_crew();
    let fields = json!({
        "sampled_at_ms":1793966405200_i64,
        "employees":[{"id":"main","name":"main","kind":"main","state":"tool","facility":"library",
            "tool":"read","task":"Review desktop protocol","activity":"Reading docs/desktop/protocol.md",
            "latest":"Checking replay ordering.","started_ms":1793966400000_i64,"ended_ms":0,
            "steps":3,"failed_steps":1,"tokens":u64::MAX},
            {"id":"agent:review","name":"review","kind":"subagent_named","state":"done","facility":"bullpen",
            "tool":"none","task":"Review field requirements","activity":"","latest":"All fields are documented.",
            "started_ms":1793966400100_i64,"ended_ms":1793966405000_i64,"steps":2,"failed_steps":0,"tokens":620}],
        "hidden_employees":2,
        "facilities":[{"id":"library","occupants":["main"],"working":true},
            {"id":"workshop","occupants":[],"working":false},
            {"id":"terminal_lab","occupants":[],"working":false},
            {"id":"approval_desk","occupants":[],"working":false},
            {"id":"planning_board","occupants":[],"working":false},
            {"id":"bullpen","occupants":["agent:review"],"working":false}],
        "mission":{"active":true,"goal":"Describe the desktop transport accurately",
            "stages":[{"id":"framing","label":"Check message framing","state":"cleared"},
                {"id":"replay","label":"Review reconnect replay","state":"in_progress"},
                {"id":"interaction","label":"Document interactions","state":"pending"},
                {"id":"remote","label":"Review remote transport","state":"blocked"}],
            "started_ms":1793966400000_i64,"xp":24,"tool_calls":5,"failed_tools":1,"tests_fixed":1,
            "stages_cleared":1,"files_committed":1,"approvals":2},
        "services":{"turn_running":true,"planner":"thinking"},
        "awaiting_user":true,
        "cemetery":{"available":true,"source_error":null,"incomplete":false,"offset":1,"total":4,
            "next_offset":3,"revision":4,"records":[
                {"id":"s:review","parent_id":"s","child_id":"review","name":"Schema review",
                    "root_turn_id":u64::MAX,"work_id":"work-review","work_generation":2,
                    "ended_at_ms":1793966405000_i64,"outcome":"completed",
                    "memorial":{"cause":"Review complete","bio":"Checked protocol fields","last_words":"Documented."}},
                {"id":"s:cancelled","parent_id":"s","child_id":"cancelled","name":"Cancelled review",
                    "root_turn_id":7,"work_id":"work-cancelled","work_generation":1,"ended_at_ms":null,
                    "outcome":"interrupted","memorial":null}]},
        "achievement_catalog":[
            {"id":"first_green","name_id":"ach_first_green","condition_id":"ach_condition_first_green"},
            {"id":"bug_squasher","name_id":"ach_bug_squasher","condition_id":"ach_condition_bug_squasher"},
            {"id":"steady_hands","name_id":"ach_steady_hands","condition_id":"ach_condition_steady_hands"},
            {"id":"flawless","name_id":"ach_flawless","condition_id":"ach_condition_flawless"},
            {"id":"full_clear","name_id":"ach_full_clear","condition_id":"ach_condition_full_clear"},
            {"id":"trusted","name_id":"ach_trusted","condition_id":"ach_condition_trusted"},
            {"id":"promotion","name_id":"ach_promotion","condition_id":"ach_condition_promotion"}]
    });
    value
        .as_object_mut()
        .unwrap()
        .extend(fields.as_object().unwrap().clone());
    value
}

#[test]
fn full_session_snapshot_has_typed_state_and_payloads() {
    let value = json!({"session":summary(),"seq":7,
        "blocks":[{"block_id":"answer","kind":"assistant","turn_id":"t","created_at_ms":2,
            "text":"Answer","streaming":false,"thinking":"Consider","model":"model","review_correction":{"text":"Corrected"}}],
        "draft":draft(),"interactions":[],"status":{"phase":"idle","label":"Ready"},
        "progress":{"nodes":[]},"activity":[],"children":[],"background":[],"usage":{},
        "config":{"model":"model","provider":"provider","effort":"high","fast_mode":false,
            "permission_mode":"ask","full_access_acknowledged":false,"workspaces":["/workspace"],
            "notifications":{"turn_end":true,"attention_required":true,"max":false}}});
    let snapshot: SessionSnapshot = serde_json::from_value(value.clone()).unwrap();
    assert_eq!(snapshot.session.session_id, "s");
    assert_eq!(snapshot.draft.revision, 3);
    assert_eq!(snapshot.blocks[0].block_id, "answer");
    assert!(matches!(
        snapshot.blocks[0].payload,
        BlockPayload::Assistant(_)
    ));
    assert_eq!(snapshot.usage.input_tokens, None);
    assert!(snapshot.crew.is_none());
    assert_eq!(serde_json::to_value(snapshot).unwrap(), value);
    let mut enriched = value;
    enriched["crew"] = enriched_crew();
    let snapshot: SessionSnapshot = serde_json::from_value(enriched.clone()).unwrap();
    assert_eq!(snapshot.crew.as_ref().unwrap().employees[0].id, "main");
    assert_eq!(serde_json::to_value(snapshot).unwrap(), enriched);
}

#[test]
fn documented_request_shapes_use_their_wire_field_names() {
    macro_rules! check { ($($ty:ty => $value:expr),* $(,)?) => { $(wire::<$ty>($value);)* }; }
    check! {
        InitializeParams => json!({"protocolVersion":1,"clientInfo":{"name":"desktop","version":"1"},
            "_meta":{"reirin":{"reirin_protocol":1,"client_kind":"desktop","locale":"zh","window_label":"main","capabilities":["drafts"]}},
            "clientCapabilities":{"fs":{"readTextFile":true}}}),
        DaemonStatusParams => json!({}), DaemonStopParams => json!({"force":true}),
        DaemonSubscribeParams => json!({}), DaemonAutostartParams => json!({"enabled":false}),
        SessionListParams => json!({"workspace_root":"/workspace","query":"review","limit":20,"cursor":"next"}),
        SessionCreateParams => json!({"workspace_root":"/workspace","environment":{"PATH":"/bin"},"model":"model","permission_mode":"ask"}),
        SessionAttachParams => json!({"session_id":"s","since_seq":8}),
        SessionDetachParams => json!({"session_id":"s"}),
        SessionRenameParams => json!({"session_id":"s","title":"Renamed"}),
        SessionRemoveParams => json!({"session_id":"s"}),
        SessionForkParams => json!({"session_id":"s","entry_id":4}),
        SessionTreeParams => json!({"session_id":"s"}),
        SessionTreeActionParams => json!({"session_id":"s","action":"label","entry_id":4,"text":"Checkpoint","backup_id":"digest"}),
        SessionBlockDetailParams => json!({"session_id":"s","block_id":"b"}),
        InteractionRespondParams => json!({"session_id":"s","interaction_id":"i","value":{"choice_id":"once"}}),
        InteractionCancelParams => json!({"session_id":"s","interaction_id":"i"}),
        InteractionFileReviewParams => json!({"session_id":"s","interaction_id":"i"}),
        DraftUpdateParams => json!({"session_id":"s","base_revision":3,"text":"New text","attachments":[],"skills":[]}),
        TurnSubmitParams => json!({"session_id":"s","draft_revision":3,"mode":"follow_up"}),
        TurnCancelParams => json!({"session_id":"s","turn_id":"t"}),
        TurnRetractParams => json!({"session_id":"s"}),
        TurnBackgroundParams => json!({"session_id":"s"}),
        TurnCancelBackgroundParams => json!({"session_id":"s","turn_id":"t"}),
        ChildCancelParams => json!({"session_id":"s","child_id":"child"}),
        CommandListParams => json!({"session_id":"s"}),
        CommandExecuteParams => json!({"session_id":"s","line":"/model"}),
        CompleteParams => json!({"session_id":"s","kind":"file","query":"src","limit":5}),
        SuggestParams => json!({"session_id":"s"}),
        SettingsGetParams => json!({"scope":"project","workspace_root":"/workspace"}),
        SettingsSetParams => json!({"scope":"profile","id":"animations","value":"full"}),
        ModelsListParams => json!({"session_id":"s","query":"model"}),
        CrewGetParams => json!({"workspace_root":"/workspace"}),
        CrewGetParams => json!({"workspace_root":"/workspace","session_id":"s","cemetery_offset":64,"cemetery_limit":32}),
        ClipboardImageParams => json!({"session_id":"s","blob_id":"image"}),
        BlobPutParams => json!({"mime_type":"image/png","name":"paste.png","size":3,"sha256":"digest"}),
        BlobChunkParams => json!({"blob_id":"image","offset":0,"data_b64":"YWJj"}),
        BlobGetParams => json!({"blob_id":"image","offset":0,"length":3}),
        RemoteMachinesParams => json!({}), RemoteForgetParams => json!({"machine_id":"m"}),
        RemoteConnectParams => json!({"machine_id":"m"}),
    }
}

#[test]
fn documented_results_and_interaction_answers_roundtrip() {
    macro_rules! check { ($($ty:ty => $value:expr),* $(,)?) => { $(wire::<$ty>($value);)* }; }
    let machine = json!({"machine_id":"m","name":"Build host","platform":"linux","online":true,"this_machine":false,"last_seen_ms":12});
    check! {
        Empty => json!({}),
        InitializeResult => json!({"protocolVersion":1,"agentInfo":{"name":"reirin","version":"1"},
            "agentCapabilities":{},"_meta":{"reirin":{"reirin_protocol":1,"daemon_version":"1","daemon_pid":10,
                "connection_id":4,"machine":{"id":"local","name":"host"},"locale":"en","profile":{"language":"auto","animations":"full"}}}}),
        DaemonStatusResult => json!({"version":"1","pid":10,"started_at_ms":1,"connections":1,"sessions_open":1,
            "turns_running":0,"interactions_pending":0,"remote":{"online":true,"controllers":0,"connections":1},"autostart":true,
            "update":{"current_version":"1","available_version":"2","state":"available"}}),
        DaemonSubscribeResult => json!({"seq":9}),
        DaemonAutostartResult => json!({"enabled":true,"unit_path":"/unit"}),
        SessionListResult => json!({"sessions":[summary()],"next_cursor":"next"}),
        SessionCreateResult => json!({"session":summary()}), SessionForkResult => json!({"session":summary()}),
        SessionAttachResult => json!({"session_id":"s","replay_from":8}),
        SessionTree => json!({"revision":2,"selected":4,"root_checkpoint":"root","entries":[{"id":4,"parent_id":0,
            "kind":"user","timestamp_ms":-1,"text":"Prompt","label":"Start","checkpoint":"digest",
            "before_checkpoint":"before","selected":true}],"backups":[{"journal_name":"journal","target_id":"target",
            "backup_id":"backup","state":"completed","recovered_by":"recovery"}]}),
        SessionTreeActionResult => json!({}),
        SessionBlockDetailResult => json!({"output":"full","raw_input":"{\"path\":\"/file\"}","raw_result":"{\"ok\":true}"}),
        DraftUpdateResult => json!({"revision":4}), TurnSubmitResult => json!({"turn_id":"t"}),
        RestoredInput => json!({"text":"Queued text","attachments":[],"skills":[]}),
        TurnCancelResult => json!({"restored_draft":draft(),"restored":[{"text":"Queued text","attachments":[],"skills":[]}]}),
        TurnRetractResult => json!({"restored_draft":null,"restored":[]}),
        TurnBackgroundResult => json!({"turn_id":"background"}),
        CommandListResult => json!({"commands":[{"name":"model","aliases":["m"],"args":"[model]","description":"Select model","category":"session"}]}),
        CompleteResult => json!({"items":[{"label":"src/","insert":"src/","detail":"Directory"},
            {"label":"src/main.zig","insert":"src/main.zig","detail":"file","matched_spans":[{"byte_start":4,"byte_end":8}]}]}),
        Suggestion => json!({"text":"Continue"}),
        SettingsSnapshot => json!({"scope":"profile","workspace_root":"/workspace","rows":[{"id":"animations",
            "category":"appearance","category_label":"Appearance","label":"Animations","description":"Motion preference",
            "value":"full","display_value":"Full","enabled":true,"gated":false,
            "options":[{"value":"full","label":"Full","description":"All animations"}],"effective":"full","unavailable":null,"parent":null}],
            "providers":["local","remote"]}),
        ModelListSnapshot => json!({"kind":"models","count":1,"shown_count":1,"more_count":0,"private_models_hidden":false,
            "ids":["model"],"models":[{"id":"model","source":"provider","context_window":1000,"max_output_tokens":100,"reasoning_efforts":["high"]}]}),
        CrewSnapshot => enriched_crew(),
        BlobPutResult => json!({"blob_id":"image"}), BlobGetResult => json!({"data_b64":"YWJj","eof":true}),
        RemoteMachinesResult => json!({"machines":[machine.clone()],"signed_in":true,"remote_access":true,"access_state":"enabled"}),
        RemoteMachinesResult => json!({"machines":[],"signed_in":false,"remote_access":true,"access_state":"signed_out"}),
        RemoteConnectResult => json!({"machine":machine}),
        RemoteFrame => json!({"ch":1,"t":"open","d":"{\"jsonrpc\":\"2.0\"}\n"}),
        PermissionResponse => json!({"choice_id":"once","feedback":"Proceed"}),
        QuestionResponse => json!({"answers":[{"id":"q","selected":["option"],"other":"Other text"}]}),
        SecretResponse => json!({"secret":"secret-value"}),
        ConfirmResponse => json!({"confirmed":true,"typed":"RESTORE"}),
        FormResponse => json!({"values":{"enabled":true,"timeout":30,"name":"Provider"}}),
        ChoiceResponse => json!({"selected":["one","two"]}),
        DaemonVersionMismatchData => json!({"code":"daemon_version_mismatch","daemon_protocol":2,"idle":false}),
        DraftConflictData => json!({"code":"draft_conflict","draft":draft()}),
        ApplicationErrorData => json!({"code":"permission_denied"}),
    }
}

#[test]
fn null_locale_uses_profile_resolution_and_plain_acp_meta_is_optional() {
    let value: InitializeParams = serde_json::from_value(json!({"protocolVersion":1,
        "clientInfo":{"name":"desktop","version":"1"},"_meta":{"reirin":{"reirin_protocol":1,
        "client_kind":"desktop","locale":null,"capabilities":[]}}}))
    .unwrap();
    assert_eq!(value.meta.unwrap().reirin.unwrap().locale, None);
    let acp: InitializeParams = serde_json::from_value(
        json!({"protocolVersion":1,"clientInfo":{"name":"acp","version":"1"}}),
    )
    .unwrap();
    assert!(acp.meta.is_none());
}

#[test]
fn gateway_rest_shapes_preserve_nullable_credentials_and_timestamps() {
    wire::<GatewayEnrollParams>(
        json!({"public_key_b64":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","name":"Build host","platform":"linux"}),
    );
    wire::<GatewayEnrollResult>(
        json!({"daemon_id":"d_0123456789abcdef","device_token":"rd_credential"}),
    );
    wire::<GatewayMachinesResult>(
        json!({"machines":[{"daemon_id":"d_0123456789abcdef","name":"Build host","platform":"linux",
            "public_key_b64":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","online":true,"last_seen":null,"created_at":1790000000}]}),
    );
    wire::<GatewayMachineRevokeResult>(json!({"revoked":"d_0123456789abcdef"}));
}

#[test]
fn permission_and_usage_snapshots_retain_canonical_extensions() {
    wire::<PermissionsSnapshot>(json!({"kind":"permissions","mode":"ask","grant_count":1,
        "grant_scope":"session","full_access_acknowledged":false,"runtime_grants_available":true,"rules_scope":"persistent_config",
        "rules":[{"permission":"read","pattern":"/workspace/**","action":"allow"}],
        "grants":[{"tool_name":"read","target_path":"/workspace/file","display_target":"file"}],
        "saved_rules":[{"id":7,"decision":"deny","display_identity":"execute rm","generation":2}],
        "rules_view":"effective","user_shadowed_by_local":true}));
    wire::<UsageSnapshot>(
        json!({"kind":"usage","schema_version":1,"period":"session","history_turns":3,
        "snapshot_time_ms":1000,"window_start_ms":0,
        "coverage":{"status":"not_started","started_at_ms":null,"full_window":false},
        "completeness":"complete","totals":null,"models":[],
        "future_measurement":{"nullable":null}}),
    );
}

#[test]
fn explicit_null_fields_roundtrip_without_normalization() {
    wire::<Suggestion>(json!({"text":null}));
    wire::<SessionEvent>(json!({"session_id":"s","seq":1,"type":"suggestion","text":null}));
    wire::<Block>(json!({"block_id":"b","kind":"user","created_at_ms":1,
        "text":"Prompt","images":[],"skills":[],"steering":false,"queued":null}));
    wire::<InitializeReirinParams>(
        json!({"reirin_protocol":1,"client_kind":"desktop","capabilities":[],"locale":null}),
    );
    wire::<SessionTree>(json!({"revision":1,"selected":0,"root_checkpoint":null,
        "entries":[{"id":0,"parent_id":0,"kind":"root","timestamp_ms":1,"text":"Root","selected":true,
            "label":null,"checkpoint":null,"before_checkpoint":null}],
        "backups":[{"journal_name":"j","target_id":"target","backup_id":"backup","state":"completed","recovered_by":null}]}));
    wire::<SettingRow>(
        json!({"id":"effort","category":"model","category_label":"Model","label":"Effort",
        "description":"Reasoning effort","value":"default","display_value":"Default","enabled":true,
        "gated":false,"unavailable":null,"parent":null,"effective":null,
        "options":[{"value":"default","label":"Default","description":null}]}),
    );
    wire::<RpcFailure>(
        json!({"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}),
    );
}

#[test]
fn tool_presentation_and_evidence_use_the_host_wire_schema() {
    wire::<ToolBlock>(
        json!({"tool_call_id":"call","name":"read","title":"Reading",
        "tool_kind":"read","status":"completed","args_summary":"file","output_truncated":false}),
    );
    wire::<ToolBlock>(json!({"tool_call_id":"shell","name":"shell","title":"Ran",
        "tool_kind":"execute","status":"completed","args_summary":"zig version","output_truncated":false,
        "presentation":{"title":"Ran","summary":"zig version","terminal_action":"run","command":"zig version",
            "process":{"kind":"exit_code","code":0}}}));
    wire::<ToolBlock>(
        json!({"tool_call_id":"cancelled-shell","name":"shell","title":"Cancelled",
        "tool_kind":"execute","status":"failed","outcome":"cancelled","args_summary":"sh held.sh","output_truncated":false,
        "presentation":{"title":"Cancelled","summary":"sh held.sh","terminal_action":"run","command":"sh held.sh"}}),
    );
    wire::<ToolPresentation>(
        json!({"title":"Observed","activity_kind":"command","terminal_action":"interact",
        "command":"sleep 2","process":{"kind":"signal","code":9}}),
    );
    wire::<ToolPresentation>(
        json!({"title":"reviewer","summary":"Review config  started in background","activity_kind":"subagent",
        "subagent":{"name":"reviewer","action":"message","outcome":"background"}}),
    );
    wire::<EvidenceCard>(json!({
        "done":{"condition":"Regression passes","proof_commands":["cargo test"],"verdict":"evidenced"},
        "commands":[
            {"command":"cargo test","exit":{"kind":"code","code":0},"after_last_edit":true},
            {"command":"killed","exit":{"kind":"signal"},"after_last_edit":false},
            {"command":"timed out","exit":{"kind":"timeout"},"after_last_edit":false},
            {"command":"unrecorded","exit":{"kind":"unknown"},"after_last_edit":false},
            {"command":"future","exit":{"kind":"future_status","detail":{"nullable":null}},"after_last_edit":false}
        ],
        "files_changed":["src/lib.rs"],
        "decisions":[{"kind":"reading","decision":"Inspect protocol","reason":"Contract ownership"}]
    }));
    wire::<EvidenceCard>(json!({"done":null,"commands":[],"files_changed":[],"decisions":[]}));
}

#[test]
fn background_turn_states_roundtrip_with_forward_compatibility() {
    for (state, expected) in [
        ("running", BackgroundTurnState::Running),
        ("waiting", BackgroundTurnState::Waiting),
        ("completed", BackgroundTurnState::Completed),
        ("cancelled", BackgroundTurnState::Cancelled),
        ("failed", BackgroundTurnState::Failed),
        (
            "future_state",
            BackgroundTurnState::Unknown("future_state".into()),
        ),
    ] {
        let value =
            json!({"turn_id":"background","title":"Review","state":state,"started_at_ms":1});
        let turn: BackgroundTurn = serde_json::from_value(value.clone()).unwrap();
        assert_eq!(turn.state, expected);
        assert_eq!(serde_json::to_value(turn).unwrap(), value);
        wire::<SessionEvent>(json!({"session_id":"s","seq":1,"type":"background",
            "background":[{"turn_id":"background","title":"Review","state":state,"started_at_ms":1}]}));
    }
}

#[test]
fn background_event_roundtrips_an_unknown_start_as_null() {
    wire::<SessionEvent>(json!({"session_id":"s","seq":1,"type":"background",
        "background":[{"turn_id":"background","title":"Review","state":"completed","started_at_ms":null}]}));
}

#[test]
fn enriched_crew_roundtrips_typed_roster_mission_catalog_and_cemetery() {
    let value = enriched_crew();
    let crew: CrewSnapshot = serde_json::from_value(value.clone()).unwrap();
    assert_eq!(crew.sampled_at_ms, 1793966405200);
    assert_eq!(crew.employees[0].kind, CrewEmployeeKind::Main);
    assert_eq!(crew.employees[0].state, CrewState::Tool);
    assert_eq!(crew.employees[0].facility, CrewFacilityId::Library);
    assert_eq!(crew.employees[0].tool, CrewToolFamily::Read);
    assert_eq!(crew.employees[0].tokens, u64::MAX);
    assert_eq!(crew.hidden_employees, 2);
    assert_eq!(crew.facilities[0].occupants, ["main"]);
    assert_eq!(crew.mission.stages[1].state, CrewStageState::InProgress);
    assert_eq!(crew.services.planner, CrewState::Thinking);
    assert!(crew.awaiting_user);
    assert_eq!(crew.achievement_catalog.len(), 7);
    assert_eq!(
        crew.achievement_catalog[6].condition_id,
        "ach_condition_promotion"
    );
    assert_eq!(crew.cemetery.records[0].root_turn_id, u64::MAX);
    assert_eq!(
        crew.cemetery.records[0].outcome,
        CrewMemorialOutcome::Completed
    );
    assert_eq!(
        crew.cemetery.records[0].memorial.as_ref().unwrap().cause,
        "Review complete"
    );
    assert!(crew.cemetery.records[1].ended_at_ms.is_none());
    assert!(crew.cemetery.records[1].memorial.is_none());
    assert_eq!(serde_json::to_value(crew).unwrap(), value);
}

#[test]
fn legacy_crew_deserializes_with_defaults_and_reencodes_as_enriched_contract() {
    let crew: CrewSnapshot = serde_json::from_value(legacy_crew()).unwrap();
    assert_eq!(crew.xp, 10);
    assert_eq!(crew.sampled_at_ms, 0);
    assert!(crew.employees.is_empty());
    assert_eq!(crew.hidden_employees, 0);
    assert!(crew.facilities.is_empty());
    assert_eq!(crew.mission, CrewMission::default());
    assert_eq!(crew.services, CrewServices::default());
    assert!(!crew.awaiting_user);
    assert_eq!(crew.cemetery, CrewCemetery::default());
    assert!(crew.achievement_catalog.is_empty());
    let encoded = serde_json::to_value(&crew).unwrap();
    assert_eq!(encoded["sampled_at_ms"], 0);
    assert_eq!(encoded["cemetery"]["source_error"], Value::Null);
    assert_eq!(
        serde_json::from_value::<CrewSnapshot>(encoded).unwrap(),
        crew
    );
}

#[test]
fn crew_event_is_known_and_preserves_the_full_enriched_snapshot() {
    let value = json!({"session_id":"s","seq":9,"type":"crew","crew":enriched_crew()});
    let event: SessionEvent = serde_json::from_value(value.clone()).unwrap();
    let SessionEventPayload::Crew(payload) = &event.payload else {
        panic!("crew events must use the known typed variant")
    };
    assert_eq!(payload.crew.employees[0].id, "main");
    assert_eq!(serde_json::to_value(event).unwrap(), value);
    let legacy: SessionEvent = serde_json::from_value(
        json!({"session_id":"s","seq":10,"type":"crew","crew":legacy_crew()}),
    )
    .unwrap();
    assert!(matches!(legacy.payload, SessionEventPayload::Crew(_)));
    assert!(
        serde_json::from_value::<SessionEvent>(json!({"session_id":"s","seq":11,"type":"crew"}))
            .is_err()
    );
}

#[test]
fn crew_cemetery_retains_failure_status_null_cursors_and_open_enum_values() {
    let mut value = enriched_crew();
    value["cemetery"]["available"] = json!(false);
    value["cemetery"]["source_error"] = json!("AccessDenied");
    value["cemetery"]["incomplete"] = json!(true);
    value["cemetery"]["next_offset"] = Value::Null;
    value["employees"][0]["kind"] = json!("future_kind");
    value["employees"][0]["state"] = json!("future_state");
    value["employees"][0]["facility"] = json!("future_facility");
    value["employees"][0]["tool"] = json!("future_tool");
    value["mission"]["stages"][0]["state"] = json!("future_stage");
    value["cemetery"]["records"][0]["outcome"] = json!("future_outcome");
    wire::<CrewSnapshot>(value);
}

#[test]
fn resume_selector_and_handoff_shapes_roundtrip_without_losing_presence() {
    wire::<SessionAttachParams>(
        json!({"session_id":"s","since_seq":8,"workspace_root":"/workspace"}),
    );
    for (target, expected) in [
        ("remembered", ResumeTarget::Remembered),
        ("last", ResumeTarget::Last),
        (
            "future_selector",
            ResumeTarget::Unknown("future_selector".into()),
        ),
    ] {
        let value = json!({"resume_target":target,"workspace_root":"/workspace"});
        let request: SessionAttachParams = serde_json::from_value(value.clone()).unwrap();
        assert_eq!(request.session_id, None);
        assert_eq!(request.resume_target, Some(expected));
        assert_eq!(serde_json::to_value(request).unwrap(), value);
    }
    wire::<SessionDetachParams>(json!({"session_id":"s"}));
    wire::<SessionDetachParams>(json!({"session_id":"s","resume_handoff":false}));
    wire::<SessionDetachParams>(json!({"session_id":"s","resume_handoff":true}));
    wire::<SessionDetachParams>(json!({"session_id":"s","close":false}));
    wire::<SessionDetachParams>(json!({"session_id":"s","close":true}));
    wire::<SessionDetachParams>(json!({"session_id":"s","resume_handoff":true,"close":true}));
    assert!(
        serde_json::from_value::<SessionDetachParams>(json!({"session_id":"s","close":"true"}))
            .is_err()
    );
    for (value, expected) in [
        (json!({}), None),
        (json!({"resume_session_id":null}), Some(None)),
        (
            json!({"resume_session_id":"saved"}),
            Some(Some("saved".to_owned())),
        ),
    ] {
        let result: SessionDetachResult = serde_json::from_value(value.clone()).unwrap();
        assert_eq!(result.resume_session_id, expected);
        assert_eq!(serde_json::to_value(result).unwrap(), value);
    }
    assert!(
        serde_json::from_value::<SessionDetachResult>(json!({"resume_session_id":42})).is_err()
    );
}

#[test]
fn resume_errors_keep_stable_application_codes() {
    for (code, expected) in [
        ("no_remembered_session", ErrorCode::NoRememberedSession),
        (
            "remembered_session_unavailable",
            ErrorCode::RememberedSessionUnavailable,
        ),
        ("no_saved_sessions", ErrorCode::NoSavedSessions),
    ] {
        assert_eq!(ErrorCode::from(code), expected);
        let error: RpcError = serde_json::from_value(
            json!({"code":-32000,"message":"Localized error","data":{"code":code}}),
        )
        .unwrap();
        assert_eq!(error.application_code(), Some(expected));
        wire::<ErrorCode>(json!(code));
    }
}

#[test]
fn auth_rejections_keep_actionable_messages_and_typed_application_codes() {
    for (code, expected, message) in [
        (
            "provider_credential_unavailable",
            ErrorCode::ProviderCredentialUnavailable,
            "已配置的提供商凭据不可用。请通过 /provider 添加 API 密钥。",
        ),
        (
            "provider_settings_blocked",
            ErrorCode::ProviderSettingsBlocked,
            "プロファイル設定を修正して reirin を再起動してから、メッセージを送信してください。",
        ),
    ] {
        assert_eq!(ErrorCode::from(code), expected);
        for notice_id in [None, Some("auth-rejection-1")] {
            let mut data = json!({"code":code});
            if let Some(id) = notice_id {
                data["notice_block_id"] = json!(id);
            }
            let typed: ApplicationErrorData = serde_json::from_value(data.clone()).unwrap();
            assert_eq!(typed.code, expected);
            assert_eq!(typed.notice_block_id.as_deref(), notice_id);
            assert_eq!(serde_json::to_value(typed).unwrap(), data);
            let raw = json!({"code":-32000,"message":message,"data":data});
            let error: RpcError = serde_json::from_value(raw.clone()).unwrap();
            assert_eq!(error.application_code(), Some(expected.clone()));
            assert_eq!(error.message, message);
            assert_eq!(serde_json::to_value(error).unwrap(), raw);
        }
        wire::<ErrorCode>(json!(code));
    }
}

#[test]
fn workspace_prompt_history_shapes_preserve_order_and_signed_timestamps() {
    wire::<HistoryListParams>(json!({"workspace_root":"/workspace"}));
    wire::<HistoryListParams>(json!({"workspace_root":"/workspace","limit":0}));
    wire::<HistoryListParams>(json!({"workspace_root":"/workspace","limit":100}));
    wire::<HistoryListResult>(json!({"entries":[]}));
    let value = json!({"entries":[
        {"text":"Earlier prompt","timestamp_ms":-1},
        {"text":"Later prompt","timestamp_ms":2}
    ]});
    let result: HistoryListResult = serde_json::from_value(value.clone()).unwrap();
    assert_eq!(result.entries[0].text, "Earlier prompt");
    assert_eq!(result.entries[0].timestamp_ms, -1);
    assert_eq!(result.entries[1].text, "Later prompt");
    assert_eq!(serde_json::to_value(result).unwrap(), value);
    assert!(
        serde_json::from_value::<HistoryListParams>(
            json!({"workspace_root":"/workspace","limit":-1})
        )
        .is_err()
    );
}

#[test]
fn user_cards_roundtrip_exact_live_skill_tokens_and_image_ids() {
    let token = json!({"start":8,"end":15,"name":"review","path":"/skills/review/SKILL.md",
        "display_source":"workspace_codex","owns_trailing_separator":false});
    let value = json!({"block_id":"user","kind":"user","created_at_ms":0,
        "text":"inspect $review [Image #2]","images":[{"blob_id":"image","mime_type":"image/png","size":4,"image_id":2}],
        "skills":["review"],"steering":false,"queued":null,"skill_tokens":[token.clone()]});
    wire::<Block>(value);
    wire::<Draft>(
        json!({"revision":1,"text":"inspect $review","attachments":[],"skills":["review"],"skill_tokens":[token]}),
    );
    let legacy: Block =
        serde_json::from_value(json!({"block_id":"legacy","kind":"user","created_at_ms":0,
        "text":"$review","images":[{"blob_id":"old","mime_type":"image/png","size":4}],
        "skills":["review"],"steering":false,"queued":null}))
        .unwrap();
    let BlockPayload::User(user) = legacy.payload else {
        panic!("expected user block")
    };
    assert!(user.skill_tokens.is_none());
    assert!(user.images[0].image_id.is_none());
}

#[test]
fn user_prompt_correction_preserves_original_edits_and_effective_text() {
    let value = json!({"block_id":"user","kind":"user","created_at_ms":0,
        "text":"Review the protocol","images":[],"skills":[],"steering":false,"queued":null,
        "correction":{"original":"Review teh protocol","edits":[{"from":"teh","to":"the"}]}});
    let block: Block = serde_json::from_value(value.clone()).unwrap();
    let BlockPayload::User(user) = &block.payload else {
        panic!("expected user block")
    };
    assert_eq!(user.text, "Review the protocol");
    let correction = user.correction.as_ref().unwrap();
    assert_eq!(correction.original, "Review teh protocol");
    assert_eq!(correction.edits[0].from, "teh");
    assert_eq!(correction.edits[0].to, "the");
    assert_eq!(serde_json::to_value(block).unwrap(), value);
    wire::<PromptCorrection>(json!({"original":"No changes","edits":[]}));
    let absent: UserBlock = serde_json::from_value(
        json!({"text":"Unchanged","images":[],"skills":[],"steering":false,"queued":null}),
    )
    .unwrap();
    assert!(absent.correction.is_none());
    assert!(
        serde_json::to_value(absent)
            .unwrap()
            .get("correction")
            .is_none()
    );
}

#[test]
fn connection_configuration_roundtrips_typed_launch_defaults() {
    let value = json!({
        "environment":{"HOME":"/home/user","PATH":"/usr/bin"},
        "model":"provider/launch-model","log_file":"/home/user/acp.jsonl",
        "context_limits":{"skill_chunk_bytes":4096,"mcp_description_bytes":"off","tool_result_bytes":0},
        "additional_workspace_dirs":["/home/user/shared"],"no_additional_dirs":true,"locale":"ja",
        "launch":{"provider":"provider","model":"provider/launch-model","effort":"high","fast":false,
            "reply_style":"result_first","language":"zh"}
    });
    let request: ConnectionConfigureParams = serde_json::from_value(value.clone()).unwrap();
    assert_eq!(request.environment["HOME"], "/home/user");
    assert_eq!(request.locale, Some(Some(Locale::Ja)));
    let limits = request.context_limits.as_ref().unwrap();
    assert_eq!(limits["skill_chunk_bytes"], ContextLimit::Bytes(4096));
    assert_eq!(
        limits["mcp_description_bytes"],
        ContextLimit::Mode(ContextLimitMode::Off)
    );
    assert_eq!(request.launch.as_ref().unwrap().fast, Some(Some(false)));
    assert_eq!(serde_json::to_value(request).unwrap(), value);
    wire::<ConnectionConfigureParams>(json!({"environment":{}}));
    wire::<ConnectionConfigureResult>(json!({}));
    assert!(serde_json::from_value::<ConnectionConfigureParams>(json!({})).is_err());
    assert!(
        serde_json::from_value::<ConnectionConfigureParams>(
            json!({"environment":{},"context_limits":{"skill_chunk_bytes":-1}})
        )
        .is_err()
    );
    assert!(
        serde_json::from_value::<ConnectionConfigureParams>(
            json!({"environment":{},"launch":{"fast":"true"}})
        )
        .is_err()
    );
}

#[test]
fn connection_launch_null_members_preserve_no_override_presence() {
    let value = json!({"environment":{},"locale":null,"launch":{
        "provider":null,"model":null,"effort":null,"fast":null,"reply_style":null,"language":null
    }});
    let request: ConnectionConfigureParams = serde_json::from_value(value.clone()).unwrap();
    assert_eq!(request.locale, Some(None));
    assert_eq!(request.launch.as_ref().unwrap().fast, Some(None));
    assert_eq!(request.launch.as_ref().unwrap().provider, Some(None));
    assert_eq!(serde_json::to_value(request).unwrap(), value);
    wire::<ConnectionLaunch>(json!({}));
    wire::<ConnectionLaunch>(json!({"fast":false}));
}

#[test]
fn ordered_connection_eof_is_a_notification_without_a_result() {
    wire::<ConnectionEofParams>(json!({}));
    let value = json!({"jsonrpc":"2.0","method":"_reirin/connection/eof","params":{}});
    let message: RpcMessage = serde_json::from_value(value.clone()).unwrap();
    assert!(matches!(message, RpcMessage::Notification(_)));
    assert_eq!(serde_json::to_value(message).unwrap(), value);
    assert_eq!(ErrorCode::from("internal_error"), ErrorCode::InternalError);
    wire::<ErrorCode>(json!("internal_error"));
}

#[test]
fn attach_snapshot_and_replay_results_preserve_unsequenced_crew() {
    let snapshot = json!({"session":summary(),"seq":7,"blocks":[],"draft":draft(),
        "interactions":[],"status":{"phase":"idle","label":"Ready"},"progress":{"nodes":[]},
        "activity":[],"children":[],"background":[],"usage":{},
        "config":{"model":"model","provider":"provider","fast_mode":false,"permission_mode":"ask","full_access_acknowledged":false,
            "workspaces":["/workspace"],"notifications":{"turn_end":true,"attention_required":true,"max":false}},"crew":enriched_crew()});
    for value in [
        json!({"session_id":"s","snapshot":snapshot,"crew":enriched_crew()}),
        json!({"session_id":"s","replay_from":8,"crew":enriched_crew()}),
    ] {
        let result: SessionAttachResult = serde_json::from_value(value.clone()).unwrap();
        assert_eq!(result.crew.as_ref().unwrap().sampled_at_ms, 1793966405200);
        if let Some(snapshot) = &result.snapshot {
            assert_eq!(snapshot.seq, 7);
            assert!(snapshot.crew.is_some());
        }
        assert_eq!(serde_json::to_value(result).unwrap(), value);
    }
    wire::<SessionAttachResult>(json!({"session_id":"s","replay_from":8}));
}

#[test]
fn readonly_child_snapshot_uses_the_existing_direct_snapshot_shape() {
    wire::<SessionChildSnapshotParams>(json!({"session_id":"parent","child_session_id":"child"}));
    assert!(
        serde_json::from_value::<SessionChildSnapshotParams>(json!({"session_id":"parent"}))
            .is_err()
    );
    let mut session = summary();
    session["session_id"] = json!("child");
    let value = json!({"session":session,"seq":7,"blocks":[],"draft":draft(),
        "interactions":[],"status":{"phase":"idle","label":"Ready"},"progress":{"nodes":[]},
        "activity":[],"children":[],"background":[],"usage":{},
        "config":{"model":"model","provider":"provider","fast_mode":false,"permission_mode":"ask",
            "full_access_acknowledged":false,"workspaces":["/workspace"],
            "notifications":{"turn_end":true,"attention_required":true,"max":false}}});
    let result: SessionChildSnapshotResult = serde_json::from_value(value.clone()).unwrap();
    let SessionChildSnapshotResult::Inline(snapshot) = &result else {
        panic!("expected direct inline snapshot")
    };
    assert_eq!(snapshot.session.session_id, "child");
    assert_eq!(snapshot.seq, 7);
    assert!(snapshot.interactions.is_empty());
    assert_eq!(serde_json::to_value(result).unwrap(), value);
}

#[test]
fn readonly_background_snapshot_params_require_numeric_turn_identity() {
    wire::<SessionBackgroundSnapshotParams>(json!({"session_id":"s","turn_id":42}));
    for subscribe in [false, true] {
        wire::<SessionBackgroundSnapshotParams>(
            json!({"session_id":"s","turn_id":42,"subscribe":subscribe}),
        );
    }
    for value in [
        json!({"session_id":"s"}),
        json!({"turn_id":42}),
        json!({"session_id":"s","turn_id":"42"}),
    ] {
        assert!(serde_json::from_value::<SessionBackgroundSnapshotParams>(value).is_err());
    }
}

#[test]
fn background_unsubscribe_params_and_empty_result_roundtrip() {
    wire::<SessionBackgroundUnsubscribeParams>(json!({"session_id":"s","turn_id":42}));
    wire::<SessionBackgroundUnsubscribeResult>(json!({}));
    for value in [
        json!({"session_id":"s"}),
        json!({"turn_id":42}),
        json!({"session_id":"s","turn_id":"42"}),
    ] {
        assert!(serde_json::from_value::<SessionBackgroundUnsubscribeParams>(value).is_err());
    }
}

#[test]
fn readonly_background_snapshot_uses_the_direct_inline_shape() {
    let value = json!({"turn_id":42,"seq":7,"blocks":[{
        "block_id":"background-answer","created_at_ms":1,"kind":"assistant",
        "text":"Background result","streaming":false
    }]});
    wire::<BackgroundSnapshot>(value.clone());
    let result: SessionBackgroundSnapshotResult = serde_json::from_value(value.clone()).unwrap();
    let SessionBackgroundSnapshotResult::Inline(snapshot) = &result else {
        panic!("expected direct inline background snapshot")
    };
    assert_eq!(snapshot.turn_id, 42);
    assert_eq!(snapshot.seq, 7);
    assert_eq!(snapshot.blocks.len(), 1);
    assert_eq!(serde_json::to_value(result).unwrap(), value);
}

#[test]
fn readonly_background_blob_result_preserves_turn_and_snapshot_sequence() {
    let value = json!({"turn_id":42,"snapshot_seq":9,
        "snapshot_blob":{"blob_id":"background-snapshot","mime_type":"application/json",
            "size":8388609}});
    let result: SessionBackgroundSnapshotResult = serde_json::from_value(value.clone()).unwrap();
    let SessionBackgroundSnapshotResult::Blob(blob) = &result else {
        panic!("expected blob background snapshot")
    };
    assert_eq!(blob.turn_id, 42);
    assert_eq!(blob.snapshot_seq, 9);
    assert_eq!(blob.snapshot_blob.blob_id, "background-snapshot");
    assert_eq!(serde_json::to_value(result).unwrap(), value);
    for malformed in [
        json!({"turn_id":42,"blocks":[]}),
        json!({"turn_id":42,"seq":9}),
        json!({"snapshot_seq":9,"snapshot_blob":{"blob_id":"b","mime_type":"application/json","size":8388609}}),
        json!({"turn_id":42,"snapshot_blob":{"blob_id":"b","mime_type":"application/json","size":8388609}}),
    ] {
        assert!(serde_json::from_value::<SessionBackgroundSnapshotResult>(malformed).is_err());
    }
}

#[test]
fn full_access_acknowledgement_flags_are_required_observed_booleans() {
    wire::<PermissionsAcknowledgeFullAccessParams>(json!({}));
    for acknowledged in [false, true] {
        let result = if acknowledged {
            json!({"acknowledged":true})
        } else {
            json!({"acknowledged":false,"message":"无法保存设置"})
        };
        let typed: PermissionsAcknowledgeFullAccessResult =
            serde_json::from_value(result.clone()).unwrap();
        assert_eq!(typed.acknowledged, acknowledged);
        assert_eq!(
            typed.message.as_deref(),
            if acknowledged {
                None
            } else {
                Some("无法保存设置")
            }
        );
        assert_eq!(serde_json::to_value(typed).unwrap(), result);
        let config = json!({"model":"model","provider":"provider","fast_mode":false,
            "permission_mode":"full-access","full_access_acknowledged":acknowledged,
            "workspaces":["/workspace"],"notifications":{"turn_end":true,"attention_required":true,"max":false}});
        let typed: SessionConfig = serde_json::from_value(config.clone()).unwrap();
        assert_eq!(typed.full_access_acknowledged, acknowledged);
        assert_eq!(serde_json::to_value(typed).unwrap(), config);
        wire::<SessionEvent>(json!({"session_id":"s","seq":1,"type":"config","config":config}));
        let permissions = json!({"kind":"permissions","mode":"full-access","full_access_acknowledged":acknowledged,
            "grant_count":0,"grant_scope":"session","runtime_grants_available":true,
            "rules_scope":"persistent_config","rules":[],"grants":[]});
        let typed: PermissionsSnapshot = serde_json::from_value(permissions.clone()).unwrap();
        assert_eq!(typed.full_access_acknowledged, acknowledged);
        assert_eq!(serde_json::to_value(typed).unwrap(), permissions);
        let mut missing_config = config;
        missing_config
            .as_object_mut()
            .unwrap()
            .remove("full_access_acknowledged");
        assert!(serde_json::from_value::<SessionConfig>(missing_config).is_err());
        let mut missing_permissions = permissions;
        missing_permissions
            .as_object_mut()
            .unwrap()
            .remove("full_access_acknowledged");
        assert!(serde_json::from_value::<PermissionsSnapshot>(missing_permissions).is_err());
    }
    assert!(
        serde_json::from_value::<PermissionsAcknowledgeFullAccessResult>(
            json!({"acknowledged":null})
        )
        .is_err()
    );
}

#[test]
fn resolved_session_notifications_are_required_explicit_booleans() {
    for bits in 0..8 {
        let turn_end = bits & 1 != 0;
        let attention_required = bits & 2 != 0;
        let max = bits & 4 != 0;
        let notifications =
            json!({"turn_end":turn_end,"attention_required":attention_required,"max":max});
        let typed: SessionNotifications = serde_json::from_value(notifications.clone()).unwrap();
        assert_eq!(typed.turn_end, turn_end);
        assert_eq!(typed.attention_required, attention_required);
        assert_eq!(typed.max, max);
        assert_eq!(serde_json::to_value(typed).unwrap(), notifications);
        let config = json!({"model":"model","provider":"provider","fast_mode":false,
            "permission_mode":"ask","full_access_acknowledged":false,
            "workspaces":["/workspace"],"notifications":notifications});
        wire::<SessionConfig>(config.clone());
        wire::<SessionEvent>(json!({"session_id":"s","seq":1,"type":"config","config":config}));
        let mut missing = config;
        missing.as_object_mut().unwrap().remove("notifications");
        assert!(serde_json::from_value::<SessionConfig>(missing).is_err());
    }
    for field in ["turn_end", "attention_required", "max"] {
        let mut missing = json!({"turn_end":false,"attention_required":false,"max":false});
        missing.as_object_mut().unwrap().remove(field);
        assert!(serde_json::from_value::<SessionNotifications>(missing).is_err());
        let mut null = json!({"turn_end":false,"attention_required":false,"max":false});
        null[field] = Value::Null;
        assert!(serde_json::from_value::<SessionNotifications>(null).is_err());
    }
}

#[test]
fn trace_snapshot_is_a_direct_blob_ref_and_retains_the_saved_path_notice() {
    let blob =
        json!({"blob_id":"trace-blob","mime_type":"text/markdown","size":321,"name":"trace.md"});
    let value = json!({"kind":"snapshot","snapshot_type":"trace","snapshot":blob,
        "text":"Trace saved to /workspace/trace.md"});
    let result: CommandOutcome = serde_json::from_value(value.clone()).unwrap();
    let CommandOutcome::Snapshot(snapshot) = &result else {
        panic!("expected snapshot outcome")
    };
    assert_eq!(snapshot.snapshot_type, "trace");
    assert_eq!(
        snapshot.text.as_deref(),
        Some("Trace saved to /workspace/trace.md")
    );
    let reference: BlobRef = serde_json::from_value(snapshot.snapshot.clone()).unwrap();
    assert_eq!(reference.blob_id, "trace-blob");
    assert_eq!(reference.mime_type, "text/markdown");
    assert_eq!(reference.size, 321);
    assert_eq!(serde_json::to_value(result).unwrap(), value);
    wire::<BlobRef>(blob.clone());
    wire::<SnapshotOutcome>(json!({"snapshot_type":"trace","snapshot":blob}));
}

#[test]
fn attach_blob_results_preserve_identity_sequence_and_unsequenced_crew() {
    let value = json!({"session_id":"s","snapshot_seq":7,
        "snapshot_blob":{"blob_id":"snapshot","mime_type":"application/json","size":8388609,"name":"snapshot.json"},
        "crew":enriched_crew()});
    let result: SessionAttachResult = serde_json::from_value(value.clone()).unwrap();
    assert_eq!(result.session_id, "s");
    assert_eq!(result.snapshot_seq, Some(7));
    assert_eq!(
        result.snapshot_blob.as_ref().unwrap().mime_type,
        "application/json"
    );
    assert!(result.snapshot.is_none());
    assert!(result.crew.is_some());
    assert_eq!(serde_json::to_value(result).unwrap(), value);
    assert!(serde_json::from_value::<SessionAttachResult>(json!({"replay_from":8})).is_err());
}

#[test]
fn readonly_child_blob_result_is_distinct_from_the_direct_inline_snapshot() {
    let value = json!({"child_session_id":"child","snapshot_seq":9,
        "snapshot_blob":{"blob_id":"child-snapshot","mime_type":"application/json","size":8388609}});
    let result: SessionChildSnapshotResult = serde_json::from_value(value.clone()).unwrap();
    let SessionChildSnapshotResult::Blob(blob) = &result else {
        panic!("expected blob snapshot")
    };
    assert_eq!(blob.child_session_id, "child");
    assert_eq!(blob.snapshot_seq, 9);
    assert_eq!(blob.snapshot_blob.blob_id, "child-snapshot");
    assert_eq!(serde_json::to_value(result).unwrap(), value);
    assert!(serde_json::from_value::<SessionChildSnapshotResult>(json!({"child_session_id":"child",
        "snapshot_blob":{"blob_id":"child-snapshot","mime_type":"application/json","size":8388609}})).is_err());
}

#[test]
fn block_detail_preserves_exact_inline_strings_and_blob_alternatives() {
    let input = "{\"path\":\"资料.txt\"}\n";
    let result_text = "{\"ok\":true}\n";
    let inline = json!({"output":"Full output\n","raw_input":input,"raw_result":result_text});
    let result: SessionBlockDetailResult = serde_json::from_value(inline.clone()).unwrap();
    assert_eq!(result.raw_input.as_deref(), Some(input));
    assert_eq!(result.raw_result.as_deref(), Some(result_text));
    assert!(result.output_blob.is_none());
    assert!(result.raw_input_blob.is_none());
    assert!(result.raw_result_blob.is_none());
    assert_eq!(serde_json::to_value(result).unwrap(), inline);
    let blob = json!({
        "output_blob":{"blob_id":"output","mime_type":"text/plain","size":4194305},
        "raw_input_blob":{"blob_id":"input","mime_type":"application/json","size":4194305},
        "raw_result_blob":{"blob_id":"result","mime_type":"text/plain","size":4194305}
    });
    let result: SessionBlockDetailResult = serde_json::from_value(blob.clone()).unwrap();
    assert!(result.output.is_none());
    assert!(result.raw_input.is_none());
    assert!(result.raw_result.is_none());
    assert_eq!(result.output_blob.as_ref().unwrap().mime_type, "text/plain");
    assert_eq!(
        result.raw_input_blob.as_ref().unwrap().mime_type,
        "application/json"
    );
    assert_eq!(
        result.raw_result_blob.as_ref().unwrap().mime_type,
        "text/plain"
    );
    assert_eq!(serde_json::to_value(result).unwrap(), blob);
    wire::<SessionBlockDetailResult>(json!({"output":"Inline output",
        "raw_input_blob":{"blob_id":"input","mime_type":"application/json","size":4194305},
        "raw_result":"Inline result"}));
    wire::<SessionBlockDetailResult>(json!({"output":"Saved preview",
        "raw_input":"{}","raw_result_unavailable":true}));
    assert!(
        serde_json::from_value::<SessionBlockDetailResult>(json!({"raw_input":{"path":"file"}}))
            .is_err()
    );
    assert!(
        serde_json::from_value::<SessionBlockDetailResult>(json!({"raw_result":{"ok":true}}))
            .is_err()
    );
}

#[test]
fn draft_attachments_without_spans_keep_the_existing_flat_blob_shape() {
    let attachment =
        json!({"blob_id":"image","mime_type":"image/png","size":42,"name":"paste.png"});
    let value = json!({"revision":3,"text":"[Image #1]","attachments":[attachment],"skills":[]});
    let draft: Draft = serde_json::from_value(value.clone()).unwrap();
    assert_eq!(draft.attachments[0].blob.blob_id, "image");
    assert!(draft.attachments[0].span.is_none());
    assert_eq!(serde_json::to_value(draft).unwrap(), value);
    wire::<DraftAttachment>(attachment.clone());
    wire::<DraftUpdateParams>(
        json!({"session_id":"s","base_revision":3,"text":"[Image #1]",
        "attachments":[attachment],"skills":[]}),
    );
}

#[test]
fn draft_attachment_spans_preserve_utf8_byte_offsets_and_literal_tokens() {
    let prefix = "你好 [Image #1] literal ";
    let token = "[Image #1]";
    let text = format!("{prefix}{token} tail");
    let start = u32::try_from(prefix.len()).unwrap();
    let end = start + u32::try_from(token.len()).unwrap();
    let attachment = json!({"blob_id":"image","mime_type":"image/png","size":42,
        "span":{"start":start,"end":end}});
    let value = json!({"revision":4,"text":text,"attachments":[attachment],"skills":[]});
    let draft: Draft = serde_json::from_value(value.clone()).unwrap();
    let span = draft.attachments[0].span.as_ref().unwrap();
    assert_eq!(span.start, start);
    assert_eq!(span.end, end);
    assert!(usize::try_from(start).unwrap() > prefix.chars().count());
    assert_eq!(
        &draft.text[usize::try_from(start).unwrap()..usize::try_from(end).unwrap()],
        token
    );
    assert_eq!(draft.text, text);
    assert_eq!(serde_json::to_value(draft).unwrap(), value);
    wire::<DraftAttachment>(attachment.clone());
    wire::<DraftUpdateParams>(json!({"session_id":"s","base_revision":3,"text":text,
        "attachments":[attachment],"skills":[]}));
    wire::<SessionEvent>(
        json!({"session_id":"s","seq":5,"type":"draft","origin_connection_id":7,"draft":value}),
    );
    wire::<TurnCancelResult>(json!({"restored_draft":value,"restored":[]}));
    wire::<DraftConflictData>(json!({"code":"draft_conflict","draft":value}));
    assert!(serde_json::from_value::<AttachmentSpan>(json!({"start":-1,"end":10})).is_err());
    assert!(
        serde_json::from_value::<AttachmentSpan>(json!({"start":0,"end":4294967296_u64})).is_err()
    );
}

fn file_presentation(row_count: Value, scope: Value) -> Value {
    json!({"version":1,"label":"edit_file dir/marker.txt","root_request":"Update the child marker",
        "child_work":{"request_id":"approval-9","child_id":"child-2","work_id":"work-3"},
        "explanation":null,"tool_arguments_preview":null,"command":null,"desktop":null,
        "file":{"kind":"edit","intent":"equality_disclosure","row_count":row_count,"scope":scope,
            "preview":{"path":"dir/marker.txt","path_basename_start":4,"path_source_truncated":true,
                "lines":[
                    {"op":"context","old_line":1,"new_line":1,"text":"unchanged"},
                    {"op":"deletion","old_line":2,"new_line":null,"text":"before"},
                    {"op":"addition","old_line":null,"new_line":2,"text":"after"},
                    {"op":"elision","old_line":null,"new_line":null,"text":"more lines"},
                    {"op":"notice","old_line":null,"new_line":null,"text":"trailing newline added"}],
                "additions":7,"deletions":5,"truncated":true}},
        "amendment_allowed":true,"confirmation_only":false})
}

fn permission_with(presentation: Value) -> Value {
    json!({"interaction_id":"p","kind":"permission","scope":"turn","title":"Permission needed","turn_id":"8",
        "origin":{"kind":"child","label":"reviewer"},"created_at_ms":1,
        "action":{"tool":"edit","summary":"edit_file dir/marker.txt","detail":"{}","targets":["dir/marker.txt"]},
        "risk_markers":[],"choices":[{"id":"once","label":"Allow once","scope":"once"}],
        "presentation":presentation})
}

#[test]
fn permission_presentation_v1_types_file_child_and_scope_without_losing_nulls() {
    for (row_count, scope) in [
        (json!(12), json!({"kind":"workspace_files","tail":null})),
        (
            Value::Null,
            json!({"kind":"external_tree","tail":"/shared/tree"}),
        ),
    ] {
        let raw = permission_with(file_presentation(row_count.clone(), scope.clone()));
        let interaction: Interaction = serde_json::from_value(raw.clone()).unwrap();
        assert_eq!(interaction.turn_id.as_deref(), Some("8"));
        assert_eq!(interaction.origin.kind, InteractionOriginKind::Child);
        let InteractionPayload::Permission(permission) = &interaction.payload else {
            panic!("expected permission")
        };
        let presentation = permission.presentation.as_ref().unwrap().v1().unwrap();
        assert_eq!(presentation.label, "edit_file dir/marker.txt");
        assert_eq!(
            presentation.root_request,
            Some(Some("Update the child marker".into()))
        );
        assert_eq!(presentation.command, Some(None));
        assert_eq!(
            presentation.child_work,
            Some(Some(PermissionChildWork {
                request_id: "approval-9".into(),
                child_id: "child-2".into(),
                work_id: "work-3".into()
            }))
        );
        let file = presentation.file.clone().flatten().unwrap();
        assert_eq!(file.kind, PermissionFileKind::Edit);
        assert_eq!(file.intent, PermissionFileIntent::EqualityDisclosure);
        assert_eq!(file.row_count, Some(row_count.as_u64()));
        assert_eq!(file.preview.path_basename_start, 4);
        let ops: Vec<_> = file
            .preview
            .lines
            .iter()
            .map(|line| line.op.clone())
            .collect();
        assert_eq!(
            ops,
            [
                FileLineOp::Context,
                FileLineOp::Deletion,
                FileLineOp::Addition,
                FileLineOp::Elision,
                FileLineOp::Notice
            ]
        );
        assert_eq!(file.preview.lines[1].new_line, Some(None));
        assert_eq!(
            file.scope.tail.clone().flatten().as_deref(),
            scope["tail"].as_str()
        );
        assert_eq!(serde_json::to_value(interaction).unwrap(), raw);
    }
}

#[test]
fn permission_presentation_types_desktop_and_confirmation_constraints() {
    for access in ["observe", "input"] {
        let raw = json!({"version":1,"label":"desktop machine/app","amendment_allowed":false,
            "confirmation_only":true,"desktop":{"access":access,"grant_target":"machine/app"}});
        let presentation: PermissionPresentation = serde_json::from_value(raw.clone()).unwrap();
        let v1 = presentation.v1().unwrap();
        assert!(!v1.amendment_allowed && v1.confirmation_only);
        let desktop = v1.desktop.clone().flatten().unwrap();
        assert_eq!(desktop.permission_name(), format!("desktop({access})"));
        assert_eq!(desktop.grant_target, "machine/app");
        assert_eq!(serde_json::to_value(presentation).unwrap(), raw);
    }
}

#[test]
fn absent_and_future_presentations_keep_the_generic_permission() {
    let mut raw = permission_with(Value::Null);
    raw.as_object_mut().unwrap().remove("presentation");
    let interaction: Interaction = serde_json::from_value(raw.clone()).unwrap();
    let InteractionPayload::Permission(permission) = &interaction.payload else {
        panic!("expected permission")
    };
    assert!(permission.presentation.is_none());
    assert_eq!(permission.action.summary, "edit_file dir/marker.txt");
    assert_eq!(serde_json::to_value(interaction).unwrap(), raw);

    let future =
        permission_with(json!({"version":2,"label":"future","hologram":{"nullable":null}}));
    let interaction: Interaction = serde_json::from_value(future.clone()).unwrap();
    let InteractionPayload::Permission(permission) = &interaction.payload else {
        panic!("expected permission")
    };
    assert!(matches!(
        permission.presentation,
        Some(PermissionPresentation::Unknown(_))
    ));
    assert!(permission.presentation.as_ref().unwrap().v1().is_none());
    assert_eq!(serde_json::to_value(interaction).unwrap(), future);

    let malformed = permission_with(json!({"version":1,"label":"missing booleans"}));
    assert!(serde_json::from_value::<Interaction>(malformed).is_err());
}

#[test]
fn interaction_file_review_is_inline_rows_or_one_json_blob() {
    let inline = json!({"lines":[
        {"op":"deletion","old_line":1,"new_line":null,"text":"Transport: ACP","elision_count":0},
        {"op":"addition","old_line":null,"new_line":1,"text":"Transport: JSON-RPC 2.0","elision_count":0},
        {"op":"elision","old_line":null,"new_line":null,"text":"","elision_count":40}],
        "additions":1,"deletions":1});
    let result: InteractionFileReviewResult = serde_json::from_value(inline.clone()).unwrap();
    let InteractionFileReviewResult::Inline(review) = &result else {
        panic!("expected inline review")
    };
    assert_eq!(review.lines[2].elision_count, 40);
    assert_eq!(serde_json::to_value(result).unwrap(), inline);
    let blob =
        json!({"review_blob":{"blob_id":"review","mime_type":"application/json","size":300000}});
    let result: InteractionFileReviewResult = serde_json::from_value(blob.clone()).unwrap();
    assert!(matches!(result, InteractionFileReviewResult::Blob(_)));
    assert_eq!(serde_json::to_value(result).unwrap(), blob);
}

#[test]
fn question_resolution_block_keeps_answers_other_text_and_cancellation() {
    let raw = json!({"block_id":"q","kind":"question_resolution","created_at_ms":4,"turn_id":"t",
        "questions":[{"prompt":"Which transport?","answers":["JSON-RPC"],"other_text":"over stdio"},
            {"prompt":"API key","answers":["(provided)"]},{"prompt":"Skipped"}],"cancelled":false});
    let block: Block = serde_json::from_value(raw.clone()).unwrap();
    let BlockPayload::QuestionResolution(resolution) = &block.payload else {
        panic!("expected question resolution")
    };
    assert!(!resolution.cancelled);
    assert!(resolution.tool_call_id.is_none());
    assert!(resolution.name.is_none());
    assert_eq!(
        resolution.questions[0].other_text.as_deref(),
        Some("over stdio")
    );
    assert!(resolution.questions[2].answers.is_none());
    assert_eq!(serde_json::to_value(block).unwrap(), raw);
    wire::<QuestionResolutionBlock>(json!({"questions":[{"prompt":"Proceed?"}],"cancelled":true}));
}

#[test]
fn question_resolution_history_keeps_tool_identity_for_lazy_detail() {
    let raw = json!({"block_id":"t42-question-call-question","kind":"question_resolution",
        "created_at_ms":4,"turn_id":"t42","tool_call_id":"call-question","name":"ask_user_question",
        "questions":[{"prompt":"Which runner?","answers":["Bun"]},
            {"prompt":"Review scope?","other_text":"Focused checks"}],"cancelled":false});
    let block: Block = serde_json::from_value(raw.clone()).unwrap();
    let BlockPayload::QuestionResolution(resolution) = &block.payload else {
        panic!("expected historical question resolution")
    };
    assert_eq!(resolution.tool_call_id.as_deref(), Some("call-question"));
    assert_eq!(resolution.name.as_deref(), Some("ask_user_question"));
    assert!(!resolution.cancelled);
    assert_eq!(resolution.questions[0].answers.as_ref().unwrap(), &["Bun"]);
    assert_eq!(
        resolution.questions[1].other_text.as_deref(),
        Some("Focused checks")
    );
    assert!(raw.get("raw_input").is_none());
    assert!(raw.get("raw_result").is_none());
    assert_eq!(serde_json::to_value(block).unwrap(), raw);
}

#[test]
fn code_action_block_keeps_card_title_group_and_full_source() {
    let raw = json!({"block_id":"t1-code_action-77","kind":"code_action","created_at_ms":4,"turn_id":"t1",
        "tool_call_id":"code_action_77","name":"code_action","title":"javascript  1.2s","status":"completed",
        "outcome":"completed","presentation_group_id":{"turn_id":1,"anchor_step_id":77},
        "source":"Checking.\n<reirin_code>\nreturn 1;\n</reirin_code>"});
    let block: Block = serde_json::from_value(raw.clone()).unwrap();
    let BlockPayload::CodeAction(card) = &block.payload else {
        panic!("expected code action card")
    };
    assert_eq!(card.title, "javascript  1.2s");
    assert_eq!(card.status, ToolStatus::Completed);
    assert_eq!(
        card.presentation_group_id.as_ref().unwrap().anchor_step_id,
        77
    );
    assert!(card.source.as_deref().unwrap().contains("<reirin_code>"));
    assert_eq!(serde_json::to_value(block).unwrap(), raw);
    wire::<CodeActionBlock>(
        json!({"tool_call_id":"code_action_1","name":"code_action","title":"lua","status":"in_progress"}),
    );
}

#[test]
fn permission_presentation_request_id_is_display_only_and_optional() {
    let mut raw = file_presentation(json!(2), json!({"kind":"workspace_files","tail":null}));
    raw["request_id"] = json!(9);
    let presentation: PermissionPresentation = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(presentation.v1().unwrap().request_id, Some(Some(9)));
    assert_eq!(serde_json::to_value(presentation).unwrap(), raw);
    raw["request_id"] = Value::Null;
    wire::<PermissionPresentation>(raw);
}

#[test]
fn credential_ready_config_roundtrips_optional_readiness() {
    let base = json!({"model":"model","provider":"provider","fast_mode":false,
        "permission_mode":"ask","full_access_acknowledged":false,"workspaces":[],
        "notifications":{"turn_end":false,"attention_required":false,"max":false}});
    let legacy: SessionConfig = serde_json::from_value(base.clone()).unwrap();
    assert_eq!(legacy.credential_ready, None);
    for ready in [true, false] {
        let mut config = base.clone();
        config["credential_ready"] = json!(ready);
        let typed: SessionConfig = serde_json::from_value(config.clone()).unwrap();
        assert_eq!(typed.credential_ready, Some(ready));
        assert_eq!(serde_json::to_value(typed).unwrap(), config);
        wire::<SessionEvent>(json!({"session_id":"s","seq":1,"type":"config","config":config}));
    }
}

#[test]
fn notice_visibility_is_typed_optional_on_events_and_blocks() {
    let legacy: Notice = serde_json::from_value(json!({"level":"info","text":"Saved"})).unwrap();
    assert_eq!(legacy.visibility, None);
    wire::<Notice>(json!({"level":"info","text":"Saved"}));
    for (wire_value, typed) in [
        ("compact_and_full", NoticeVisibility::CompactAndFull),
        ("full_only", NoticeVisibility::FullOnly),
        ("future", NoticeVisibility::Unknown("future".into())),
    ] {
        let notice: Notice = serde_json::from_value(
            json!({"level":"warning","text":"Detail","code":"context","visibility":wire_value}),
        )
        .unwrap();
        assert_eq!(notice.visibility, Some(typed));
        wire::<SessionEvent>(json!({"session_id":"s","seq":1,"type":"notice",
            "level":"warning","text":"Detail","code":"context","visibility":wire_value}));
        wire::<Block>(json!({"block_id":"n","kind":"notice","created_at_ms":1,
            "level":"warning","text":"Detail","visibility":wire_value}));
    }
}

#[test]
fn cancelling_is_a_known_status_phase() {
    let status: Status =
        serde_json::from_value(json!({"phase":"cancelling","label":"Cancelling"})).unwrap();
    assert_eq!(status.phase, StatusPhase::Cancelling);
    wire::<Status>(json!({"phase":"cancelling","label":"Cancelling"}));
}

#[test]
fn mcp_menu_request_shapes_roundtrip() {
    wire::<McpCatalogParams>(json!({"session_id":"s","section":"servers"}));
    wire::<McpCatalogParams>(json!({"session_id":"s","section":"servers",
        "since":"0000000000000000","wait_ms":1000}));
    wire::<McpCatalogParams>(json!({"session_id":"s","section":"servers",
        "since":null,"wait_ms":0}));
    wire::<McpCatalogParams>(json!({"session_id":"s","section":"tools","server":null}));
    for section in ["resources", "prompts"] {
        wire::<McpCatalogParams>(json!({"session_id":"s","section":section,"server":"docs"}));
        wire::<McpCompleteParams>(json!({"session_id":"s","section":section,
            "server":"docs","identity":"docs://{project}/{name}",
            "argument":{"name":"name","value":"re"},
            "context":[{"name":"project","value":"rune"}]}));
    }
    wire::<McpCompleteParams>(json!({"session_id":"s","section":"prompts",
        "server":"docs","identity":"review","argument":{"name":"topic","value":""},
        "context":[]}));
    wire::<McpPreviewParams>(json!({"session_id":"s","section":"tools","identity":"docs_search"}));
    wire::<McpPreviewParams>(json!({"session_id":"s","section":"tools","server":null,
        "identity":"docs_search","template":false,"arguments":[]}));
    wire::<McpPreviewParams>(
        json!({"session_id":"s","section":"resources","server":"docs",
        "identity":"docs://{project}","template":true,
        "arguments":[{"name":"project","value":"rune"}]}),
    );
    wire::<McpPreviewParams>(json!({"session_id":"s","section":"prompts","server":"docs",
        "identity":"review","arguments":[{"name":"topic","value":"protocol"}]}));
    for (action, expected) in [
        ("reload", McpAction::Reload),
        ("remove", McpAction::Remove),
        ("authenticate", McpAction::Authenticate),
        ("logout", McpAction::Logout),
        ("trust_approve", McpAction::TrustApprove),
        ("trust_reject", McpAction::TrustReject),
        ("trust_approve_all", McpAction::TrustApproveAll),
        ("trust_reset", McpAction::TrustReset),
    ] {
        let value = json!({"session_id":"s","action":action,"server":"docs"});
        let params: McpActionParams = serde_json::from_value(value.clone()).unwrap();
        assert_eq!(params.action, expected);
        wire::<McpActionParams>(value);
    }
    wire::<McpActionParams>(json!({"session_id":"s","action":"reload"}));
    wire::<McpActionParams>(json!({"session_id":"s","action":"reload","server":null,
        "transport":null,"name":null,"target":null,"arguments":null}));
    wire::<McpActionParams>(json!({"session_id":"s","action":"add","transport":"local",
        "name":"docs","target":"mcp-docs","arguments":"--root /workspace"}));
    wire::<McpActionParams>(json!({"session_id":"s","action":"add","transport":"http",
        "name":"docs","target":"https://example.test/mcp","arguments":null}));
    let with_env = json!({"session_id":"s","action":"add","transport":"local","name":"docs",
        "target":"npx","env":{"API_TOKEN":"a b","DEBUG":""}});
    let params: McpActionParams = serde_json::from_value(with_env.clone()).unwrap();
    assert_eq!(params.env.flatten().unwrap()["API_TOKEN"], "a b");
    wire::<McpActionParams>(with_env);
    wire::<AuthLoginParams>(json!({"account":"demo","password":"fixture-only"}));
    for (service, expected) in [("review", ServiceRun::Review), ("retro", ServiceRun::Retro)] {
        let value = json!({"session_id":"s","service":service});
        let params: ServicesRunParams = serde_json::from_value(value.clone()).unwrap();
        assert_eq!(params.service, expected);
        wire::<ServicesRunParams>(value);
    }
    for confirmed in [false, true] {
        wire::<McpConfirmParams>(
            json!({"session_id":"s","interaction_id":"i","confirmed":confirmed}),
        );
    }
    wire::<SkillsListParams>(json!({"session_id":"s"}));
    assert!(serde_json::from_value::<McpCatalogParams>(json!({"section":"servers"})).is_err());
    assert!(
        serde_json::from_value::<McpCompleteParams>(json!({"session_id":"s",
        "section":"prompts","server":"docs","identity":"review","context":[]}))
        .is_err()
    );
    assert!(
        serde_json::from_value::<McpConfirmParams>(json!({"session_id":"s",
        "interaction_id":"i","confirmed":"yes"}))
        .is_err()
    );
}

#[test]
fn mcp_action_and_confirm_intents_are_optional() {
    let action = json!({"session_id":"s","action":"remove","server":"docs"});
    let params: McpActionParams = serde_json::from_value(action.clone()).unwrap();
    assert!(params.intent_id.is_none());
    assert_eq!(serde_json::to_value(params).unwrap(), action);

    let raw = json!({"interaction_id":"menu-confirm","kind":"confirm","scope":"app","purpose":"mcp_confirm","title":"Remove server",
        "origin":{"kind":"root"},"created_at_ms":1,"prompt":"Remove docs?",
        "confirm_label":"Remove","danger":true});
    let interaction: Interaction = serde_json::from_value(raw.clone()).unwrap();
    let InteractionPayload::Confirm(confirm) = &interaction.payload else {
        panic!("expected confirm")
    };
    assert!(confirm.menu_intent_id.is_none());
    assert_eq!(serde_json::to_value(interaction).unwrap(), raw);
}

#[test]
fn mcp_action_and_confirm_intents_preserve_exact_tokens() {
    let token = "0123456789aBCDEFfedcba9876543210";
    let action = json!({"session_id":"s","action":"remove","server":"docs","intent_id":token});
    let params: McpActionParams = serde_json::from_value(action.clone()).unwrap();
    assert_eq!(params.intent_id.as_deref(), Some(token));
    assert_eq!(serde_json::to_value(&params).unwrap(), action);

    let raw = json!({"interaction_id":"menu-confirm","kind":"confirm","scope":"app","purpose":"mcp_confirm","title":"Remove server",
        "origin":{"kind":"root"},"created_at_ms":1,"prompt":"Remove docs?",
        "confirm_label":"Remove","danger":true,"menu_intent_id":token});
    let interaction: Interaction = serde_json::from_value(raw.clone()).unwrap();
    let InteractionPayload::Confirm(confirm) = &interaction.payload else {
        panic!("expected confirm")
    };
    assert_eq!(confirm.menu_intent_id.as_deref(), Some(token));
    assert_eq!(confirm.menu_intent_id, params.intent_id);
    assert_eq!(serde_json::to_value(interaction).unwrap(), raw);
}

fn mcp_server_catalog() -> Value {
    json!({"revision":"0123456789abcdef","servers":[{
        "name":"docs","identity":null,"source":"workspace","scope":"workspace",
        "workspace_admission":"pending","required":false,"transport":"stdio",
        "protocol_version":null,"connection":"disconnected","reloading":false,
        "authentication":"none","counts":{"tools":null,"resources":0,
            "resource_templates":null,"prompts":0},"failure":null
    }],"configuration_issues":["Workspace server needs approval"]})
}

#[test]
fn mcp_catalog_results_retain_nullable_observations_and_empty_capabilities() {
    let catalog = mcp_server_catalog();
    wire::<McpServerCatalog>(catalog.clone());
    let result: McpCatalogResult = serde_json::from_value(catalog.clone()).unwrap();
    let McpCatalogResult::Servers(servers) = &result else {
        panic!("expected server catalog")
    };
    assert_eq!(servers.servers[0].counts.tools, Some(None));
    assert_eq!(servers.servers[0].counts.resources, Some(Some(0)));
    assert_eq!(
        servers.servers[0].workspace_admission,
        Some(Some(McpWorkspaceAdmission::Pending))
    );
    assert_eq!(serde_json::to_value(result).unwrap(), catalog);
    for (connection, expected) in [
        ("disconnected", McpConnectionState::Disconnected),
        ("disabled", McpConnectionState::Disabled),
        ("connecting", McpConnectionState::Connecting),
        ("ready", McpConnectionState::Ready),
        ("failed", McpConnectionState::Failed),
        ("future", McpConnectionState::Unknown("future".into())),
    ] {
        let mut server = catalog["servers"][0].clone();
        server["connection"] = json!(connection);
        let decoded: McpServer = serde_json::from_value(server.clone()).unwrap();
        assert_eq!(decoded.connection, expected);
        wire::<McpServer>(server);
    }
    for (source, scope, transport, admission, authentication) in [
        ("profile", "profile", "http", Value::Null, "configured"),
        ("acp", "acp_session", "sse", Value::Null, "authenticated"),
        (
            "workspace",
            "workspace",
            "stdio",
            json!("approved"),
            "required",
        ),
        ("workspace", "workspace", "http", json!("rejected"), "none"),
    ] {
        let mut server = catalog["servers"][0].clone();
        server["source"] = json!(source);
        server["scope"] = json!(scope);
        server["transport"] = json!(transport);
        server["workspace_admission"] = admission;
        server["authentication"] = json!(authentication);
        server["identity"] = json!("docs-v2");
        server["protocol_version"] = json!("2025-06-18");
        server["required"] = json!(true);
        server["reloading"] = json!(true);
        server["failure"] = json!("Authentication required");
        wire::<McpServer>(server);
    }
    wire::<McpServer>(json!({"name":"docs","source":"profile","scope":"profile",
        "required":false,"transport":"stdio","connection":"ready","reloading":false,
        "authentication":"none","counts":{}}));
    for empty in [
        json!({"revision":"0","servers":[],"configuration_issues":[]}),
        json!({"tools":[]}),
        json!({"resources":[],"templates":[]}),
        json!({"prompts":[]}),
    ] {
        wire::<McpCatalogResult>(empty);
    }
    wire::<McpToolCatalog>(json!({"tools":["docs_search"]}));
    wire::<McpCatalogResult>(json!({"tools":["docs_search"]}));
    let resources = json!({"resources":[{"server_name":"docs","uri":"docs://readme",
        "name":"readme","title":null,"description":"Project readme","mime_type":"text/plain",
        "is_template":false}],"templates":[{"server_name":"docs","uri":"docs://{project}",
        "name":"project","title":"Project","description":null,"mime_type":null,"is_template":true}]});
    wire::<McpResourceCatalog>(resources.clone());
    wire::<McpCatalogResult>(resources);
    wire::<McpResource>(
        json!({"server_name":"docs","uri":"docs://readme","name":"readme",
        "is_template":false}),
    );
    let prompts = json!({"prompts":[{"server_name":"docs","name":"review","title":null,
        "description":"Review a project","arguments":[{"name":"project","description":null,
            "required":true},{"name":"topic","description":"Review focus","required":false}]}]});
    wire::<McpPromptCatalog>(prompts.clone());
    wire::<McpCatalogResult>(prompts);
    wire::<McpPrompt>(json!({"server_name":"docs","name":"review",
        "arguments":[{"name":"project","required":true}]}));
    assert!(serde_json::from_value::<McpCatalogResult>(json!({"resources":[]})).is_err());
}

#[test]
fn mcp_preview_completion_and_action_results_use_exact_reply_shapes() {
    wire::<McpPreviewResult>(json!({"display":"Untrusted MCP resource: safe content",
        "insert":"original\u{1b}[31m content\n原文"}));
    wire::<McpCompleteResult>(json!({"values":[]}));
    wire::<McpCompleteResult>(json!({"values":["rune","reirin"]}));
    for (feedback, failed) in [(Value::Null, false), (json!("Reload failed"), true)] {
        let mut value = mcp_server_catalog();
        value["feedback"] = feedback;
        value["failed"] = json!(failed);
        wire::<McpActionResult>(value.clone());
        let response: McpActionResponse = serde_json::from_value(value.clone()).unwrap();
        assert!(matches!(&response, McpActionResponse::Result(result) if result.failed == failed));
        assert_eq!(serde_json::to_value(response).unwrap(), value);
    }
    let value = json!({"kind":"interaction","interaction_id":"menu-confirm"});
    let response: McpActionResponse = serde_json::from_value(value.clone()).unwrap();
    assert!(matches!(&response, McpActionResponse::Interaction(result)
        if result.interaction_id == "menu-confirm"));
    assert_eq!(serde_json::to_value(response).unwrap(), value);
    assert!(serde_json::from_value::<McpActionResponse>(json!({"kind":"interaction"})).is_err());
    assert!(
        serde_json::from_value::<McpActionResponse>(json!({"kind":"open","open":"mcp"})).is_err()
    );
}

#[test]
fn skills_catalog_retains_exact_source_spellings_and_token_paths() {
    wire::<SkillsListResult>(json!({"skills":[]}));
    for (source, expected) in [
        ("workspace_reirin", SkillSource::WorkspaceReirin),
        ("workspace_shared", SkillSource::WorkspaceShared),
        ("workspace_opencode", SkillSource::WorkspaceOpencode),
        ("workspace_codex", SkillSource::WorkspaceCodex),
        ("workspace_claude", SkillSource::WorkspaceClaude),
        ("workspace_agents", SkillSource::WorkspaceAgents),
        ("workspace_claw", SkillSource::WorkspaceClaw),
        ("global_reirin", SkillSource::GlobalReirin),
        ("global_opencode", SkillSource::GlobalOpencode),
        ("global_codex", SkillSource::GlobalCodex),
        ("global_claude", SkillSource::GlobalClaude),
        ("global_agents", SkillSource::GlobalAgents),
        ("global_claw", SkillSource::GlobalClaw),
        (
            "future_source",
            SkillSource::Unknown("future_source".into()),
        ),
    ] {
        let value = json!({"skills":[{"name":"review","description":"Review changes",
            "path":"skill:0000000000000013:0/review","source":source}]});
        let result: SkillsListResult = serde_json::from_value(value.clone()).unwrap();
        assert_eq!(result.skills[0].source, expected);
        assert_eq!(result.skills[0].path, "skill:0000000000000013:0/review");
        assert_eq!(serde_json::to_value(result).unwrap(), value);
    }
}

#[test]
fn usage_dashboard_query_scopes_and_open_target_are_typed() {
    let open = json!({"kind":"open","open":"usage"});
    let outcome: CommandOutcome = serde_json::from_value(open.clone()).unwrap();
    assert!(matches!(&outcome, CommandOutcome::Open(value) if value.open == OpenTarget::Usage));
    assert_eq!(serde_json::to_value(outcome).unwrap(), open);
    for (scope, period) in [
        ("session", "session"),
        ("hours_24", "24h"),
        ("days_7", "7d"),
        ("days_30", "30d"),
    ] {
        wire::<UsageGetParams>(json!({"scope":scope}));
        wire::<UsageGetParams>(json!({"session_id":"s","scope":scope}));
        let mut result = json!({"kind":"usage","schema_version":1,"period":period,
            "snapshot_time_ms":1000,"window_start_ms":0,
            "coverage":{"status":"not_started","started_at_ms":null,"full_window":false},
            "completeness":"complete","totals":null,"models":[]});
        if scope == "session" {
            result["session_activity"] = json!({"api_duration_complete":true,
                "wall_duration_complete":false,"code_complete":true,
                "api_duration_ms":0,"wall_duration_ms":0,"lines_added":7,"lines_removed":2});
        }
        wire::<UsageSnapshot>(result);
    }
}

#[test]
fn form_actions_are_optional_ordered_and_answered_by_id() {
    let legacy = json!({"interaction_id":"f","kind":"form","scope":"app","purpose":"provider_addition","title":"Provider","origin":{"kind":"root"},
        "created_at_ms":1,"fields":[{"id":"name","label":"Name","type":"text","required":true}],
        "submit_label":"Continue"});
    wire::<Interaction>(legacy);
    let raw = json!({"interaction_id":"f","kind":"form","scope":"app","purpose":"provider_addition","title":"Provider","origin":{"kind":"root"},
        "created_at_ms":1,"fields":[{"id":"name","label":"Name","type":"text","required":true}],
        "submit_label":"Continue","actions":[{"id":"back","label":"Back","role":"back"},
            {"id":"next","label":"Continue","role":"submit"},{"id":"skip","label":"Skip","role":"future"}]});
    let interaction: Interaction = serde_json::from_value(raw.clone()).unwrap();
    let InteractionPayload::Form(form) = &interaction.payload else {
        panic!("expected form")
    };
    let roles: Vec<_> = form
        .actions
        .as_ref()
        .unwrap()
        .iter()
        .map(|a| a.role.clone())
        .collect();
    assert_eq!(
        roles,
        [
            FormActionRole::Back,
            FormActionRole::Submit,
            FormActionRole::Unknown("future".into())
        ]
    );
    assert_eq!(serde_json::to_value(interaction).unwrap(), raw);
    wire::<FormResponse>(json!({"values":{"name":"work"},"action":"next"}));
    wire::<FormResponse>(json!({"values":{}}));
}

#[test]
fn review_rows_retry_of_and_field_errors_are_additive() {
    let raw = json!({"interaction_id":"retry","kind":"form","scope":"app","purpose":"provider_addition","title":"Add provider",
        "origin":{"kind":"root"},"created_at_ms":2,
        "review_rows":[{"label":"Name","value":"work"},{"label":"Auth","value":"sk-…abcd"}],
        "retry_of":"first","submit_label":"Continue",
        "fields":[{"id":"url","label":"Base URL","type":"text","required":true,"error":"Enter a URL"},
            {"id":"key","label":"API key","type":"password","required":true}]});
    let interaction: Interaction = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(
        interaction.review_rows.as_ref().unwrap()[1].value,
        "sk-…abcd"
    );
    let InteractionPayload::Form(form) = &interaction.payload else {
        panic!("expected form")
    };
    assert_eq!(form.retry_of.as_deref(), Some("first"));
    assert_eq!(form.fields[0].error.as_deref(), Some("Enter a URL"));
    assert!(form.fields[1].error.is_none());
    assert_eq!(serde_json::to_value(interaction).unwrap(), raw);
    let choice = json!({"interaction_id":"c","kind":"choice","scope":"app","purpose":"provider_addition","title":"Confirm provider",
        "origin":{"kind":"root"},"created_at_ms":3,"review_rows":[{"label":"Protocol","value":"openai"}],
        "prompt":"Save?","options":[{"id":"save","label":"Save"}],"multi":false});
    wire::<Interaction>(choice);
}

#[test]
fn visual_block_event_and_methods_roundtrip_with_optional_scene_fields() {
    let action = json!({"visual_id":"arch-map","state_rev":3,"action_id":"inspect_node",
        "label":"Inspect registry.zig","payload":{"node":"registry"}});
    wire::<VisualAction>(action.clone());
    wire::<VisualAction>(json!({"visual_id":"v","state_rev":0,"action_id":"go","label":"Go"}));
    let raw = json!({"block_id":"t1-visual-1","kind":"visual","created_at_ms":7,"turn_id":"t1",
        "visual_id":"arch-map","title":"Architecture","summary":"3 modules","placement":"inline",
        "mode":"interactive","state_rev":3,"has_script":true,"closed":false,
        "scene":{"type":"text","text":"hello"},"state":{"step":1},"tick_ms":500,
        "data_sources":["rows"]});
    let block: Block = serde_json::from_value(raw.clone()).unwrap();
    let BlockPayload::Visual(visual) = &block.payload else {
        panic!("expected visual block")
    };
    assert_eq!(visual.placement, VisualPlacement::Inline);
    assert_eq!(visual.mode, VisualMode::Interactive);
    assert_eq!(serde_json::to_value(block).unwrap(), raw);
    wire::<Block>(
        json!({"block_id":"v2","kind":"visual","created_at_ms":1,"visual_id":"big",
        "title":"Big","summary":"","placement":"fullscreen","mode":"blocking","state_rev":0,
        "has_script":false,"closed":true,"scene_blob_id":"blob-1","interaction_id":"i1"}),
    );
    wire::<Block>(
        json!({"block_id":"u1","kind":"user","created_at_ms":2,"text":"Inspect registry.zig",
        "images":[],"skills":[],"steering":false,"queued":null,"visual_action":action.clone()}),
    );
    wire::<TurnSubmitParams>(json!({"session_id":"s","draft_revision":4,"mode":"prompt",
        "visual_action":action.clone()}));
    wire::<TurnSubmitParams>(json!({"session_id":"s","draft_revision":4,"mode":"prompt"}));
    let event = json!({"session_id":"s","seq":9,"type":"visual_state_changed","visual_id":"arch-map",
        "state_rev":4,"scene":{"type":"text","text":"next"},"state":{"step":2},"closed":false});
    let decoded: SessionEvent = serde_json::from_value(event.clone()).unwrap();
    assert!(matches!(
        decoded.payload,
        SessionEventPayload::VisualStateChanged(_)
    ));
    assert_eq!(serde_json::to_value(decoded).unwrap(), event);
    wire::<SessionEvent>(
        json!({"session_id":"s","seq":10,"type":"visual_state_changed",
        "visual_id":"arch-map","state_rev":5,"error":"reduce failed"}),
    );
    wire::<VisualDispatchParams>(json!({"session_id":"s","visual_id":"v","event":"step",
        "payload":{"by":1},"base_rev":3}));
    wire::<VisualDispatchParams>(json!({"session_id":"s","visual_id":"v","event":"reset"}));
    wire::<VisualDispatchResult>(
        json!({"visual_id":"v","state_rev":4,"scene":{"type":"text","text":"x"},
        "state":{}}),
    );
    wire::<VisualDispatchResult>(json!({"visual_id":"v","state_rev":3,"error":"stale base_rev"}));
    wire::<VisualQueryParams>(json!({"session_id":"s","visual_id":"v","source":"rows",
        "filter_field":"level","filter_op":"eq","filter_value":"error","search":"timeout",
        "sort_by":"ts","sort_dir":"desc","group_by":"source","offset":0,"limit":100}));
    wire::<VisualQueryParams>(json!({"session_id":"s","visual_id":"v","source":"rows"}));
    wire::<VisualQueryResult>(json!({"visual_id":"v","source":"rows","total":2,"offset":0,
        "limit":100,"columns":["a"],"rows":[{"a":1},{"a":2}],"groups":[{"key":"x","count":2}]}));
    wire::<VisualRasterParams>(json!({"session_id":"s","visual_id":"v","node_id":"chart",
        "width_px":640,"height_px":320,"theme":"dark","encoding":"png"}));
    wire::<VisualRasterResult>(json!({"visual_id":"v","node_id":"chart","width_px":640,
        "height_px":320,"encoding":"png","blob_id":"b1"}));
    wire::<Interaction>(
        json!({"interaction_id":"i1","title":"Choose a node","origin":{"kind":"root"},
        "created_at_ms":3,"scope":"turn","kind":"visual","visual_id":"arch-map","state_rev":3,
        "block_id":"t1-visual-1"}),
    );
}
