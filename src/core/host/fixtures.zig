const std = @import("std");
const crew_model = @import("../crew/model.zig");
const crew_roster = @import("../crew/roster.zig");
const crew_rules = @import("../crew/rules.zig");
const memorial = @import("../crew/memorial.zig");
const output_contracts = @import("../output/output_contracts.zig");
const encode = @import("encode.zig");
const localized = @import("../i18n/localized_text.zig");
const i18n = @import("../i18n/i18n.zig");
const gateway_login_messages = @import("../i18n/messages/gateway_login.zig");
const app_settings_messages = @import("../i18n/messages/app_settings.zig");
const commands_mod = @import("commands.zig");
const localized_text = @import("../i18n/localized_text.zig");
const queries = @import("queries.zig");
const settings = @import("settings.zig");
const settings_catalog = @import("../config/settings_catalog.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const provider_addition = @import("../config/provider_addition.zig");
const provider_wizard = @import("../app/provider_addition_runtime.zig");
const drafts = @import("drafts.zig");
const snapshot_transport = @import("snapshot_transport.zig");
const block_detail = @import("block_detail.zig");

const Allocator = std.mem.Allocator;
const fixture_directory = "desktop/fixtures/protocol";
const session_id = "session-protocol-demo";
const turn_id = "turn-protocol-demo";
const background_turn_id: u64 = 42;
const created_at_ms: i64 = 1_793_966_400_000;
const historical_question_json = "{\"block_id\":\"" ++ turn_id ++ "-question-call-question-protocol\",\"kind\":\"question_resolution\",\"turn_id\":\"" ++ turn_id ++ "\",\"created_at_ms\":1793966400000," ++
    "\"tool_call_id\":\"call-question-protocol\",\"name\":\"ask_user_question\",\"questions\":[{\"prompt\":\"Which runner?\",\"answers\":[\"Bun\"]},{\"prompt\":\"Review scope?\",\"other_text\":\"Focused checks\"}],\"cancelled\":false}";
// Reuses the decodable 1x1 RGBA PNG fixture from tools/filesystem/read_file.zig.
const diagram_png_base64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const diagram_png_size = std.base64.standard.Decoder.calcSizeForSlice(diagram_png_base64) catch unreachable;
const diagram_user_image_json = std.fmt.comptimePrint("{{\"blob_id\":\"blob-transport-diagram\",\"mime_type\":\"image/png\",\"size\":{d},\"name\":\"transport.png\",\"image_id\":1}}", .{diagram_png_size});
const draft_text = "Explain $protocol-review reconnect sequence. [Image #1]";
const draft_attachment_json = std.fmt.comptimePrint("{{\"blob_id\":\"blob-transport-diagram\",\"mime_type\":\"image/png\",\"size\":{d},\"name\":\"transport.png\",\"source_path\":\"/workspace/reirin/transport.png\",\"span\":{{\"start\":{d},\"end\":{d}}}}}", .{ diagram_png_size, draft_text.len - "[Image #1]".len, draft_text.len });
const trace_blob_id = "blob-trace-diagnostic";
const trace_blob_name = "reirin-trace-2026-11-06-120000-fixture.md";
const trace_blob_path = "/tmp/" ++ trace_blob_name;
const trace_markdown = "# Reirin Diagnostic Trace\n\nRedacted fixture trace.\n";
const trace_base64 = blk: {
    @setEvalBranchQuota(10000);
    var encoded: [std.base64.standard.Encoder.calcSize(trace_markdown.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded, trace_markdown);
    break :blk encoded;
};
const file_review_blob_prefix = "{\"lines\":[{\"op\":\"addition\",\"old_line\":null,\"new_line\":1,\"text\":\"";
const file_review_blob_suffix = "\",\"elision_count\":0}],\"additions\":1,\"deletions\":0}";
const file_review_blob_body = file_review_blob_prefix ++ "x" ** (262_145 - file_review_blob_prefix.len - file_review_blob_suffix.len) ++ file_review_blob_suffix;
const file_review_blob_chunk_bytes = 192 * 1024;

// These enums enumerate the wire contract, not the host's open-ended JSON
// payloads. Exhaustive switches and coverage tests make omissions explicit.
const BlockKind = enum {
    user,
    assistant,
    tool,
    command_output,
    diff,
    notice,
    subagent,
    turn_summary,
    checklist,
    context,
    welcome,
    question_resolution,
    code_action,
    visual,
    unknown,
};

const EventType = enum {
    block_added,
    block_updated,
    block_text_delta,
    block_removed,
    blocks_reset,
    status,
    progress,
    activity,
    children,
    background,
    crew,
    usage,
    config,
    draft,
    interaction_opened,
    interaction_resolved,
    suggestion,
    notice,
    turn_started,
    turn_finished,
    session_closed,
    visual_state_changed,
};

const InteractionKind = enum {
    permission,
    question,
    secret,
    confirm,
    form,
    choice,
    elicitation,
    visual,
};

/// Background service commands: `text` outcomes carrying their feedback notice.
const ServiceCommand = enum { review, plan, comic, update };
const service_command_first_id = 120;

const CommandKind = enum { text, snapshot, open, interaction, none };
const DaemonEventType = enum {
    session_changed,
    session_removed,
    attention,
    attention_cleared,
    remote_changed,
    profile_changed,
    auth_changed,
    update_changed,
    daemon_stopping,
};
const Category = enum { blocks, events, interactions, commands, daemon, queries, tui_commands, errors };
const CommandSnapshot = enum { usage, status, permissions_unacknowledged, permissions_acknowledged, trace, cost };
const QueryKind = enum {
    settings,
    settings_profile,
    models,
    sessions,
    tree,
    crew,
    remote,
    file_completion,
    command_completion,
    skill_completion,
    commands,
    suggestion,
    block_detail,
    attach,
    daemon_status,
    daemon_status_unavailable,
    blob_get,
    history,
    history_record,
    attach_remembered,
    attach_last,
    detach,
    detach_handoff,
    detach_pristine,
    attach_replay,
    acknowledge_full_access,
    acknowledge_full_access_failure,
    attach_acknowledged,
    child_snapshot,
    trace_blob_get,
    attach_blob,
    child_snapshot_blob,
    block_detail_blob,
    turn_cancel,
    turn_retract,
    turn_retract_empty,
    file_review,
    file_review_blob,
    file_review_blob_get_first,
    file_review_blob_get_last,
    background_snapshot,
    background_snapshot_blob,
    background_unsubscribe,
    usage_session,
    usage_hours_24,
    usage_days_7,
    usage_days_30,
    mcp_servers,
    mcp_tools,
    mcp_resources,
    mcp_prompts,
    mcp_tools_preview,
    mcp_resources_preview,
    mcp_prompts_preview,
    mcp_resources_complete,
    mcp_prompts_complete,
    mcp_action,
    mcp_action_interaction,
    mcp_confirm,
    skills,
    providers,
    provider_use,
    provider_add_rejected,
    workspace_folders,
    sessions_search,
    sessions_all,
    auth_login,
    services_run,
    mcp_action_add_env,
    auth_status,
    auth_logout,
    update_respond,
    visual_dispatch,
    visual_query,
    visual_raster,
};

const usage_json =
    \\{"input_tokens":1420,"input_exact":false,"output_tokens":318,"cache_read_tokens":1024,"reasoning_tokens":96,"context_used":2762,"context_size":200000,"cost_usd":0.00471}
;
const evidence_json =
    \\{"done":{"condition":"The Zig toolchain version can be read successfully.","proof_commands":["zig version"],"verdict":"evidenced"},"commands":[{"command":"zig version","exit":{"kind":"code","code":0},"after_last_edit":true}],"files_changed":["docs/transport.md"],"decisions":[{"kind":"reading","decision":"Keep transport and replay examples in the desktop protocol guide.","reason":"Client authors need framing and reconnect behavior in one reference."}]}
;
// A Dream report: the mermaid decision tree fence, then the outline.
const plan_report_block_json = "{\"block_id\":\"block-dream-plan\",\"kind\":\"notice\",\"turn_id\":\"" ++ turn_id ++ "\",\"created_at_ms\":1793966400000,\"level\":\"info\",\"code\":\"plan_report\",\"text\":" ++
    \\"```mermaid\nflowchart TD\n  n0[\"D1 | evidence\"]\n  n1[\"D2 | needs_user\"]\n  n0 --> n1\n```\n\nDocument reconnect replay before framing changes.\n\nDecisions (diagram ? marks provisional decisions)\nD1 [transport] evidence\n   Question: Which transport carries session events?\n   Answer: JSON-RPC 2.0 over the local socket.\n   Reason: The daemon already frames one object per line.\nD2 [replay] needs_user\n   Parent: transport\n   Question: How far back may a client replay?\n   Answer: To the last contiguous sequence number.\n   Reason: Gaps require a fresh attach."}
;
const session_json =
    \\{"session_id":"session-protocol-demo","title":"Document the desktop protocol","workspace_root":"/home/alex/projects/reirin","created_at_ms":1793966400000,"updated_at_ms":1793966405200,"running":true,"background_turns":1,"attention":1,"model":"anthropic/claude-sonnet-4-5","attached_clients":2,"history_len":2}
;
// More saved sessions for the desktop sidebar: two workspaces share the basename `docs`.
const other_sessions_json =
    \\{"session_id":"session-reconnect-replay","title":"Sketch reconnect replay","workspace_root":"/home/alex/projects/reirin","created_at_ms":1793965000000,"updated_at_ms":1793966100000,"running":false,"background_turns":0,"attention":0,"model":"anthropic/claude-sonnet-4-5","attached_clients":0,"history_len":6},
    \\{"session_id":"session-site-docs","title":"Fix the docs navigation","workspace_root":"/home/alex/sites/docs","created_at_ms":1793950000000,"updated_at_ms":1793962000000,"running":false,"background_turns":0,"attention":0,"model":"anthropic/claude-sonnet-4-5","attached_clients":0,"history_len":4},
    \\{"session_id":"session-tokenizer-wasm","title":"Port the tokenizer to wasm","workspace_root":"/home/alex/projects/tokenizer","created_at_ms":1793900000000,"updated_at_ms":1793964000000,"running":true,"background_turns":0,"attention":0,"model":"anthropic/claude-sonnet-4-5","attached_clients":1,"history_len":12},
    \\{"session_id":"session-website-quickstart","title":"Draft the client quick start","workspace_root":"/home/alex/clients/acme/docs","created_at_ms":1793700000000,"updated_at_ms":1793800000000,"running":false,"background_turns":0,"attention":0,"model":"anthropic/claude-sonnet-4-5","attached_clients":0,"history_len":3}
;
const remote_listing_json =
    \\{"signed_in":true,"remote_access":true,"access_state":"enabled","machines":[
    \\{"machine_id":"d_0000000000000002","name":"Build workstation","platform":"linux","online":true,"this_machine":false},
    \\{"machine_id":"d_0000000000000001","name":"Local laptop","platform":"macos","online":true,"this_machine":true},
    \\{"machine_id":"d_0000000000000003","name":"Test desktop","platform":"windows","online":true,"this_machine":false},
    \\{"machine_id":"d_0000000000000004","name":"Spare laptop","platform":"linux","online":false,"this_machine":false,"last_seen_ms":1793966405000}]}
;
const daemon_status_json =
    \\{"version":"0.0.1","pid":4217,"started_at_ms":1793966300000,"connections":2,"sessions_open":3,"turns_running":1,"interactions_pending":1,"remote":{"online":true,"controllers":1,"connections":1},"autostart":true,"update":{"current_version":"4f2ac9137e80","available_version":"0123456789ab","state":"available"}}
;
const daemon_status_unavailable_json =
    \\{"version":"0.0.1","pid":4217,"started_at_ms":1793966300000,"connections":1,"sessions_open":1,"turns_running":0,"interactions_pending":0,"remote":{"online":false,"controllers":0,"connections":0,"unavailable":"durable_path_unsafe"},"autostart":false,"autostart_unavailable":"durable_path_unsafe","update":{"current_version":"4f2ac9137e80","state":"idle"}}
;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    inline for (comptime [_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        const directory = comptime if (locale == .en) fixture_directory else fixture_directory ++ "/" ++ @tagName(locale);
        try cwd.createDirPath(init.io, directory);
        inline for (comptime std.meta.tags(Category)) |category| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try writeCategory(allocator, &out.writer, category, locale);
            try cwd.writeFile(init.io, .{
                .sub_path = directory ++ "/" ++ @tagName(category) ++ ".jsonl",
                .data = out.written(),
            });
        }
    }
}

fn writeCategory(allocator: Allocator, writer: *std.Io.Writer, category: Category, locale: i18n.Locale) !void {
    switch (category) {
        .blocks => inline for (comptime std.meta.tags(BlockKind), 1..) |kind, seq| {
            const fields_json = comptime "{\"block\":" ++ blockJson(kind) ++ "}";
            try sessionEvent(allocator, writer, seq, "block_added", fields_json, locale);
        },
        .events => inline for (comptime std.meta.tags(EventType), 1..) |event_type, seq| {
            if (event_type == .crew or event_type == .interaction_opened) {
                var arena_state: std.heap.ArenaAllocator = .init(allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var params = try jsonValue(arena, .{ .session_id = session_id, .seq = seq, .type = @tagName(event_type) });
                if (event_type == .crew) {
                    try params.object.put(arena, "crew", try crewValue(arena));
                } else {
                    try params.object.put(arena, "interaction", try interactionValue(arena, .permission));
                }
                try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = params }, locale);
            } else {
                try sessionEvent(allocator, writer, seq, @tagName(event_type), comptime eventFields(event_type), locale);
            }
        },
        .interactions => {
            var arena_state: std.heap.ArenaAllocator = .init(allocator);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            var app: std.ArrayList(std.json.Value) = .empty;
            var seq: usize = 0;
            inline for (comptime std.meta.tags(InteractionKind)) |kind| {
                const interaction = try interactionValue(a, kind);
                if (interaction.object.contains("purpose")) {
                    try app.append(a, interaction);
                } else {
                    seq += 1;
                    try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = .{ .session_id = session_id, .seq = seq, .type = "interaction_opened", .interaction = interaction } }, locale);
                }
            }
            try app.append(a, try appExample(a, "mcp_trust", localized.text(.app_auth, "mcp_trust_title"), .choice, .{
                .prompt = localized.format(.app_auth, "project_mcp_broker_prompt", &.{.{ .string = "docs" }}),
                .options = .{
                    .{ .id = "approve", .label = localized.text(.app_auth, "mcp_approve") },
                    .{ .id = "approve_all", .label = localized.text(.app_auth, "mcp_approve_all") },
                    .{ .id = "reject", .label = localized.text(.app_auth, "mcp_reject") },
                },
                .multi = false,
                .project_mcp_server = "docs",
            }));
            try app.append(a, try appExample(a, "restore_confirm", localized.text(.app_commands, "host_restore_title"), .confirm, .{
                .prompt = localized.text(.app_commands, "host_restore_prompt"),
                .confirm_label = localized.text(.app_commands, "host_restore_label"),
                .typed_confirmation = "RESTORE",
                .danger = true,
            }));
            try app.append(a, try appExample(a, "mcp_confirm", localized.text(.app_auth, "mcp_server_title"), .confirm, .{
                .prompt = localized.text(.app_auth, "mcp_server_title"),
                .detail = "docs",
                .confirm_label = localized.text(.app_auth, "mcp_confirm"),
                .danger = true,
                .menu = true,
            }));
            try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .method = "_reirin/interaction/changed", .params = .{ .session_id = session_id, .interactions = app.items } }, locale);
        },
        .commands => {
            inline for (comptime std.meta.tags(CommandKind), 100..) |kind, id| {
                const line: []const u8 = switch (kind) {
                    .text => "/version",
                    .snapshot => "/workspace list",
                    .open => "/model",
                    .interaction => "/login",
                    .none => "/quit",
                };
                try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = id, .method = "_reirin/command/execute", .params = .{ .session_id = session_id, .line = line } }, locale);
                var arena_state: std.heap.ArenaAllocator = .init(allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                const result = try commandResult(arena, locale, kind);
                try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = id, .result = result }, locale);
            }
            inline for (comptime std.meta.tags(CommandSnapshot), 105..) |snapshot, id| {
                var arena_state: std.heap.ArenaAllocator = .init(allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                const line: []const u8 = switch (snapshot) {
                    .usage => "/usage",
                    .cost => "/cost",
                    .status => "/status",
                    .permissions_unacknowledged, .permissions_acknowledged => "/permissions",
                    .trace => "/trace",
                };
                try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = id, .method = "_reirin/command/execute", .params = .{ .session_id = session_id, .line = line } }, locale);
                const result = if (snapshot == .permissions_unacknowledged or snapshot == .permissions_acknowledged)
                    try permissionsValue(arena, locale, snapshot == .permissions_acknowledged)
                else if (snapshot == .trace)
                    try traceValue(arena)
                else
                    try commandSnapshot(arena, locale, snapshot);
                try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = id, .result = result }, locale);
            }
            inline for (comptime std.meta.tags(ServiceCommand), service_command_first_id..) |command, id| {
                var arena_state: std.heap.ArenaAllocator = .init(allocator);
                defer arena_state.deinit();
                try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = id, .method = "_reirin/command/execute", .params = .{ .session_id = session_id, .line = comptime serviceCommandLine(command) } }, locale);
                try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = id, .result = try serviceCommandValue(arena_state.allocator(), command) }, locale);
            }
        },
        .tui_commands => {
            inline for (.{ "/usage", "/cost" }, 110..) |line, id| {
                var arena_state: std.heap.ArenaAllocator = .init(allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = id, .method = "_reirin/command/execute", .params = .{ .session_id = session_id, .line = line } }, locale);
                const result = try std.json.parseFromSliceLeaky(std.json.Value, arena, try commands_mod.encode(arena, .{ .open = .{ .surface = .usage } }), .{});
                try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = id, .result = result }, locale);
            }
        },
        .daemon => {
            try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = @as(u64, 1), .method = "initialize", .params = .{
                .protocolVersion = @as(u32, 1),
                .clientInfo = .{ .name = "reirin-desktop", .version = "0.0.1" },
                ._meta = .{ .reirin = .{ .reirin_protocol = @as(u32, 1), .client_kind = "desktop", .locale = @tagName(locale), .window_label = "main", .capabilities = .{ "interactions", "drafts", "blobs", "remote", "visuals" } } },
            } }, locale);
            try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = @as(u64, 1), .result = .{
                .protocolVersion = @as(u32, 1),
                .agentCapabilities = .{ .loadSession = true, .promptCapabilities = .{ .image = true }, .sessionCapabilities = .{ .list = .{}, .@"resume" = .{} } },
                .agentInfo = .{ .name = "reirin", .version = "0.0.1" },
                ._meta = .{ .reirin = .{ .reirin_protocol = @as(u32, 1), .daemon_version = "0.0.1", .daemon_pid = @as(u32, 4217), .connection_id = @as(u32, 7), .machine = .{ .id = "local", .name = "alex-workstation" }, .locale = @tagName(locale), .profile = .{ .language = "auto", .animations = "full" } } },
            } }, locale);
            const status = try std.json.parseFromSlice(std.json.Value, allocator, daemon_status_json, .{});
            defer status.deinit();
            try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = @as(u64, 2), .result = status.value }, locale);
            inline for (comptime std.meta.tags(DaemonEventType), 1..) |event_type, seq| {
                var fields = try std.json.parseFromSlice(std.json.Value, allocator, comptime daemonEventFields(event_type), .{});
                defer fields.deinit();
                const arena = fields.arena.allocator();
                try fields.value.object.put(arena, "seq", .{ .integer = seq });
                try fields.value.object.put(arena, "type", .{ .string = @tagName(event_type) });
                if (event_type == .attention) try fields.value.object.put(arena, "title", try localized.semanticValue(arena, localized.text(.ui_approval, "question_write_file")));
                if (event_type == .profile_changed) try fields.value.object.put(arena, "locale", .{ .string = @tagName(locale) });
                try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .method = "_reirin/daemon/event", .params = fields.value }, locale);
            }
        },
        .queries => inline for (comptime std.meta.tags(QueryKind), 200..) |kind, id| {
            var arena_state: std.heap.ArenaAllocator = .init(allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const spec = comptime querySpec(kind);
            const params = try std.json.parseFromSliceLeaky(std.json.Value, arena, spec.params, .{});
            const result = switch (kind) {
                .attach, .attach_remembered, .attach_last => try snapshotValue(arena),
                .attach_acknowledged => try acknowledgedSnapshotValue(arena),
                .child_snapshot => try childSnapshotValue(arena),
                .attach_blob => try blobSnapshotValue(arena, false),
                .child_snapshot_blob => try blobSnapshotValue(arena, true),
                .background_snapshot => try backgroundSnapshotValue(arena, false),
                .background_snapshot_blob => try backgroundSnapshotValue(arena, true),
                .block_detail_blob => try jsonValue(arena, block_detail.Detail{
                    .output_blob = .{ .blob_id = "blob-detail-output", .mime_type = "text/plain", .size = block_detail.max_inline_detail_bytes + 1 },
                    .raw_input_blob = .{ .blob_id = "blob-detail-raw-input", .mime_type = "application/json", .size = block_detail.max_inline_detail_bytes + 1 },
                    .raw_result_blob = .{ .blob_id = "blob-detail-raw-result", .mime_type = "text/plain", .size = block_detail.max_inline_detail_bytes + 1 },
                }),
                .attach_replay => try replayValue(arena),
                .crew => try crewValue(arena),
                .settings => try settingsValue(arena, locale, .project),
                .settings_profile => try settingsValue(arena, locale, .profile),
                .provider_add_rejected => try providerAddRejectedValue(arena, locale, params),
                .provider_use => try std.json.parseFromSliceLeaky(std.json.Value, arena, try commands_mod.encode(arena, .{ .text = try localized_text.format(.app_auth, "switched", &.{ .{ .string = "anthropic-work" }, .{ .string = "claude-sonnet-4-5" } }).render(arena, locale) }), .{}),
                .services_run => try std.json.parseFromSliceLeaky(std.json.Value, arena, try commands_mod.encode(arena, .{ .text = try localized_text.text(.app_commands, "review_gateway_required").render(arena, locale) }), .{}),
                .usage_session, .usage_hours_24, .usage_days_7, .usage_days_30 => try usageValue(arena, locale, comptime std.meta.stringToEnum(@import("../session/usage_report.zig").Scope, @tagName(kind)["usage_".len..]).?),
                .commands => try std.json.parseFromSliceLeaky(std.json.Value, arena, try commands_mod.list(arena, locale, builtin_commands.slash_registry), .{}),
                .command_completion => try std.json.parseFromSliceLeaky(std.json.Value, arena, try queries.complete(arena, .{ .commands = builtin_commands.slash_registry, .locale = locale }, .command, "/sta", 10), .{}),
                .acknowledge_full_access => try jsonValue(arena, .{ .acknowledged = true }),
                .acknowledge_full_access_failure => try jsonValue(arena, .{ .acknowledged = false, .message = localized.format(.app_commands, "settings_not_saved", &.{ .{ .text = localized.text(.app_commands, "process_only") }, .{ .string = "AccessDenied" } }) }),
                .file_review_blob_get_first, .file_review_blob_get_last => chunk: {
                    const offset: usize = if (kind == .file_review_blob_get_first) 0 else file_review_blob_chunk_bytes;
                    const end = @min(offset + file_review_blob_chunk_bytes, file_review_blob_body.len);
                    const encoded = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(end - offset));
                    _ = std.base64.standard.Encoder.encode(encoded, file_review_blob_body[offset..end]);
                    break :chunk try jsonValue(arena, .{ .data_b64 = encoded, .eof = end == file_review_blob_body.len });
                },
                .workspace_folders => try std.json.parseFromSliceLeaky(std.json.Value, arena, try (output_contracts.WorkspaceSnapshot{
                    .locale = locale,
                    .primary_directory = "/home/alex/projects/reirin",
                    .saved_suppressed = false,
                    .additional_directories = &.{.{ .path = @constCast("/home/alex/projects/reirin-docs"), .saved = true, .command_line = false, .available = true, .active = true }},
                }).renderJson(arena), .{}),
                else => try std.json.parseFromSliceLeaky(std.json.Value, arena, spec.result.?, .{}),
            };
            try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = id, .method = spec.method, .params = params }, locale);
            try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = id, .result = result }, locale);
        },
        .errors => {
            const message = @import("../i18n/messages/daemon.zig").text(locale, .auth_invalid_credentials);
            try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = 800, .method = "_reirin/auth/login", .params = .{ .account = "demo", .password = "fixture-only" } }, locale);
            try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .id = 800, .@"error" = .{ .code = -32000, .message = message, .data = .{ .code = "auth_invalid_credentials" } } }, locale);
        },
    }
}

fn sessionEvent(allocator: Allocator, writer: *std.Io.Writer, seq: u64, event_type: []const u8, fields_json: []const u8, locale: i18n.Locale) !void {
    var fields = try std.json.parseFromSlice(std.json.Value, allocator, fields_json, .{});
    defer fields.deinit();
    const arena = fields.arena.allocator();
    try fields.value.object.put(arena, "session_id", .{ .string = session_id });
    try fields.value.object.put(arena, "seq", .{ .integer = @intCast(seq) });
    try fields.value.object.put(arena, "type", .{ .string = event_type });
    if (std.mem.eql(u8, event_type, "activity")) try localizeActivity(arena, fields.value.object.get("activity").?);
    try writeLine(allocator, writer, .{ .jsonrpc = "2.0", .method = "_reirin/session/event", .params = fields.value }, locale);
}

fn localizeActivity(arena: Allocator, activity: std.json.Value) !void {
    for (activity.array.items) |*item| {
        if (std.mem.eql(u8, item.object.get("kind").?.string, "child_wait")) {
            try item.object.put(arena, "title", try localized.semanticValue(arena, localized.text(.output, "activity_waiting_agents")));
        }
    }
}

fn writeLine(allocator: Allocator, writer: *std.Io.Writer, value: anytype, locale: i18n.Locale) !void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const encoded = try encode.snapshot(arena, try jsonValue(arena, value), locale);
    try writer.writeAll(encoded);
    try writer.writeByte('\n');
}

fn jsonValue(arena: Allocator, value: anytype) !std.json.Value {
    if (@TypeOf(value) == std.json.Value) return value;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, try std.json.Stringify.valueAlloc(arena, value, .{ .emit_null_optional_fields = false }), .{});
}

fn blockJson(comptime kind: BlockKind) []const u8 {
    return comptime "{\"block_id\":\"block-" ++ @tagName(kind) ++ "\",\"kind\":\"" ++ @tagName(kind) ++ "\",\"turn_id\":\"" ++ turn_id ++ "\",\"created_at_ms\":1793966400000," ++ switch (kind) {
        .user => "\"text\":\"Review the protocol and explain the transport diagram.\",\"images\":[" ++ diagram_user_image_json ++ "],\"skills\":[\"protocol-review\"],\"steering\":false,\"queued\":null,\"correction\":{\"original\":\"Review teh protocol and explain the transport diagram.\",\"edits\":[{\"from\":\"teh\",\"to\":\"the\"}]}",
        .assistant =>
        \\"text":"## Protocol review\n\nThe desktop uses **JSON-RPC 2.0** over a local socket.\n\n连接已建立。\n\n### Typed version check\n\n```zig\nconst protocol_version: u32 = 1;\n\npub fn supports_replay(version: u32) bool {\n    return version == protocol_version;\n}\n```\n\n### Replay contract\n\n| Message | Role | Replay |\n| --- | --- | --- |\n| User prompt | Input | Preserved |\n| Tool result | Evidence | Preserved |\n| Assistant reply | Output | Preserved |\n\n### Transport path\n\n```mermaid\nflowchart LR\n    Client[Desktop client] -->|JSON-RPC| Daemon[Local daemon]\n    Daemon --> Session[Session state]\n```","thinking":"Check framing, replay ordering, and interaction ownership.","streaming":false,"model":"anthropic/claude-sonnet-4-5"
        ,
        .tool =>
        \\"tool_call_id":"call-read-protocol","name":"read","title":"Read","tool_kind":"read","status":"completed","args_summary":"docs/desktop/protocol.md:1-45","presentation":{"title":"Read","summary":"docs/desktop/protocol.md:1-45","activity_kind":"read"},"presentation_group_id":{"turn_id":1,"anchor_step_id":3},"output":"# Reirin daemon protocol\n\nJSON-RPC 2.0, one UTF-8 JSON object per line.","output_truncated":false,"duration_ms":12
        ,
        .command_output =>
        \\"tool_call_id":"call-check-protocol","command":"zig version","cwd":"/home/alex/projects/reirin","output":"0.16.0\n","streaming":false,"exit_code":0
        ,
        .diff =>
        \\"path":"docs/transport.md","status":"modified","patch":"--- a/docs/transport.md\n+++ b/docs/transport.md\n@@ -1 +1 @@\n-Transport: ACP\n+Transport: JSON-RPC 2.0\n","additions":1,"deletions":1
        ,
        .notice =>
        \\"level":"info","text":"The desktop client attached to this session.","code":"client_attached"
        ,
        .subagent =>
        \\"child_id":"child-schema-review","name":"Schema review","session_id":"session-schema-review","title":"Review protocol field requirements","state":"completed","outcome":"All required fields are documented."
        ,
        .turn_summary => "\"elapsed_ms\":5200,\"usage\":" ++ usage_json ++ ",\"evidence\":" ++ evidence_json,
        .checklist =>
        \\"items":[{"text":"Check JSON-RPC framing","state":"done"},{"text":"Review reconnect replay","state":"active"},{"text":"Document interaction routing","state":"pending"}]
        ,
        .context =>
        \\"text":"Earlier review established that the daemon owns session state and clients reconnect using the last contiguous sequence number.","compacted":true
        ,
        .welcome =>
        \\"version":"0.0.1","workspace_root":"/home/alex/projects/reirin","tips":["Attach to an existing session to continue work.","Use /help to browse commands."]
        ,
        .question_resolution =>
        \\"questions":[{"prompt":"Which runner?","answers":["Bun"]},{"prompt":"Review scope?","other_text":"Focused checks"},{"prompt":"Password","other_text":{"_reirin_localized":{"catalog":"ui_transcript","id":"question_provided","args":[]}}}],"cancelled":false
        ,
        .code_action =>
        \\"tool_call_id":"code_action_7467637379440409235","name":"code_action","title":"javascript  1.2s","status":"completed","outcome":"completed","presentation_group_id":{"turn_id":1,"anchor_step_id":4},"source":"Checking the protocol notes.\n<reirin_code>\nconst notes = await tools.call('read_file', {path:'docs/desktop/protocol.md'});\nreturn notes.ok;\n</reirin_code>"
        ,
        .visual =>
        \\"visual_id":"visual-protocol-demo","title":"Transport architecture","summary":"3 nodes, 2 links: Client -> Daemon -> Session","placement":"inline","mode":"interactive","state_rev":1,"has_script":false,"closed":false,"scene":{"type":"stack","id":"root","direction":"vertical","children":[{"type":"metric_row","id":"metrics","items":[{"label":"Nodes","value":"3","tone":"accent"},{"label":"Protocol","value":"v1","tone":"good"}]},{"type":"graph","id":"arch","title":"Transport","layout":"layered","nodes":[{"id":"client","label":"Client","tone":"accent"},{"id":"daemon","label":"Daemon","tone":"primary"},{"id":"session","label":"Session","tone":"good"}],"edges":[{"from":"client","to":"daemon","label":"JSON-RPC"},{"from":"daemon","to":"session","label":"Events"}]}]}
        ,
        .unknown =>
        \\"raw":{"kind":"workspace_audit","path":"docs/desktop/protocol.md","message":"Future block preserved for older clients."}
        ,
    } ++ "}";
}

fn fixtureProviderPresentation(arena: Allocator, comptime confirm: bool) !provider_wizard.StepPresentation {
    var draft = provider_addition.Draft.initial(.name);
    defer draft.close();
    if (confirm) {
        try draft.accept("documentation", .{});
        try draft.accept("anthropic-messages", .{});
        try draft.accept("https://api.anthropic.com", .{});
        try draft.accept("x-api-key", .{});
        try draft.accept("documentation-key-1234", .{});
    }
    return provider_wizard.stepPresentation(arena, &draft);
}

// Mirror the host permission and provider wizard catalog semantics.
// User, model, provider, and technical identity fields remain literal.
fn interactionValue(arena: Allocator, comptime kind: InteractionKind) !std.json.Value {
    const Option = struct { id: []const u8, label: localized.LocalizedText, description: ?localized.LocalizedText = null };
    const permission_title = localized.text(.ui_approval, "question_write_file");
    const presentation: ?provider_wizard.StepPresentation = if (kind == .form)
        try fixtureProviderPresentation(arena, false)
    else if (kind == .choice)
        try fixtureProviderPresentation(arena, true)
    else
        null;
    const title: localized.LocalizedText = switch (kind) {
        .permission => permission_title,
        .question, .secret => localized.text(.gateway_login, "login_title"),
        .confirm => localized.text(.app_commands, "permission_revoke"),
        .form, .choice => presentation.?.title,
        .elicitation => .{ .literal = "Select the documentation destination" },
        .visual => .{ .literal = "Review transport configuration" },
    };
    var value = switch (kind) {
        .permission => try jsonValue(arena, .{
            .action = .{ .tool = "edit", .summary = "edit_file docs/transport.md", .detail = "edit_file docs/transport.md", .targets = .{"/home/alex/projects/reirin/docs/transport.md"} },
            .presentation = .{
                .version = @as(u8, 1),
                .request_id = @as(u64, 1),
                .label = "edit_file docs/transport.md",
                .root_request = "Update the transport guide to describe JSON-RPC 2.0",
                .explanation = @as(?[]const u8, null),
                .tool_arguments_preview = @as(?[]const u8, null),
                .command = @as(?[]const u8, null),
                .child_work = @as(?[]const u8, null),
                .desktop = @as(?[]const u8, null),
                .file = .{
                    .kind = "edit",
                    .intent = "mutation",
                    .row_count = @as(usize, 2),
                    .preview = .{
                        .path = "/home/alex/projects/reirin/docs/transport.md",
                        .path_basename_start = "/home/alex/projects/reirin/docs/".len,
                        .path_source_truncated = false,
                        .lines = [_]@import("../output/diff.zig").PreviewLine{
                            .{ .op = .deletion, .old_line = 1, .text = "Transport: ACP" },
                            .{ .op = .addition, .new_line = 1, .text = "Transport: JSON-RPC 2.0" },
                        },
                        .additions = @as(usize, 1),
                        .deletions = @as(usize, 1),
                        .truncated = false,
                    },
                    .scope = .{ .kind = "workspace_files", .tail = @as(?[]const u8, null) },
                },
                .amendment_allowed = true,
                .confirmation_only = false,
            },
            .risk_markers = .{"workspace_write"},
            .choices = .{
                .{ .id = "allow-once", .label = localized.text(.acp, "allow_once"), .scope = "once" },
                .{ .id = "allow-session", .label = localized.text(.acp, "allow_session"), .scope = "always" },
                .{ .id = "deny-once", .label = localized.text(.acp, "reject"), .scope = "deny" },
            },
        }),
        .question => try jsonValue(arena, .{ .questions = .{.{
            .id = "account-action",
            .prompt = localized.text(.gateway_login, "choose_prompt"),
            .options = [_]Option{
                .{ .id = "log-in", .label = localized.text(.gateway_login, "log_in"), .description = localized.text(.gateway_login, "log_in_description") },
                .{ .id = "register", .label = localized.text(.gateway_login, "register"), .description = localized.text(.gateway_login, "register_description") },
            },
            .multi = false,
            .allow_other = false,
        }} }),
        .secret => try jsonValue(arena, .{ .prompt = localized.text(.gateway_login, "password_question"), .field_label = localized.text(.gateway_login, "password_label") }),
        .confirm => try jsonValue(arena, .{
            .prompt = localized.text(.app_commands, "permission_confirm_revoke"),
            .detail = "rule-7: edit docs/transport.md",
            .confirm_label = title,
            .danger = true,
        }),
        .form => blk: {
            const Field = struct { id: []const u8, label: localized.LocalizedText, type: []const u8, required: bool, default: ?[]const u8 = null, options: ?[]const Option = null };
            const submit = localized.text(.mcp, "submit");
            const actions = [_]Option{ .{ .id = "next", .label = submit }, .{ .id = "back", .label = localized.text(.app_settings, "back") } };
            break :blk try jsonValue(arena, .{
                .fields = [_]Field{
                    .{ .id = "value", .label = presentation.?.label, .type = "text", .required = false, .default = "Documentation" },
                    .{ .id = "action", .label = submit, .type = "select", .required = true, .default = "next", .options = &actions },
                },
                .submit_label = submit,
            });
        },
        .choice => try jsonValue(arena, .{
            .prompt = presentation.?.label,
            .options = [_]Option{
                .{ .id = "save", .label = localized.text(.app_settings, "save_provider"), .description = localized.text(.app_settings, "save_provider_description") },
                .{ .id = "back", .label = localized.text(.app_settings, "back"), .description = localized.text(.app_settings, "review_fields") },
                .{ .id = "cancel", .label = localized.text(.app_settings, "cancel"), .description = localized.text(.app_settings, "discard_draft") },
            },
            .multi = false,
        }),
        .elicitation => try jsonValue(arena, .{
            .message = "Choose the repository where the transport guide will be published.",
            .requestedSchema = .{
                .type = "object",
                .properties = .{ .repository = .{ .type = "string", .title = "Repository", .@"enum" = .{ "reirin/docs", "reirin/desktop" } }, .include_examples = .{ .type = "boolean", .title = "Include examples", .default = true } },
                .required = .{"repository"},
            },
        }),
        .visual => try jsonValue(arena, .{
            .visual_id = "visual-protocol-demo",
            .state_rev = @as(u64, 1),
            .block_id = "block-visual",
        }),
    };
    try value.object.put(arena, "interaction_id", .{ .string = "interaction-" ++ @tagName(kind) });
    try value.object.put(arena, "kind", .{ .string = @tagName(kind) });
    const purpose: ?[]const u8 = switch (kind) {
        .secret => "sign_in",
        .confirm => "permission_rule",
        .form, .choice => "provider_addition",
        else => null,
    };
    try value.object.put(arena, "scope", .{ .string = if (purpose == null) "turn" else "app" });
    if (purpose) |name| {
        try value.object.put(arena, "purpose", .{ .string = name });
    } else try value.object.put(arena, "turn_id", .{ .string = turn_id });
    try value.object.put(arena, "origin", try jsonValue(arena, .{ .kind = "root", .label = "Protocol review" }));
    try value.object.put(arena, "created_at_ms", .{ .integer = created_at_ms + 1000 });
    try value.object.put(arena, "title", try localized.semanticValue(arena, title));
    if (presentation) |step| {
        if (step.description) |description| try value.object.put(arena, "description", try localized.semanticValue(arena, description));
        // Mirrors Broker.open: the confirm step summarizes the draft as review rows.
        if (step.review_rows) |rows| {
            var values = std.json.Array.init(arena);
            for (rows) |row| {
                var fields: std.json.ObjectMap = .empty;
                try fields.put(arena, "label", try localized.semanticValue(arena, row.label));
                try fields.put(arena, "value", try localized.semanticValue(arena, row.value));
                try values.append(.{ .object = fields });
            }
            try value.object.put(arena, "review_rows", .{ .array = values });
        }
    }
    if (kind == .question or kind == .secret) try value.object.put(arena, "description", try localized.semanticValue(arena, localized.format(.gateway_login, "gateway_description", &.{.{ .string = "https://gateway.example.com" }})));
    return value;
}

fn appExample(arena: Allocator, purpose: []const u8, title: localized.LocalizedText, kind: InteractionKind, fields: anytype) !std.json.Value {
    var value = try jsonValue(arena, fields);
    try value.object.put(arena, "interaction_id", .{ .string = try std.fmt.allocPrint(arena, "interaction-{s}", .{purpose}) });
    try value.object.put(arena, "kind", .{ .string = @tagName(kind) });
    try value.object.put(arena, "scope", .{ .string = "app" });
    try value.object.put(arena, "purpose", .{ .string = purpose });
    try value.object.put(arena, "origin", try jsonValue(arena, .{ .kind = "root" }));
    try value.object.put(arena, "created_at_ms", .{ .integer = created_at_ms + 2000 });
    try value.object.put(arena, "title", try localized.semanticValue(arena, title));
    return value;
}

fn serviceCommandLine(comptime command: ServiceCommand) []const u8 {
    return switch (command) {
        .review => "/review",
        .plan => "/plan Document reconnect replay",
        .comic => "/comic",
        .update => "/update",
    };
}

/// Review queues a request; the other commands return localized feedback.
fn serviceCommandValue(arena: Allocator, comptime command: ServiceCommand) !std.json.Value {
    const text: localized.LocalizedText = switch (command) {
        .review => return jsonValue(arena, .{ .kind = "none" }),
        .plan => localized.text(.app_commands, "plan_started"),
        .comic => localized.text(.app_commands, "comic_started"),
        .update => localized.text(.app_commands, "update_checking"),
    };
    return jsonValue(arena, .{ .kind = "text", .text = text });
}

fn eventFields(comptime event_type: EventType) []const u8 {
    return comptime switch (event_type) {
        .block_added => "{\"block\":" ++ blockJson(.assistant) ++ ",\"after\":\"block-user\"}",
        .block_updated => "{\"block\":" ++ blockJson(.tool) ++ "}",
        .block_text_delta =>
        \\{"block_id":"block-assistant","field":"text","delta":"\n\nReplay uses contiguous session sequence numbers."}
        ,
        .block_removed =>
        \\{"block_id":"block-notice"}
        ,
        .blocks_reset => "{\"blocks\":[" ++ blockJson(.context) ++ "," ++ blockJson(.assistant) ++ "," ++ historical_question_json ++ "," ++ plan_report_block_json ++ "]}",
        .status =>
        \\{"status":{"phase":"running_tool","label":"Reading desktop protocol","target":"docs/desktop/protocol.md","step":2,"elapsed_ms":1200,"elapsed_running":true,"provider":"anthropic","api_status":"API access denied","route_recovery":{"kind":"auto_retry","failed_attempt":2,"succeeded_attempt":0,"attempt_limit":10,"cause":"response_interrupted","action":"retrying_request","required_action":"none","delay_seconds":2,"diagnostic":"StreamInterrupted","retry_after_ms":1200,"published_at_ms":1793966401200},"segments":{"context_used":2762,"context_size":200000,"workspace":"/home/alex/projects/reirin (main)"},"services":[{"kind":"review","elapsed_ms":4000,"stage":"retrieving","scanned_files":120},{"kind":"plan","elapsed_ms":2000},{"kind":"comic","elapsed_ms":900,"page":1,"total_pages":3},{"kind":"retro","elapsed_ms":300,"stage":"analyzing"}]}}
        ,
        .progress => "{\"progress\":{\"nodes\":[{\"id\":\"protocol-review\",\"title\":\"Review desktop protocol\",\"state\":\"active\",\"kind\":\"turn\",\"started_ms\":1793966400000,\"deps\":[],\"layer\":0},{\"id\":\"framing\",\"parent\":\"protocol-review\",\"title\":\"Check message framing\",\"state\":\"done\",\"detail\":\"One JSON-RPC object per line.\",\"kind\":\"intent\",\"started_ms\":1793966400100,\"ended_ms\":1793966400400,\"deps\":[],\"layer\":0,\"readiness\":\"done\",\"points\":3},{\"id\":\"replay\",\"parent\":\"protocol-review\",\"title\":\"Check replay ordering\",\"state\":\"active\",\"kind\":\"intent\",\"started_ms\":1793966400400,\"deps\":[\"framing\"],\"layer\":1,\"readiness\":\"active\",\"points\":5}],\"plan_status\":\"ready\"}}",
        .activity =>
        \\{"activity":[{"id":"activity-read-protocol","kind":"tool","title":"Reading desktop protocol","target":"docs/desktop/protocol.md","elapsed_ms":12},{"id":"turn-protocol-demo-tool-call-wait-children","kind":"child_wait","title":"Wait for agents","target":"Schema review","elapsed_ms":640},{"id":"child-schema-review","kind":"subagent","title":"Schema review","target":"Reviewing field requirements","phase":"running","elapsed_ms":840,"tokens":620,"cost":0.0018,"steps":3,"failed_steps":1,"last_sentence":"Checking interaction response fields."}]}
        ,
        .children =>
        \\{"children":[{"child_id":"child-schema-review","name":"Schema review","session_id":"session-schema-review","state":"running","title":"Review protocol field requirements"}]}
        ,
        .background =>
        \\{"background":[{"turn_id":"turn-background-review","title":"Review transport examples","state":"running","started_at_ms":1793966400200}]}
        ,
        .crew => @compileError("crew fixtures use the shared CrewSnapshot serializer"),
        .usage => "{\"usage\":" ++ usage_json ++ "}",
        .config =>
        \\{"config":{"model":"anthropic/claude-sonnet-4-5","provider":"anthropic","effort":"high","fast_mode":false,"permission_mode":"full-access","full_access_acknowledged":false,"credential_ready":true,"notifications":{"turn_end":false,"attention_required":false,"max":false},"workspaces":["/home/alex/projects/reirin"]}}
        ,
        .draft => "{\"draft\":{\"revision\":4,\"text\":\"" ++ draft_text ++ "\",\"attachments\":[" ++ draft_attachment_json ++ "],\"skills\":[\"protocol-review\"],\"skill_paths\":[{\"name\":\"protocol-review\",\"path\":\"/home/alex/projects/reirin/.reirin/skills/protocol-review/SKILL.md\"}],\"skill_tokens\":[{\"start\":8,\"end\":24,\"name\":\"protocol-review\",\"path\":\"/home/alex/projects/reirin/.reirin/skills/protocol-review/SKILL.md\",\"display_source\":\"workspace_reirin\",\"owns_trailing_separator\":true}]},\"origin_connection_id\":7}",
        .interaction_opened => @compileError("interaction fixtures use semantic host catalog values"),
        .interaction_resolved =>
        \\{"interaction_id":"interaction-permission","resolution":"answered","by_connection_id":7}
        ,
        .suggestion =>
        \\{"text":"Add a reconnect example to the transport guide."}
        ,
        .notice =>
        \\{"level":"warning","text":"The remote build workstation disconnected; local review can continue.","code":"remote_offline"}
        ,
        .turn_started =>
        \\{"turn_id":"turn-protocol-demo","root":"foreground"}
        ,
        .turn_finished => "{\"turn_id\":\"" ++ turn_id ++ "\",\"outcome\":\"completed\",\"usage\":" ++ usage_json ++ "}",
        .session_closed =>
        \\{"reason":"The last attached client closed the session."}
        ,
        .visual_state_changed =>
        \\{"visual_id":"visual-protocol-demo","state_rev":2,"state":{"selected":"daemon"},"closed":false}
        ,
    };
}

fn commandResult(arena: Allocator, locale: i18n.Locale, comptime kind: CommandKind) !std.json.Value {
    return switch (kind) {
        .text => jsonValue(arena, .{ .kind = "text", .text = "0.0.1" }),
        .snapshot => snapshotResult(arena, "workspace", output_contracts.WorkspaceSnapshot{
            .locale = locale,
            .primary_directory = "/home/alex/projects/reirin",
            .saved_suppressed = false,
            .additional_directories = &.{.{ .path = @constCast("/home/alex/projects/reirin-docs"), .saved = true, .command_line = false, .available = true, .active = true }},
        }),
        .open => jsonValue(arena, .{ .kind = "open", .open = "model_picker" }),
        .interaction => jsonValue(arena, .{ .kind = "interaction", .interaction_id = "interaction-confirm" }),
        .none => jsonValue(arena, .{ .kind = "none" }),
    };
}

fn daemonEventFields(comptime event_type: DaemonEventType) []const u8 {
    return comptime switch (event_type) {
        .session_changed => "{\"session\":" ++ session_json ++ "}",
        .session_removed =>
        \\{"session_id":"session-protocol-archive"}
        ,
        .attention =>
        \\{"session_id":"session-protocol-demo","interaction_id":"interaction-permission","kind":"permission","title":"Allow updating transport documentation?"}
        ,
        .attention_cleared =>
        \\{"session_id":"session-protocol-demo","interaction_id":"interaction-permission"}
        ,
        .remote_changed => remote_listing_json,
        .profile_changed =>
        \\{"language":"zh","animations":"full","theme_hint":"dark"}
        ,
        .auth_changed => "{\"signed_in\":true,\"account\":\"demo\"}",
        .update_changed => "{\"update\":{\"current_version\":\"4f2ac9137e80\",\"available_version\":\"0123456789ab\",\"state\":\"available\"}}",
        .daemon_stopping => "{\"reason\":\"stop\"}",
    };
}

fn traceValue(arena: Allocator) !std.json.Value {
    const ref: drafts.BlobRef = .{
        .blob_id = trace_blob_id,
        .mime_type = "text/markdown",
        .size = trace_markdown.len,
        .name = trace_blob_name,
    };
    return jsonValue(arena, .{
        .kind = "snapshot",
        .snapshot_type = "trace",
        .snapshot = ref,
        .text = try localized.formatTuple(arena, .app_commands, "trace_saved", .{trace_blob_path}),
    });
}

fn snapshotResult(arena: Allocator, kind: []const u8, snapshot: anytype) !std.json.Value {
    const outcome = try commands_mod.snapshotOutcome(arena, kind, snapshot);
    return std.json.parseFromSliceLeaky(std.json.Value, arena, try commands_mod.encode(arena, outcome), .{});
}

fn commandSnapshot(arena: Allocator, locale: i18n.Locale, comptime snapshot: CommandSnapshot) !std.json.Value {
    const provider = @import("../config/model_provider.zig").ProviderId.named("anthropic");
    return switch (snapshot) {
        .cost, .usage => blk: {
            var report = demoUsageReport(.session);
            var models = [_]@import("../session/usage_report.zig").ModelUsage{.{ .model = @constCast("anthropic/claude-sonnet-4-5"), .totals = report.totals.? }};
            report.models = &models;
            break :blk snapshotResult(arena, "usage", output_contracts.UsageSnapshot{ .locale = locale, .report = &report, .include_labels = true });
        },
        .status => snapshotResult(arena, "status", output_contracts.StatusSnapshot{
            .locale = locale,
            .model = "anthropic/claude-sonnet-4-5",
            .provider = provider,
            .provider_endpoint = "https://api.anthropic.com",
            .version = "0.0.1",
            .auth = .{ .provider = provider, .active_source = .configured, .provider_configured = true },
            .connected_providers = &.{"anthropic"},
            .permission_mode = .ask,
            .workspace_root = "/home/alex/projects/reirin",
            .history_turns = 1,
            .session_permission_grants = 1,
            .agent_step_limit = 0,
        }),
        .permissions_unacknowledged, .permissions_acknowledged => @compileError("permission fixtures use the canonical PermissionsSnapshot serializer"),
        .trace => @compileError("trace fixtures use the typed BlobRef and localized saved-path notice"),
    };
}

fn demoUsageReport(scope: @import("../session/usage_report.zig").Scope) @import("../session/usage_report.zig").Snapshot {
    return .{
        .scope = scope,
        .snapshot_time_ms = created_at_ms + 5200,
        .window_start_ms = created_at_ms,
        .coverage_started_at_ms = created_at_ms,
        .coverage = .full,
        .completeness = .complete,
        .totals = .{ .total_tokens = 2762, .input_tokens = 1420, .output_tokens = 318, .cache_read_tokens = 1024, .cache_write_tokens = 0, .reasoning_tokens = 96, .request_count = 1, .total_cost = 0.00471, .cost_estimated = false },
        .models = &.{},
        .session_activity = if (scope == .session) .{ .api_duration_complete = true, .wall_duration_complete = false, .code_complete = true, .api_duration_ms = 1200, .wall_duration_ms = 3400, .lines_added = 5, .lines_removed = 2 } else null,
    };
}

fn usageValue(arena: Allocator, locale: i18n.Locale, scope: @import("../session/usage_report.zig").Scope) !std.json.Value {
    const usage = @import("../session/usage_report.zig");
    var report = demoUsageReport(scope);
    report.window_start_ms = switch (scope) {
        .session => created_at_ms,
        .hours_24 => report.snapshot_time_ms - std.time.ms_per_day,
        .days_7 => report.snapshot_time_ms - 7 * std.time.ms_per_day,
        .days_30 => report.snapshot_time_ms - 30 * std.time.ms_per_day,
    };
    var models: [5]usage.ModelUsage = undefined;
    if (scope == .days_30) {
        // An independent empty-window example.
        report.coverage = .not_started;
        report.coverage_started_at_ms = null;
        report.totals = null;
    } else {
        report.coverage = if (scope == .days_7) .partial else .full;
        report.coverage_started_at_ms = if (scope == .days_7) created_at_ms - 3 * std.time.ms_per_day else report.window_start_ms;
        report.completeness = if (scope == .days_7) .incomplete else .complete;
        const multiplier: u64 = if (scope == .days_7) 11 else 1;
        var totals: usage.Totals = .{
            .total_tokens = 0,
            .input_tokens = 0,
            .output_tokens = 0,
            .cache_read_tokens = 0,
            .cache_write_tokens = 0,
            .reasoning_tokens = 0,
            .request_count = 0,
            .total_cost = 0,
        };
        const names = [_][]const u8{ "anthropic/claude-sonnet-4-5", "openai/gpt-5-mini", "vendor/fast-model", "deepseek/deepseek-v3", "openai/gpt-5-nano" };
        const weights = [_]u64{ 55, 20, 12, 8, 5 };
        const origins = [_]usage.FeatureOrigin{ .general, .review, .architecture, .planner, .dream };
        for (names, weights, origins, &models) |name, weight, origin, *model| {
            const scale = weight * multiplier;
            const row: usage.Totals = .{
                .total_tokens = 220 * scale,
                .input_tokens = 180 * scale,
                .output_tokens = 40 * scale,
                .cache_read_tokens = 105 * scale,
                .cache_write_tokens = 20 * scale,
                .reasoning_tokens = 14 * scale,
                .request_count = multiplier,
                .total_cost = @as(f64, @floatFromInt(scale)) * 0.00134,
                .cost_estimated = origin == .planner,
            };
            model.* = .{ .model = @constCast(name), .totals = row };
            inline for (.{ "total_tokens", "input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "total_cost" }) |key| {
                @field(totals, key) += @field(row, key);
            }
            totals.reasoning_tokens = totals.reasoning_tokens.? + row.reasoning_tokens.?;
            totals.request_count = totals.request_count.? + multiplier;
            totals.cost_estimated = totals.cost_estimated or row.cost_estimated;
            if (origin != .general) {
                const incomplete = scope == .days_7 and origin == .planner;
                report.origins.getPtr(origin).* = .{
                    .invocation_count = multiplier + @intFromBool(incomplete),
                    .incomplete = incomplete,
                    .settled = .{
                        .input_tokens = row.input_tokens,
                        .output_tokens = row.output_tokens,
                        .cache_read_tokens = row.cache_read_tokens,
                        .cache_write_tokens = row.cache_write_tokens,
                        .reasoning_tokens = row.reasoning_tokens,
                        .request_count = multiplier,
                        .total_cost = row.total_cost,
                        .cost_estimated = row.cost_estimated,
                    },
                };
            }
        }
        report.totals = totals;
        report.models = &models;
    }
    if (report.session_activity) |*activity| {
        activity.api_duration_ms = 3200;
        activity.wall_duration_ms = 5200;
        activity.wall_duration_complete = true;
        activity.lines_added = 24;
        activity.lines_removed = 9;
    }
    return std.json.parseFromSliceLeaky(std.json.Value, arena, try (output_contracts.UsageSnapshot{ .locale = locale, .report = &report, .include_dashboard_details = true, .include_labels = true }).renderJson(arena), .{});
}

const QuerySpec = struct { method: []const u8, params: []const u8, result: ?[]const u8 = null };

fn querySpec(comptime kind: QueryKind) QuerySpec {
    return comptime switch (kind) {
        .usage_session, .usage_hours_24, .usage_days_7, .usage_days_30 => .{
            .method = "_reirin/usage/get",
            .params = std.fmt.comptimePrint("{{\"session_id\":\"{s}\",\"scope\":\"{s}\"}}", .{ session_id, @tagName(kind)["usage_".len..] }),
        },
        .settings => .{
            .method = "_reirin/settings/get",
            .params =
            \\{"scope":"project","workspace_root":"/home/alex/projects/reirin"}
            ,
        },
        .models => .{
            .method = "_reirin/models/list",
            .params =
            \\{"session_id":"session-protocol-demo","query":"sonnet"}
            ,
            .result =
            \\{"kind":"models","count":1,"shown_count":1,"more_count":0,"private_models_hidden":false,"ids":["anthropic/claude-sonnet-4-5"],"models":[{"id":"anthropic/claude-sonnet-4-5","source":"anthropic","context_window":200000,"max_output_tokens":64000,"reasoning_efforts":["low","medium","high"],"fast_supported":false}]}
            ,
        },
        .sessions => .{
            .method = "_reirin/session/list",
            .params =
            \\{"workspace_root":"/home/alex/projects/reirin","query":"protocol","limit":20,"actionable_for":"session-picker-current"}
            ,
            .result = "{\"sessions\":[" ++ session_json ++ "]}",
        },
        .tree => .{
            .method = "_reirin/session/tree",
            .params =
            \\{"session_id":"session-protocol-demo"}
            ,
            // SessionQueries.treeJson: durable numeric node ids and journals.
            .result =
            \\{"revision":7,"selected":2,"root_checkpoint":"checkpoint-protocol-start","entries":[{"id":1,"parent_id":0,"kind":"user","timestamp_ms":1793966400000,"text":"Review the protocol and explain the transport diagram.","label":"Protocol review","checkpoint":null,"before_checkpoint":"checkpoint-protocol-start","selected":true},{"id":2,"parent_id":1,"kind":"assistant","timestamp_ms":1793966405200,"text":"The desktop uses JSON-RPC 2.0 over a local socket.","label":null,"checkpoint":"checkpoint-protocol-reviewed","before_checkpoint":null,"selected":true}],"backups":[{"journal_name":"restore-protocol-review","target_id":"checkpoint-protocol-start","backup_id":"backup-protocol-reviewed","state":"completed","recovered_by":null}]}
            ,
        },
        .crew => .{
            .method = "_reirin/crew/get",
            .params =
            \\{"workspace_root":"/home/alex/projects/reirin","session_id":"session-protocol-demo","cemetery_offset":0,"cemetery_limit":2}
            ,
        },
        .remote => .{ .method = "_reirin/remote/machines", .params = "{}", .result = remote_listing_json },
        .file_completion => .{
            .method = "_reirin/complete",
            .params =
            \\{"session_id":"session-protocol-demo","kind":"file","query":"@docs/desktop/pro","limit":10}
            ,
            .result =
            \\{"items":[{"label":"docs/desktop/protocol.md","insert":"@docs/desktop/protocol.md","detail":"file"}]}
            ,
        },
        .command_completion => .{
            .method = "_reirin/complete",
            .params =
            \\{"session_id":"session-protocol-demo","kind":"command","query":"/sta","limit":10}
            ,
        },
        .skill_completion => .{
            .method = "_reirin/complete",
            .params =
            \\{"session_id":"session-protocol-demo","kind":"skill","query":"$protocol","limit":10}
            ,
            .result =
            \\{"items":[{"label":"protocol-review","insert":"$protocol-review","detail":"Review wire framing, required fields, and replay ordering.","path":"/home/alex/projects/reirin/.reirin/skills/protocol-review/SKILL.md","display_source":"workspace_reirin"}]}
            ,
        },
        .commands => .{
            .method = "_reirin/command/list",
            .params =
            \\{"session_id":"session-protocol-demo"}
            ,
        },
        .suggestion => .{
            .method = "_reirin/suggest",
            .params =
            \\{"session_id":"session-protocol-demo"}
            ,
            .result =
            \\{"text":"Add a reconnect example to the transport guide."}
            ,
        },
        .block_detail => .{
            .method = "_reirin/session/block_detail",
            .params =
            \\{"session_id":"session-protocol-demo","block_id":"block-tool"}
            ,
            .result =
            \\{"output":"# Reirin daemon protocol\n\nJSON-RPC 2.0, one UTF-8 JSON object per line.","raw_input":"{\"path\":\"docs/desktop/protocol.md\",\"offset\":1,\"limit\":45}"}
            ,
        },
        .attach => .{
            .method = "_reirin/session/attach",
            .params =
            \\{"session_id":"session-protocol-demo"}
            ,
        },
        .daemon_status => .{ .method = "_reirin/daemon/status", .params = "{}", .result = daemon_status_json },
        .daemon_status_unavailable => .{ .method = "_reirin/daemon/status", .params = "{}", .result = daemon_status_unavailable_json },
        .blob_get => .{
            .method = "_reirin/blob/get",
            .params = std.fmt.comptimePrint("{{\"blob_id\":\"blob-transport-diagram\",\"offset\":0,\"length\":{d}}}", .{diagram_png_size}),
            .result = "{\"data_b64\":\"" ++ diagram_png_base64 ++ "\",\"eof\":true}",
        },
        .trace_blob_get => .{
            .method = "_reirin/blob/get",
            .params = std.fmt.comptimePrint("{{\"blob_id\":\"{s}\",\"offset\":0,\"length\":{d}}}", .{ trace_blob_id, trace_markdown.len }),
            .result = "{\"data_b64\":\"" ++ trace_base64 ++ "\",\"eof\":true}",
        },
        .history => .{
            .method = "_reirin/history/list",
            .params = "{\"workspace_root\":\"/home/alex/projects/reirin\",\"limit\":100}",
            .result = "{\"entries\":[{\"text\":\"Review the protocol and explain the transport diagram.\",\"timestamp_ms\":1793966400000},{\"text\":\"  Preserve composer whitespace.  \",\"timestamp_ms\":1793966405200}]}",
        },
        .history_record => .{
            .method = "_reirin/history/record",
            .params = "{\"session_id\":\"" ++ session_id ++ "\",\"text\":\"/help\"}",
            .result = "{}",
        },
        .attach_remembered => .{
            .method = "_reirin/session/attach",
            .params = "{\"resume_target\":\"remembered\",\"workspace_root\":\"/home/alex/projects/reirin\"}",
        },
        .attach_last => .{
            .method = "_reirin/session/attach",
            .params = "{\"resume_target\":\"last\",\"workspace_root\":\"/home/alex/projects/reirin\"}",
        },
        .detach => .{
            .method = "_reirin/session/detach",
            .params = "{\"session_id\":\"session-protocol-demo\"}",
            .result = "{}",
        },
        .detach_handoff => .{
            .method = "_reirin/session/detach",
            .params = "{\"session_id\":\"session-protocol-demo\",\"resume_handoff\":true,\"close\":true}",
            .result = "{\"resume_session_id\":\"session-protocol-demo\"}",
        },
        .detach_pristine => .{
            .method = "_reirin/session/detach",
            .params = "{\"session_id\":\"session-pristine\",\"resume_handoff\":true}",
            .result = "{\"resume_session_id\":null}",
        },
        .attach_replay => .{
            .method = "_reirin/session/attach",
            .params = std.fmt.comptimePrint("{{\"session_id\":\"" ++ session_id ++ "\",\"since_seq\":{d}}}", .{std.meta.tags(EventType).len - 1}),
        },
        .acknowledge_full_access, .acknowledge_full_access_failure => .{ .method = "_reirin/permissions/acknowledge_full_access", .params = "{}" },
        .attach_acknowledged => .{ .method = "_reirin/session/attach", .params = "{\"session_id\":\"session-protocol-demo\"}" },
        .child_snapshot => .{ .method = "_reirin/session/child_snapshot", .params = "{\"session_id\":\"session-protocol-demo\",\"child_session_id\":\"session-protocol-reviewer\"}" },
        .attach_blob => querySpec(.attach),
        .child_snapshot_blob => querySpec(.child_snapshot),
        .block_detail_blob => querySpec(.block_detail),
        .turn_cancel, .turn_retract => .{
            .method = if (kind == .turn_cancel) "_reirin/turn/cancel" else "_reirin/turn/retract",
            .params = "{\"session_id\":\"session-protocol-demo\"}",
            .result = "{\"restored_draft\":{\"revision\":8,\"text\":\"Queued original\",\"attachments\":[],\"skills\":[]},\"restored\":[{\"text\":\"Queued original\",\"attachments\":[],\"skills\":[]}]}",
        },
        .turn_retract_empty => .{
            .method = "_reirin/turn/retract",
            .params = "{\"session_id\":\"session-protocol-demo\"}",
            .result = "{\"restored_draft\":null,\"restored\":[]}",
        },
        .file_review => .{
            .method = "_reirin/interaction/file_review",
            .params = "{\"session_id\":\"session-protocol-demo\",\"interaction_id\":\"interaction-permission\"}",
            .result = "{\"lines\":[{\"op\":\"deletion\",\"old_line\":1,\"new_line\":null,\"text\":\"Transport: ACP\",\"elision_count\":0},{\"op\":\"addition\",\"old_line\":null,\"new_line\":1,\"text\":\"Transport: JSON-RPC 2.0\",\"elision_count\":0}],\"additions\":1,\"deletions\":1}",
        },
        .file_review_blob => .{
            .method = "_reirin/interaction/file_review",
            .params = "{\"session_id\":\"session-protocol-demo\",\"interaction_id\":\"interaction-permission-large\"}",
            .result = "{\"review_blob\":{\"blob_id\":\"blob-file-review\",\"mime_type\":\"application/json\",\"size\":262145,\"name\":\"file-review-interaction-permission-large.json\"}}",
        },
        .file_review_blob_get_first, .file_review_blob_get_last => .{
            .method = "_reirin/blob/get",
            .params = if (kind == .file_review_blob_get_first) "{\"blob_id\":\"blob-file-review\",\"offset\":0,\"length\":196608}" else "{\"blob_id\":\"blob-file-review\",\"offset\":196608,\"length\":196608}",
        },
        .background_snapshot => .{
            .method = "_reirin/session/background_snapshot",
            .params = std.fmt.comptimePrint("{{\"session_id\":\"" ++ session_id ++ "\",\"turn_id\":{d}}}", .{background_turn_id}),
        },
        .background_snapshot_blob => querySpec(.background_snapshot),
        .background_unsubscribe => .{
            .method = "_reirin/session/background_unsubscribe",
            .params = querySpec(.background_snapshot).params,
            .result = "{}",
        },
        .mcp_servers => .{
            .method = "_reirin/mcp/catalog",
            .params =
            \\{"session_id":"session-protocol-demo","section":"servers","since":"previous","wait_ms":1000}
            ,
            .result =
            \\{"revision":"fixture-revision","servers":[{"name":"docs","identity":null,"source":"workspace","scope":"workspace","workspace_admission":"pending","required":false,"transport":"stdio","protocol_version":null,"connection":"disabled","reloading":false,"authentication":"none","counts":{"tools":null,"resources":null,"resource_templates":null,"prompts":null},"failure":null}],"configuration_issues":[]}
            ,
        },
        .mcp_tools => .{
            .method = "_reirin/mcp/catalog",
            .params =
            \\{"session_id":"session-protocol-demo","section":"tools"}
            ,
            .result =
            \\{"tools":["mcp__docs__search"]}
            ,
        },
        .mcp_resources => .{
            .method = "_reirin/mcp/catalog",
            .params =
            \\{"session_id":"session-protocol-demo","section":"resources","server":"docs"}
            ,
            .result =
            \\{"resources":[{"server_name":"docs","uri":"docs://guide","name":"guide","title":null,"description":null,"mime_type":"text/plain","is_template":false}],"templates":[{"server_name":"docs","uri":"docs://{topic}","name":"topic","title":null,"description":null,"mime_type":null,"is_template":true}]}
            ,
        },
        .mcp_prompts => .{
            .method = "_reirin/mcp/catalog",
            .params =
            \\{"session_id":"session-protocol-demo","section":"prompts","server":"docs"}
            ,
            .result =
            \\{"prompts":[{"server_name":"docs","name":"review","title":null,"description":null,"arguments":[{"name":"topic","description":null,"required":true}]}]}
            ,
        },
        .mcp_tools_preview => .{
            .method = "_reirin/mcp/preview",
            .params =
            \\{"session_id":"session-protocol-demo","section":"tools","identity":"mcp__docs__search"}
            ,
            .result =
            \\{"display":"MCP preview: protocol","insert":"protocol"}
            ,
        },
        .mcp_resources_preview => .{
            .method = "_reirin/mcp/preview",
            .params =
            \\{"session_id":"session-protocol-demo","section":"resources","identity":"docs://{topic}","server":"docs","arguments":[{"name":"topic","value":"protocol"}],"template":true}
            ,
            .result =
            \\{"display":"MCP preview: protocol","insert":"protocol"}
            ,
        },
        .mcp_prompts_preview => .{
            .method = "_reirin/mcp/preview",
            .params =
            \\{"session_id":"session-protocol-demo","section":"prompts","identity":"review","server":"docs","arguments":[{"name":"topic","value":"protocol"}]}
            ,
            .result =
            \\{"display":"MCP preview: protocol","insert":"protocol"}
            ,
        },
        .mcp_resources_complete => .{
            .method = "_reirin/mcp/complete",
            .params =
            \\{"session_id":"session-protocol-demo","section":"resources","server":"docs","identity":"docs://{topic}","argument":{"name":"topic","value":"pro"},"context":[{"name":"language","value":"en"}]}
            ,
            .result =
            \\{"values":["protocol"]}
            ,
        },
        .mcp_prompts_complete => .{
            .method = "_reirin/mcp/complete",
            .params =
            \\{"session_id":"session-protocol-demo","section":"prompts","server":"docs","identity":"review","argument":{"name":"topic","value":"pro"},"context":[{"name":"language","value":"en"}]}
            ,
            .result =
            \\{"values":["protocol"]}
            ,
        },
        .mcp_action => .{
            .method = "_reirin/mcp/action",
            .params =
            \\{"session_id":"session-protocol-demo","action":"reload"}
            ,
            .result =
            \\{"feedback":null,"failed":false,"revision":"fixture-revision","servers":[],"configuration_issues":[]}
            ,
        },
        .mcp_action_interaction => .{
            .method = "_reirin/mcp/action",
            .params =
            \\{"session_id":"session-protocol-demo","action":"remove","server":"docs"}
            ,
            .result =
            \\{"kind":"interaction","interaction_id":"interaction-mcp_confirm"}
            ,
        },
        .mcp_confirm => .{
            .method = "_reirin/mcp/confirm",
            .params =
            \\{"session_id":"session-protocol-demo","interaction_id":"interaction-mcp_confirm","confirmed":false}
            ,
            .result =
            \\{"feedback":null,"failed":false,"revision":"fixture-revision","servers":[],"configuration_issues":[]}
            ,
        },
        .skills => .{
            .method = "_reirin/skills/list",
            .params =
            \\{"session_id":"session-protocol-demo"}
            ,
            .result =
            \\{"skills":[{"name":"protocol-review","description":"Review wire framing.","path":"/home/alex/projects/reirin/.reirin/skills/protocol-review/SKILL.md","source":"workspace_reirin"}]}
            ,
        },
        .providers => .{
            .method = "_reirin/providers/list",
            .params = "{}",
            .result =
            \\{"providers":[{"id":"anthropic-work","protocol":"anthropic-messages","base_url":"https://api.anthropic.com","auth":"x-api-key","credential":"ready","default_model":"claude-sonnet-4-5"},{"id":"lab","protocol":"openai-responses","base_url":"https://llm.lab.example/v1","auth":"bearer","credential":"missing"},{"id":"local","protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":"none","credential":"not_required"}]}
            ,
        },
        .provider_add_rejected => .{
            .method = "_reirin/providers/add",
            .params =
            \\{"name":"lab","protocol":"openai-responses","base_url":"http://llm.lab.example/v1","auth":"bearer","api_key":""}
            ,
        },
        .workspace_folders => .{
            .method = "_reirin/workspace/folders",
            .params = "{\"session_id\":\"" ++ session_id ++ "\"}",
        },
        // The desktop sidebar's unfiltered list, then a search by title or conversation text.
        .sessions_all => .{
            .method = "_reirin/session/list",
            .params = "{}",
            .result = "{\"sessions\":[" ++ session_json ++ "," ++ other_sessions_json ++ "]}",
        },
        .sessions_search => .{
            .method = "_reirin/session/list",
            .params =
            \\{"query":"replay","limit":50}
            ,
            .result = "{\"sessions\":[" ++ other_sessions_json[0 .. std.mem.indexOfScalar(u8, other_sessions_json, '\n').? - 1] ++ "]}",
        },
        .provider_use => .{
            .method = "_reirin/providers/use",
            .params = "{\"session_id\":\"" ++ session_id ++ "\",\"id\":\"anthropic-work\"}",
        },
        .auth_login => .{ .method = "_reirin/auth/login", .params = "{\"account\":\"demo\",\"password\":\"fixture-only\",\"device_label\":\"Workstation\"}", .result = "{\"signed_in\":true,\"account\":\"demo\"}" },
        .auth_status => .{ .method = "_reirin/auth/status", .params = "{}", .result = "{\"signed_in\":true,\"account\":\"demo\",\"gateway_url\":\"https://gateway.example.com\"}" },
        .auth_logout => .{ .method = "_reirin/auth/logout", .params = "{}", .result = "{}" },
        .update_respond => .{ .method = "_reirin/update/respond", .params = "{\"choice\":\"later\"}", .result = "{\"current_version\":\"4f2ac9137e80\",\"state\":\"idle\"}" },
        .services_run => .{
            .method = "_reirin/services/run",
            .params = "{\"session_id\":\"" ++ session_id ++ "\",\"service\":\"review\"}",
        },
        // A local server saved with its environment beside the canonical add line.
        .mcp_action_add_env => .{
            .method = "_reirin/mcp/action",
            .params =
            \\{"session_id":"session-protocol-demo","action":"add","transport":"local","name":"docs","target":"npx","arguments":"-y @modelcontextprotocol/server-everything","env":{"DOCS_ROOT":"/home/alex/projects/reirin/docs","LOG_LEVEL":"warn"}}
            ,
            .result =
            \\{"feedback":"Saved MCP server 'docs'.","failed":false,"revision":"fixture-revision","servers":[],"configuration_issues":[]}
            ,
        },
        // The profile catalog every non-project Settings category lists.
        .settings_profile => .{
            .method = "_reirin/settings/get",
            .params =
            \\{"scope":"profile","workspace_root":"/home/alex/projects/reirin"}
            ,
        },
        .visual_dispatch => .{
            .method = "_reirin/visual/dispatch",
            .params =
            \\{"session_id":"session-protocol-demo","visual_id":"visual-protocol-demo","event":"select","payload":{"node":"daemon"},"base_rev":1}
            ,
            .result =
            \\{"visual_id":"visual-protocol-demo","state_rev":2,"state":{"selected":"daemon"}}
            ,
        },
        .visual_query => .{
            .method = "_reirin/visual/query",
            .params =
            \\{"session_id":"session-protocol-demo","visual_id":"visual-protocol-demo","source":"logs","search":"daemon","offset":0,"limit":20}
            ,
            .result =
            \\{"visual_id":"visual-protocol-demo","source":"logs","total":1,"offset":0,"limit":20,"columns":["level","message"],"rows":[{"level":"info","message":"daemon ready"}]}
            ,
        },
        .visual_raster => .{
            .method = "_reirin/visual/raster",
            .params =
            \\{"session_id":"session-protocol-demo","visual_id":"visual-protocol-demo","node_id":"arch","width_px":320,"height_px":180,"theme":"dark","encoding":"png"}
            ,
            .result =
            \\{"visual_id":"visual-protocol-demo","node_id":"arch","width_px":320,"height_px":180,"encoding":"png","data_base64":"iVBORw0KGgo="}
            ,
        },
    };
}

fn settingsValue(arena: Allocator, locale: i18n.Locale, scope: settings.Scope) !std.json.Value {
    var project: settings_catalog.ProjectView = .{};
    project.init(locale, .{}, .{}, .{});
    const service: settings.Service = .{ .alloc = arena, .workspace_root = "/home/alex/projects/reirin" };
    const bytes = try service.encode(scope, .{ .locale = locale, .project = &project });
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
}

// The provider form's rejection comes from the daemon's own validators and
// localized error texts, against a profile that already names `lab`.
fn providerAddRejectedValue(arena: Allocator, locale: i18n.Locale, params: std.json.Value) !std.json.Value {
    const existing = [_]@import("../config/configured_provider.zig").Definition{.{ .id = "lab", .protocol = .@"openai-responses", .base_url = "https://llm.lab.example/v1", .auth = .bearer }};
    const draft = try arena.create(provider_addition.Draft);
    draft.* = .initial(null);
    defer draft.close();
    const get = struct {
        fn text(value: std.json.Value, key: []const u8) []const u8 {
            return value.object.get(key).?.string;
        }
    }.text;
    const rejected = provider_addition.fill(draft, .{ .name = get(params, "name"), .protocol = get(params, "protocol"), .base_url = get(params, "base_url"), .auth = get(params, "auth"), .api_key = get(params, "api_key") }, .{ .definitions = &existing });
    return jsonValue(arena, .{ .added = false, .errors = (try settings.Service.providerFormErrors(arena, locale, rejected)).? });
}

// Both snapshots carry the session's saved rules, as `/permissions` lists
// them for revocation. Each mode matches its attach config: the plain attach
// asks, the acknowledged one has full access.
fn permissionsValue(arena: Allocator, locale: i18n.Locale, acknowledged: bool) !std.json.Value {
    const permission_state = @import("../permissions/session_permission_state.zig");
    var saved: permission_state.State = .{};
    for ([_]struct { []const u8, permission_state.Decision }{ .{ "run_command: zig build test", .allow }, .{ "write_file: docs/desktop/protocol.md", .allow }, .{ "run_command: git push", .deny } }, 1..) |rule, id| {
        try saved.rules.append(arena, .{ .id = .{ .value = id }, .key = try .init(.command, rule[0]), .display_identity = try arena.dupe(u8, rule[0]), .decision = rule[1], .generation = id });
    }
    const bytes = try (output_contracts.PermissionsSnapshot{
        .locale = locale,
        .workspace_root = "/home/alex/projects/reirin",
        .mode = if (acknowledged) .full_access else .ask,
        .grants = &.{},
        .full_access_acknowledged = acknowledged,
        .saved_rules = saved,
    }).renderJson(arena);
    return jsonValue(arena, .{ .kind = "snapshot", .snapshot_type = "permissions", .snapshot = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) });
}

// Fixture facts enter the same pure roster projection and snapshot serializer
// as product queries and events; this is not a second wire-shape definition.
fn crewValue(arena: Allocator) !std.json.Value {
    var picture: crew_model.Picture = .{
        .standing = .{
            .xp = 72,
            .counters = .{ .tests_fixed = 1, .stages_cleared = 1, .files_committed = 1, .approvals_granted = 1 },
            .streak = 2,
            .award_count = 1,
        },
        .mission = .{
            .active = true,
            .goal = .init("Describe the desktop transport accurately"),
            .stage_count = 2,
            .started_ms = created_at_ms,
            .xp = 72,
            .tool_calls = 3,
            .failed_tools = 1,
            .tests_fixed = 1,
            .stages_cleared = 1,
            .files_committed = 1,
            .approvals = 1,
        },
        .services = .{ .turn_running = true, .planner = .thinking },
        .awaiting_user = true,
        .now_wall_ms = created_at_ms + 5200,
    };
    picture.standing.unlocked[@intFromEnum(crew_rules.AchievementId.first_green)] = created_at_ms + 4000;
    picture.standing.awards[0] = .{
        .kind = .test_fixed,
        .xp = crew_rules.xp_table.get(.test_fixed),
        .label = .init("Protocol replay regression"),
        .at_ms = created_at_ms + 4000,
    };
    picture.mission.stages[0] = .{ .key = .init("framing"), .label = .init("Check message framing"), .state = .cleared };
    picture.mission.stages[1] = .{ .key = .init("replay"), .label = .init("Review reconnect replay"), .state = .in_progress };
    const previous: crew_model.Roster = .{};
    crew_roster.project(&previous, .{
        .main = .{
            .turn_active = true,
            .phase = .running,
            .tool = .read,
            .activity = "Reading docs/desktop/protocol.md",
            .task = "Review desktop protocol",
            .latest = "Checking replay ordering.",
            .started_ms = created_at_ms,
            .steps = 3,
            .failed_steps = 1,
            .tokens = 1738,
        },
        .planner = .{ .configured = true, .state = .thinking },
        .subagents = &.{.{
            .agent = "Schema review",
            .ordinal = 1,
            .label = "Review field requirements",
            .node_state = .active,
            .tool_name = "read_file",
            .tool_target = "docs/desktop/protocol.md",
            .task = "Review protocol field requirements",
            .latest = "Checking interaction response fields.",
            .started_ms = created_at_ms + 200,
            .steps = 3,
            .tokens = 620,
        }},
        .hidden_subagents = 2,
    }, &picture.roster);
    const records = [_]memorial.Entry{
        .{
            .parent_id = .init(session_id),
            .child_id = .init("session-protocol-reviewed"),
            .name = .init("Transport review"),
            .root_turn_id = 1,
            .work_id = .init("work-transport-review"),
            .work_generation = 1,
            .ended_at_ms = created_at_ms + 3000,
            .outcome = .completed,
            .report = try memorial.Report.init("Review complete", "Checked transport fields", "Documented."),
        },
        .{
            .parent_id = .init(session_id),
            .child_id = .init("session-protocol-interrupted"),
            .name = .init("Interrupted review"),
            .root_turn_id = 1,
            .work_id = .init("work-interrupted-review"),
            .work_generation = 1,
            .outcome = .interrupted,
        },
    };
    const json = try (output_contracts.CrewSnapshot{
        .workspace_root = "/home/alex/projects/reirin",
        .standing = &picture.standing,
        .picture = &picture,
        .cemetery = .{ .available = true, .total = 3, .next_offset = 2, .revision = 3, .records = &records },
    }).renderJson(arena);
    return std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
}

fn snapshotValue(arena: Allocator) !std.json.Value {
    var snapshot = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"session\":" ++ session_json ++ ",\"blocks\":[],\"interactions\":[]}", .{});
    try snapshot.object.put(arena, "seq", .{ .integer = std.meta.tags(EventType).len });
    try snapshot.object.put(arena, "crew", try crewValue(arena));
    const blocks = snapshot.object.getPtr("blocks").?;
    inline for (comptime std.meta.tags(BlockKind)) |kind| {
        try blocks.array.append(try std.json.parseFromSliceLeaky(std.json.Value, arena, comptime blockJson(kind), .{}));
    }
    try snapshot.object.getPtr("interactions").?.array.append(try interactionValue(arena, .permission));
    inline for (.{ EventType.draft, .status, .progress, .activity, .children, .background, .usage, .config }) |event_type| {
        const payload = try std.json.parseFromSliceLeaky(std.json.Value, arena, comptime eventFields(event_type), .{});
        const value = payload.object.get(@tagName(event_type)).?;
        if (event_type == .activity) try localizeActivity(arena, value);
        try snapshot.object.put(arena, @tagName(event_type), value);
    }
    // Ordinary sessions use ask mode; the config event exercises the separate
    // unacknowledged full-access transition without warning in every view.
    try snapshot.object.getPtr("config").?.object.put(arena, "permission_mode", .{ .string = "ask" });
    var result = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{}", .{});
    try result.object.put(arena, "session_id", .{ .string = session_id });
    try result.object.put(arena, "snapshot", snapshot);
    try result.object.put(arena, "crew", snapshot.object.get("crew").?);
    return result;
}

fn acknowledgedSnapshotValue(arena: Allocator) !std.json.Value {
    var result = try snapshotValue(arena);
    const snapshot = result.object.getPtr("snapshot").?;
    try snapshot.object.getPtr("config").?.object.put(arena, "permission_mode", .{ .string = "full-access" });
    try snapshot.object.getPtr("config").?.object.put(arena, "full_access_acknowledged", .{ .bool = true });
    return result;
}

fn childSnapshotValue(arena: Allocator) !std.json.Value {
    const attached = try snapshotValue(arena);
    var snapshot = attached.object.get("snapshot").?;
    const session = snapshot.object.getPtr("session").?;
    try session.object.put(arena, "session_id", .{ .string = "session-protocol-reviewer" });
    try session.object.put(arena, "title", .{ .string = "Protocol reviewer" });
    try session.object.put(arena, "parent_session_id", .{ .string = session_id });
    try session.object.put(arena, "attention", .{ .integer = 0 });
    try session.object.put(arena, "background_turns", .{ .integer = 0 });
    inline for (.{ "interactions", "children", "background" }) |name| try snapshot.object.put(arena, name, try std.json.parseFromSliceLeaky(std.json.Value, arena, "[]", .{}));
    try snapshot.object.put(arena, "draft", try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"revision\":0,\"text\":\"\",\"attachments\":[],\"skills\":[]}", .{}));
    return snapshot;
}

fn backgroundSnapshotValue(arena: Allocator, blob: bool) !std.json.Value {
    const seq: u64 = std.meta.tags(EventType).len;
    if (blob) return jsonValue(arena, .{
        .turn_id = background_turn_id,
        .snapshot_seq = seq,
        .snapshot_blob = drafts.BlobRef{
            .blob_id = "blob-background-snapshot",
            .mime_type = "application/json",
            .size = snapshot_transport.max_inline_snapshot_bytes + 1,
            .name = try std.fmt.allocPrint(arena, "snapshot-{s}-{d}.json", .{ session_id, seq }),
        },
    });
    var snapshot = try jsonValue(arena, .{ .turn_id = background_turn_id, .seq = seq, .blocks = @as([]const std.json.Value, &.{}) });
    const blocks = snapshot.object.getPtr("blocks").?;
    inline for (comptime std.meta.tags(BlockKind)) |kind| {
        var block = try std.json.parseFromSliceLeaky(std.json.Value, arena, comptime blockJson(kind), .{});
        try block.object.put(arena, "turn_id", .{ .string = std.fmt.comptimePrint("{d}", .{background_turn_id}) });
        try blocks.array.append(block);
    }
    return snapshot;
}

// Like the other constructed envelopes, these describe representative payloads
// rather than run a host. Use the production serializer and BlobRef type so the
// inline/blob union, sequence, identities and optional fields cannot drift.
fn blobSnapshotValue(arena: Allocator, child: bool) !std.json.Value {
    const target_id = if (child) "session-protocol-reviewer" else session_id;
    const seq = std.meta.tags(EventType).len;
    var snapshot: snapshot_transport.Snapshot = .{
        .alloc = arena,
        .seq = seq,
        .body = .{ .blob = .{
            .blob_id = if (child) "blob-child-snapshot" else "blob-session-snapshot",
            .mime_type = "application/json",
            .size = snapshot_transport.max_inline_snapshot_bytes + 1,
            .name = try std.fmt.allocPrint(arena, "snapshot-{s}-{d}.json", .{ target_id, seq }),
        } },
    };
    // This constructed reference has no store lease; all memory belongs to arena.
    const bytes = if (child)
        try snapshot.childResult(target_id)
    else
        try snapshot.attachResult(target_id, try std.json.Stringify.valueAlloc(arena, try crewValue(arena), .{}));
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
}
fn replayValue(arena: Allocator) !std.json.Value {
    var result = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{}", .{});
    try result.object.put(arena, "session_id", .{ .string = session_id });
    try result.object.put(arena, "replay_from", .{ .integer = std.meta.tags(EventType).len });
    try result.object.put(arena, "crew", try crewValue(arena));
    return result;
}

fn field(value: std.json.Value, key: []const u8) !std.json.Value {
    if (value != .object) return error.ExpectedObject;
    return value.object.get(key) orelse error.MissingField;
}

fn string(value: std.json.Value) ![]const u8 {
    if (value != .string) return error.ExpectedString;
    return value.string;
}

fn requireFields(value: std.json.Value, names: []const []const u8) !void {
    for (names) |name| _ = try field(value, name);
}

fn checkCoverage(comptime Enum: type, seen: *[std.meta.tags(Enum).len]bool, value: std.json.Value) !void {
    const name = try string(value);
    const tag = std.meta.stringToEnum(Enum, name) orelse return error.UnknownFixtureKind;
    const index = @intFromEnum(tag);
    try std.testing.expect(!seen[index]);
    seen[index] = true;
}

fn expectCovered(seen: []const bool) !void {
    for (seen) |covered| try std.testing.expect(covered);
}

test "protocol fixtures parse as complete JSON-RPC lines" {
    // Renders and parses every category, including the ~480 KB query fixture.
    try @import("test_tier").requireSlow();
    inline for (comptime std.meta.tags(Category)) |category| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try writeCategory(std.testing.allocator, &out.writer, category, .en);
        try std.testing.expect(std.mem.endsWith(u8, out.written(), "\n"));
        var lines = std.mem.splitScalar(u8, out.written(), '\n');
        var count: usize = 0;
        while (lines.next()) |line| {
            if (line.len == 0) {
                try std.testing.expect(lines.next() == null);
                break;
            }
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
            defer parsed.deinit();
            const message = parsed.value;
            try std.testing.expectEqualStrings("2.0", try string(try field(message, "jsonrpc")));
            if (message.object.get("method")) |method| {
                _ = try string(method);
                try requireFields(message, &.{"params"});
            } else {
                try requireFields(message, &.{"id"});
                if (message.object.get("error")) |failure| {
                    try std.testing.expectEqualStrings("auth_invalid_credentials", try string(try field(try field(failure, "data"), "code")));
                } else try requireFields(message, &.{"result"});
            }
            try std.testing.expect(std.mem.findScalar(u8, line, '\r') == null);
            count += 1;
        }
        const expected: usize = switch (category) {
            .blocks => std.meta.tags(BlockKind).len,
            .events => std.meta.tags(EventType).len,
            .interactions => 5,
            .commands => 2 * (std.meta.tags(CommandKind).len + std.meta.tags(CommandSnapshot).len + std.meta.tags(ServiceCommand).len),
            .tui_commands => 4,
            .daemon => 3 + std.meta.tags(DaemonEventType).len,
            .queries => 2 * std.meta.tags(QueryKind).len,
            .errors => 2,
        };
        try std.testing.expectEqual(expected, count);
    }
}

test "protocol fixtures cover every block event interaction command and daemon kind" {
    // Renders and parses every category, including the ~480 KB query fixture.
    try @import("test_tier").requireSlow();
    var blocks = [_]bool{false} ** std.meta.tags(BlockKind).len;
    var events = [_]bool{false} ** std.meta.tags(EventType).len;
    var interactions = [_]bool{false} ** std.meta.tags(InteractionKind).len;
    var commands = [_]bool{false} ** std.meta.tags(CommandKind).len;
    var daemon_events = [_]bool{false} ** std.meta.tags(DaemonEventType).len;
    inline for (comptime std.meta.tags(Category)) |category| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try writeCategory(std.testing.allocator, &out.writer, category, .en);
        var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
        var seq: i64 = 0;
        while (lines.next()) |line| {
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
            defer parsed.deinit();
            const message = parsed.value;
            switch (category) {
                .interactions => {
                    const params = try field(message, "params");
                    try std.testing.expectEqualStrings(session_id, try string(try field(params, "session_id")));
                    if (params.object.get("interaction")) |interaction| {
                        try std.testing.expectEqualStrings("turn", try string(try field(interaction, "scope")));
                        try std.testing.expect(!interaction.object.contains("purpose"));
                        try checkCoverage(InteractionKind, &interactions, try field(interaction, "kind"));
                    } else {
                        try std.testing.expectEqualStrings("_reirin/interaction/changed", try string(try field(message, "method")));
                        for ((try field(params, "interactions")).array.items) |interaction| {
                            try std.testing.expectEqualStrings("app", try string(try field(interaction, "scope")));
                            try std.testing.expect(!interaction.object.contains("turn_id"));
                            const purpose = try string(try field(interaction, "purpose"));
                            if (std.mem.eql(u8, purpose, "mcp_trust") or std.mem.eql(u8, purpose, "restore_confirm") or std.mem.eql(u8, purpose, "mcp_confirm")) continue;
                            try checkCoverage(InteractionKind, &interactions, try field(interaction, "kind"));
                        }
                    }
                },
                .blocks, .events => {
                    try std.testing.expectEqualStrings("_reirin/session/event", try string(try field(message, "method")));
                    const params = try field(message, "params");
                    try std.testing.expectEqualStrings(session_id, try string(try field(params, "session_id")));
                    seq += 1;
                    try std.testing.expectEqual(seq, (try field(params, "seq")).integer);
                    switch (category) {
                        .blocks => {
                            try std.testing.expectEqualStrings("block_added", try string(try field(params, "type")));
                            const block = try field(params, "block");
                            try requireFields(block, &.{ "block_id", "kind", "turn_id", "created_at_ms" });
                            try std.testing.expectEqual(created_at_ms, (try field(block, "created_at_ms")).integer);
                            try checkCoverage(BlockKind, &blocks, try field(block, "kind"));
                            if (std.mem.eql(u8, try string(try field(block, "kind")), "tool")) try std.testing.expect(block.object.get("raw_input") == null);
                            if (std.mem.eql(u8, try string(try field(block, "kind")), "question_resolution")) {
                                try requireFields(block, &.{ "questions", "cancelled" });
                                try std.testing.expect(!(try field(block, "cancelled")).bool);
                                try std.testing.expectEqual(@as(usize, 3), (try field(block, "questions")).array.items.len);
                            }
                            if (std.mem.eql(u8, try string(try field(block, "kind")), "user")) try expectUserCorrectionFixture(block);
                            if (std.mem.eql(u8, try string(try field(block, "kind")), "assistant")) try expectAssistantMarkdownFixture(block);
                        },
                        .events => {
                            const event_type = try field(params, "type");
                            try checkCoverage(EventType, &events, event_type);
                            if (std.mem.eql(u8, try string(event_type), "crew")) try expectCrewFixture(try field(params, "crew"));
                            if (std.mem.eql(u8, try string(event_type), "status")) try expectServicesFixture(try field(try field(params, "status"), "services"));
                            if (std.mem.eql(u8, try string(event_type), "activity")) {
                                const wait = (try field(params, "activity")).array.items[1];
                                try std.testing.expectEqualStrings("child_wait", try string(try field(wait, "kind")));
                                try requireFields(wait, &.{ "id", "title", "target", "elapsed_ms" });
                            }
                            if (std.mem.eql(u8, try string(event_type), "blocks_reset")) {
                                const restored = (try field(params, "blocks")).array.items[2];
                                try std.testing.expectEqualStrings("question_resolution", try string(try field(restored, "kind")));
                                try std.testing.expectEqualStrings("call-question-protocol", try string(try field(restored, "tool_call_id")));
                                try std.testing.expectEqualStrings("ask_user_question", try string(try field(restored, "name")));
                                try std.testing.expect(!(try field(restored, "cancelled")).bool);
                                try std.testing.expect(restored.object.get("raw_input") == null);
                                try std.testing.expect(restored.object.get("raw_result") == null);
                                const plan = (try field(params, "blocks")).array.items[3];
                                try std.testing.expectEqualStrings("notice", try string(try field(plan, "kind")));
                                try std.testing.expectEqualStrings("plan_report", try string(try field(plan, "code")));
                                try std.testing.expect(std.mem.startsWith(u8, try string(try field(plan, "text")), "```mermaid\nflowchart "));
                            }
                        },
                        else => unreachable,
                    }
                },
                .commands => {
                    const result = message.object.get("result") orelse continue;
                    const id = (try field(message, "id")).integer;
                    if (id == service_command_first_id + @as(i64, @intFromEnum(ServiceCommand.review))) {
                        try std.testing.expectEqualStrings("none", try string(try field(result, "kind")));
                    } else if (id >= service_command_first_id) {
                        try std.testing.expectEqualStrings("text", try string(try field(result, "kind")));
                        try std.testing.expect((try string(try field(result, "text"))).len != 0);
                    } else if (id >= 105) {
                        try std.testing.expectEqualStrings("snapshot", try string(try field(result, "kind")));
                        const snapshot_kind = try string(try field(result, "snapshot_type"));
                        if (std.mem.eql(u8, snapshot_kind, "trace")) {
                            try expectTraceFixture(result);
                        } else try std.testing.expectEqualStrings(snapshot_kind, try string(try field(try field(result, "snapshot"), "kind")));
                    } else try checkCoverage(CommandKind, &commands, try field(result, "kind"));
                },
                .tui_commands => {
                    const result = message.object.get("result") orelse continue;
                    try std.testing.expectEqualStrings("open", try string(try field(result, "kind")));
                    try std.testing.expectEqualStrings("usage", try string(try field(result, "open")));
                    try std.testing.expectEqual(@as(usize, 2), result.object.count());
                },
                .daemon => {
                    const method = message.object.get("method") orelse continue;
                    if (!std.mem.eql(u8, try string(method), "_reirin/daemon/event")) continue;
                    const params = try field(message, "params");
                    seq += 1;
                    try std.testing.expectEqual(seq, (try field(params, "seq")).integer);
                    try checkCoverage(DaemonEventType, &daemon_events, try field(params, "type"));
                },
                .queries, .errors => {},
            }
        }
    }
    try expectCovered(&blocks);
    try expectCovered(&events);
    try expectCovered(&interactions);
    try expectCovered(&commands);
    try expectCovered(&daemon_events);
}

fn expectUserCorrectionFixture(block: std.json.Value) !void {
    const correction = try field(block, "correction");
    try std.testing.expectEqualStrings("Review teh protocol and explain the transport diagram.", try string(try field(correction, "original")));
    const edits = (try field(correction, "edits")).array.items;
    try std.testing.expectEqual(@as(usize, 1), edits.len);
    try std.testing.expectEqualStrings("teh", try string(try field(edits[0], "from")));
    try std.testing.expectEqualStrings("the", try string(try field(edits[0], "to")));
    try std.testing.expectEqualStrings("Review the protocol and explain the transport diagram.", try string(try field(block, "text")));
    const images = (try field(block, "images")).array.items;
    try std.testing.expectEqual(@as(i64, 1), (try field(images[0], "image_id")).integer);
}

fn expectAssistantMarkdownFixture(block: std.json.Value) !void {
    const text = try string(try field(block, "text"));
    try std.testing.expect(std.mem.startsWith(u8, text, "## Protocol review\n\nThe desktop uses **JSON-RPC 2.0** over a local socket.\n\n连接已建立。"));
    try std.testing.expect(std.mem.find(u8, text, "```zig\nconst protocol_version: u32 = 1;") != null);
    try std.testing.expect(std.mem.find(u8, text, "pub fn supports_replay(version: u32) bool {") != null);
    try std.testing.expect(std.mem.find(u8, text, "| Message | Role | Replay |\n| --- | --- | --- |\n| User prompt | Input | Preserved |\n| Tool result | Evidence | Preserved |\n| Assistant reply | Output | Preserved |") != null);
    try std.testing.expect(std.mem.find(u8, text, "```mermaid\nflowchart LR\n    Client[Desktop client] -->|JSON-RPC| Daemon[Local daemon]\n    Daemon --> Session[Session state]\n```") != null);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, text, "```"));
}

fn expectCrewFixture(crew: std.json.Value) !void {
    try requireFields(crew, &.{ "kind", "workspace_root", "level", "xp", "level_xp", "next_level_xp", "counters", "streak", "achievements", "recent_awards", "sampled_at_ms", "employees", "hidden_employees", "facilities", "mission", "services", "awaiting_user", "cemetery", "achievement_catalog" });
    try std.testing.expectEqualStrings("crew", try string(try field(crew, "kind")));
    try std.testing.expectEqual(created_at_ms + 5200, (try field(crew, "sampled_at_ms")).integer);
    try std.testing.expectEqual(@as(i64, 72), (try field(crew, "xp")).integer);
    const employees = (try field(crew, "employees")).array.items;
    try std.testing.expectEqual(@as(usize, 3), employees.len);
    for (employees) |employee| try requireFields(employee, &.{ "id", "name", "kind", "state", "facility", "tool", "task", "activity", "latest", "started_ms", "ended_ms", "steps", "failed_steps", "tokens" });
    try std.testing.expectEqualStrings("main", try string(try field(employees[0], "id")));
    try std.testing.expectEqualStrings("tool", try string(try field(employees[0], "state")));
    try std.testing.expectEqualStrings("library", try string(try field(employees[0], "facility")));
    try std.testing.expectEqual(@as(i64, 2), (try field(crew, "hidden_employees")).integer);
    const facilities = (try field(crew, "facilities")).array.items;
    try std.testing.expectEqual(std.meta.tags(crew_model.Room).len, facilities.len);
    for (facilities) |facility| {
        try requireFields(facility, &.{ "id", "occupants", "working" });
        if (std.mem.eql(u8, try string(try field(facility, "id")), "library")) {
            try std.testing.expect((try field(facility, "working")).bool);
            try std.testing.expectEqualStrings("main", try string((try field(facility, "occupants")).array.items[0]));
        }
    }
    const mission = try field(crew, "mission");
    try requireFields(mission, &.{ "active", "goal", "stages", "started_ms", "xp", "tool_calls", "failed_tools", "tests_fixed", "stages_cleared", "files_committed", "approvals" });
    for ((try field(mission, "stages")).array.items) |stage| try requireFields(stage, &.{ "id", "label", "state" });
    try std.testing.expectEqual(@as(i64, 72), (try field(mission, "xp")).integer);
    try requireFields(try field(crew, "services"), &.{ "turn_running", "planner" });
    try std.testing.expect((try field(crew, "awaiting_user")).bool);
    const cemetery = try field(crew, "cemetery");
    try requireFields(cemetery, &.{ "available", "source_error", "incomplete", "offset", "total", "next_offset", "revision", "records" });
    try std.testing.expect((try field(cemetery, "available")).bool);
    try std.testing.expect(try field(cemetery, "source_error") == .null);
    try std.testing.expect(!(try field(cemetery, "incomplete")).bool);
    try std.testing.expectEqual(@as(i64, 0), (try field(cemetery, "offset")).integer);
    try std.testing.expectEqual(@as(i64, 3), (try field(cemetery, "total")).integer);
    try std.testing.expectEqual(@as(i64, 2), (try field(cemetery, "next_offset")).integer);
    try std.testing.expectEqual(@as(i64, 3), (try field(cemetery, "revision")).integer);
    const records = (try field(cemetery, "records")).array.items;
    try std.testing.expectEqual(@as(usize, 2), records.len);
    for (records) |record| try requireFields(record, &.{ "id", "parent_id", "child_id", "name", "root_turn_id", "work_id", "work_generation", "ended_at_ms", "outcome", "memorial" });
    try std.testing.expectEqualStrings(session_id ++ ":session-protocol-reviewed", try string(try field(records[0], "id")));
    try requireFields(try field(records[0], "memorial"), &.{ "cause", "bio", "last_words" });
    try std.testing.expect(try field(records[1], "ended_at_ms") == .null);
    try std.testing.expect(try field(records[1], "memorial") == .null);
    const catalog = (try field(crew, "achievement_catalog")).array.items;
    try std.testing.expectEqual(crew_rules.achievements.len, catalog.len);
    for (catalog, crew_rules.achievements) |entry, achievement| {
        try requireFields(entry, &.{ "id", "name_id", "condition_id" });
        try std.testing.expectEqualStrings(achievement.key, try string(try field(entry, "id")));
        try std.testing.expectEqualStrings(achievement.name_id, try string(try field(entry, "name_id")));
        try std.testing.expectEqualStrings(achievement.condition_id, try string(try field(entry, "condition_id")));
    }
}

test "protocol query fixtures pair matching request ids and complete result shapes" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeCategory(std.testing.allocator, &out.writer, .queries, .en);
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    inline for (comptime std.meta.tags(QueryKind), 200..) |kind, id| {
        const request = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, lines.next().?, .{});
        defer request.deinit();
        const response = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, lines.next().?, .{});
        defer response.deinit();
        try std.testing.expectEqual(@as(i64, id), (try field(request.value, "id")).integer);
        try std.testing.expectEqual(@as(i64, id), (try field(response.value, "id")).integer);
        try std.testing.expectEqualStrings((comptime querySpec(kind)).method, try string(try field(request.value, "method")));
        try std.testing.expect(try field(request.value, "params") == .object);
        const result = try field(response.value, "result");
        switch (kind) {
            .usage_session, .usage_hours_24, .usage_days_7, .usage_days_30 => {
                const scope = comptime std.meta.stringToEnum(@import("../session/usage_report.zig").Scope, @tagName(kind)["usage_".len..]).?;
                try requireFields(result, &.{ "kind", "schema_version", "period", "snapshot_time_ms", "window_start_ms", "coverage", "completeness", "totals", "models" });
                try std.testing.expectEqualStrings("usage", try string(try field(result, "kind")));
                try std.testing.expectEqualStrings(scope.cliValue() orelse "session", try string(try field(result, "period")));
                const scope_labels = [_][]const u8{ "Session", "24 hours", "7 days", "30 days" };
                try std.testing.expectEqualStrings(scope_labels[@intFromEnum(scope)], try string(try field(result, "scope_label")));
                try std.testing.expectEqualStrings(if (scope == .days_7) "Incomplete" else "Complete", try string(try field(result, "completeness_label")));
                try std.testing.expectEqualStrings(switch (scope) {
                    .days_7 => "Partial window",
                    .days_30 => "Not started",
                    else => "Full window",
                }, try string(try field(try field(result, "coverage"), "status_label")));
                const models = (try field(result, "models")).array.items;
                if (scope == .days_30) {
                    try std.testing.expectEqual(@as(usize, 0), models.len);
                    try std.testing.expect((try field(result, "totals")) == .null);
                } else {
                    try std.testing.expectEqual(@as(usize, 5), models.len);
                    try std.testing.expectEqual(@as(usize, 4), (try field(result, "origins")).array.items.len);
                }
                try std.testing.expect(result.object.get("snapshot") == null);
                if (scope == .session) {
                    try requireFields(try field(result, "session_activity"), &.{ "api_duration_complete", "wall_duration_complete", "code_complete", "api_duration_ms", "wall_duration_ms", "lines_added", "lines_removed" });
                } else try std.testing.expect(result.object.get("session_activity") == null);
            },
            .settings, .settings_profile => {
                try requireFields(result, &.{ "scope", "workspace_root", "rows" });
                const rows = (try field(result, "rows")).array.items;
                if (kind == .settings) try std.testing.expectEqual(@as(usize, 3), rows.len) else try std.testing.expect(rows.len > 10);
                for (rows) |row| {
                    try requireFields(row, &.{ "id", "category", "category_label", "label", "description", "value", "display_value", "enabled", "gated", "unavailable", "parent", "effective", "options" });
                    const row_id = try string(try field(row, "id"));
                    try std.testing.expect(!std.mem.eql(u8, row_id, "supervision"));
                }
            },
            .models => try requireFields(result, &.{ "kind", "count", "shown_count", "more_count", "private_models_hidden", "ids", "models" }),
            .sessions => try requireFields(result, &.{"sessions"}),
            .history_record => {
                try requireFields(try field(request.value, "params"), &.{ "session_id", "text" });
                try std.testing.expectEqual(@as(usize, 0), result.object.count());
            },
            .history => {
                const params = try field(request.value, "params");
                try requireFields(params, &.{ "workspace_root", "limit" });
                const entries = (try field(result, "entries")).array.items;
                try std.testing.expectEqual(@as(usize, 2), entries.len);
                for (entries) |entry| {
                    try requireFields(entry, &.{ "text", "timestamp_ms" });
                    _ = try string(try field(entry, "text"));
                    try std.testing.expect(try field(entry, "timestamp_ms") == .integer);
                }
                try std.testing.expectEqual(@as(i64, created_at_ms), (try field(entries[0], "timestamp_ms")).integer);
                try std.testing.expectEqual(@as(i64, created_at_ms + 5200), (try field(entries[1], "timestamp_ms")).integer);
            },
            .tree => {
                try requireFields(result, &.{ "revision", "selected", "root_checkpoint", "entries", "backups" });
                try std.testing.expect(try field(result, "selected") == .integer);
                for ((try field(result, "entries")).array.items) |entry| try requireFields(entry, &.{ "id", "parent_id", "kind", "timestamp_ms", "text", "label", "checkpoint", "before_checkpoint", "selected" });
            },
            .crew => {
                const params = try field(request.value, "params");
                try requireFields(params, &.{ "workspace_root", "session_id", "cemetery_offset", "cemetery_limit" });
                try std.testing.expectEqualStrings(session_id, try string(try field(params, "session_id")));
                try std.testing.expectEqual(@as(i64, 0), (try field(params, "cemetery_offset")).integer);
                try std.testing.expectEqual(@as(i64, 2), (try field(params, "cemetery_limit")).integer);
                try expectCrewFixture(result);
            },
            .remote => try requireFields(result, &.{ "machines", "signed_in", "remote_access", "access_state" }),
            .file_completion, .command_completion, .skill_completion => {
                for ((try field(result, "items")).array.items) |item| try requireFields(item, &.{ "label", "insert" });
            },
            .commands => {
                for ((try field(result, "commands")).array.items) |command| try requireFields(command, &.{ "name", "aliases", "args", "description", "category" });
            },
            .suggestion => try requireFields(result, &.{"text"}),
            .block_detail => {
                try requireFields(result, &.{ "output", "raw_input" });
                _ = try string(try field(result, "raw_input"));
            },
            .block_detail_blob => {
                inline for (.{ "output", "raw_input", "raw_result" }) |name| {
                    try std.testing.expect(result.object.get(name) == null);
                    const ref = try field(result, name ++ "_blob");
                    try requireFields(ref, &.{ "blob_id", "mime_type", "size" });
                    try std.testing.expect((try field(ref, "size")).integer > block_detail.max_inline_detail_bytes);
                    try std.testing.expectEqualStrings(if (comptime std.mem.eql(u8, name, "raw_input")) "application/json" else "text/plain", try string(try field(ref, "mime_type")));
                    try std.testing.expect(ref.object.get("name") == null);
                }
            },
            .file_review => {
                try requireFields(result, &.{ "lines", "additions", "deletions" });
                const rows = (try field(result, "lines")).array.items;
                try std.testing.expectEqual(@as(usize, 2), rows.len);
                for (rows) |line| try requireFields(line, &.{ "op", "old_line", "new_line", "text", "elision_count" });
                try std.testing.expectEqualStrings("Transport: ACP", try string(try field(rows[0], "text")));
                try std.testing.expectEqualStrings("Transport: JSON-RPC 2.0", try string(try field(rows[1], "text")));
            },
            .file_review_blob => {
                try std.testing.expect(result.object.get("lines") == null);
                const ref = try field(result, "review_blob");
                try std.testing.expectEqualStrings("application/json", try string(try field(ref, "mime_type")));
                try std.testing.expect((try field(ref, "size")).integer > 262_144);
            },
            .file_review_blob_get_first, .file_review_blob_get_last => {
                try requireFields(result, &.{ "data_b64", "eof" });
                const offset: usize = if (kind == .file_review_blob_get_first) 0 else file_review_blob_chunk_bytes;
                const end = @min(offset + file_review_blob_chunk_bytes, file_review_blob_body.len);
                const params = try field(request.value, "params");
                try std.testing.expectEqualStrings("blob-file-review", try string(try field(params, "blob_id")));
                try std.testing.expectEqual(@as(i64, @intCast(offset)), (try field(params, "offset")).integer);
                try std.testing.expectEqual(@as(i64, file_review_blob_chunk_bytes), (try field(params, "length")).integer);
                try std.testing.expectEqual(kind == .file_review_blob_get_last, (try field(result, "eof")).bool);
                const encoded = try string(try field(result, "data_b64"));
                const decoded = try std.testing.allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
                defer std.testing.allocator.free(decoded);
                try std.base64.standard.Decoder.decode(decoded, encoded);
                try std.testing.expectEqualStrings(file_review_blob_body[offset..end], decoded);
            },
            .blob_get => {
                try requireFields(result, &.{ "data_b64", "eof" });
                try std.testing.expect((try field(result, "eof")).bool);
                const params = try field(request.value, "params");
                try std.testing.expectEqualStrings("blob-transport-diagram", try string(try field(params, "blob_id")));
                try std.testing.expectEqual(@as(i64, 0), (try field(params, "offset")).integer);
                const encoded = try string(try field(result, "data_b64"));
                const decoded = try std.testing.allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
                defer std.testing.allocator.free(decoded);
                try std.base64.standard.Decoder.decode(decoded, encoded);
                try std.testing.expectEqual(diagram_png_size, decoded.len);
                try std.testing.expectEqual(@as(i64, @intCast(decoded.len)), (try field(params, "length")).integer);
                try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\n", decoded[0..8]);
                try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, decoded[16..20], .big));
                try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, decoded[20..24], .big));
            },
            .trace_blob_get => {
                try requireFields(result, &.{ "data_b64", "eof" });
                try std.testing.expect((try field(result, "eof")).bool);
                const params = try field(request.value, "params");
                try std.testing.expectEqualStrings(trace_blob_id, try string(try field(params, "blob_id")));
                try std.testing.expectEqual(@as(i64, 0), (try field(params, "offset")).integer);
                try std.testing.expectEqual(@as(i64, trace_markdown.len), (try field(params, "length")).integer);
                const encoded = try string(try field(result, "data_b64"));
                const decoded = try std.testing.allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
                defer std.testing.allocator.free(decoded);
                try std.base64.standard.Decoder.decode(decoded, encoded);
                try std.testing.expectEqualStrings(trace_markdown, decoded);
            },
            .attach, .attach_remembered, .attach_last, .attach_acknowledged => {
                try std.testing.expectEqualStrings(session_id, try string(try field(result, "session_id")));
                try expectCrewFixture(try field(result, "crew"));
                try std.testing.expect(result.object.get("seq") == null);
                try std.testing.expect(result.object.get("replay_from") == null);
                const snapshot = try field(result, "snapshot");
                try std.testing.expectEqual(@as(i64, std.meta.tags(EventType).len), (try field(snapshot, "seq")).integer);
                try requireFields(snapshot, &.{ "session", "seq", "blocks", "draft", "interactions", "status", "progress", "activity", "children", "background", "usage", "config", "crew" });
                try expectCrewFixture(try field(snapshot, "crew"));
                const config = try field(snapshot, "config");
                try std.testing.expectEqualStrings(if (kind == .attach_acknowledged) "full-access" else "ask", try string(try field(config, "permission_mode")));
                try std.testing.expectEqual(kind == .attach_acknowledged, (try field(config, "full_access_acknowledged")).bool);
                const notifications = try field(config, "notifications");
                inline for (.{ "turn_end", "attention_required", "max" }) |name| try std.testing.expect(!(try field(notifications, name)).bool);
                try std.testing.expectEqual(std.meta.tags(BlockKind).len, (try field(snapshot, "blocks")).array.items.len);
                try std.testing.expectEqual(@as(usize, 1), (try field(snapshot, "interactions")).array.items.len);
                for ((try field(snapshot, "blocks")).array.items) |block| {
                    if (std.mem.eql(u8, try string(try field(block, "kind")), "user")) {
                        for ((try field(block, "images")).array.items) |image| try std.testing.expectEqual(@as(i64, diagram_png_size), (try field(image, "size")).integer);
                        try expectUserCorrectionFixture(block);
                    }
                    if (std.mem.eql(u8, try string(try field(block, "kind")), "assistant")) try expectAssistantMarkdownFixture(block);
                    if (std.mem.eql(u8, try string(try field(block, "kind")), "tool")) try std.testing.expect(block.object.get("raw_input") == null);
                }
                for ((try field(try field(snapshot, "draft"), "attachments")).array.items) |image| try std.testing.expectEqual(@as(i64, diagram_png_size), (try field(image, "size")).integer);
                const draft = try std.json.parseFromValue(drafts.Draft, std.testing.allocator, try field(snapshot, "draft"), .{});
                defer draft.deinit();
                try drafts.validateAttachmentSpans(draft.value.text, draft.value.attachments);
                try std.testing.expectEqual(drafts.AttachmentSpan{ .start = draft_text.len - "[Image #1]".len, .end = draft_text.len }, draft.value.attachments[0].span.?);
                try std.testing.expectEqualStrings("protocol-review", draft.value.skill_paths.?[0].name);
                try std.testing.expectEqualStrings("/home/alex/projects/reirin/.reirin/skills/protocol-review/SKILL.md", draft.value.skill_paths.?[0].path);
                const token = draft.value.skill_tokens.?[0];
                try std.testing.expectEqualStrings("$protocol-review", draft.value.text[token.start..token.end]);
                try std.testing.expectEqualStrings("protocol-review", token.name);
                try std.testing.expectEqualStrings("/home/alex/projects/reirin/.reirin/skills/protocol-review/SKILL.md", token.path);
                try std.testing.expectEqual(@as(?@import("../skills/skill_contract.zig").SkillSource, .workspace_reirin), token.display_source);
                try std.testing.expect(token.owns_trailing_separator);
            },
            .attach_replay => {
                try std.testing.expectEqualStrings(session_id, try string(try field(result, "session_id")));
                const params = try field(request.value, "params");
                try std.testing.expectEqualStrings(session_id, try string(try field(params, "session_id")));
                const since_seq = (try field(params, "since_seq")).integer;
                try std.testing.expectEqual(@as(i64, std.meta.tags(EventType).len - 1), since_seq);
                try std.testing.expectEqual(since_seq + 1, (try field(result, "replay_from")).integer);
                try expectCrewFixture(try field(result, "crew"));
                try std.testing.expect(result.object.get("snapshot") == null);
                try std.testing.expect(result.object.get("seq") == null);
            },
            .detach => try std.testing.expectEqual(@as(usize, 0), result.object.count()),
            .turn_cancel, .turn_retract, .turn_retract_empty => {
                try requireFields(result, &.{ "restored_draft", "restored" });
                const originals = (try field(result, "restored")).array.items;
                try std.testing.expectEqual(@as(usize, if (kind == .turn_retract_empty) 0 else 1), originals.len);
                if (kind == .turn_retract_empty) {
                    try std.testing.expect(try field(result, "restored_draft") == .null);
                } else {
                    try requireFields(try field(result, "restored_draft"), &.{ "revision", "text", "attachments", "skills" });
                    try requireFields(originals[0], &.{ "text", "attachments", "skills" });
                }
            },
            .detach_handoff => try std.testing.expectEqualStrings(session_id, try string(try field(result, "resume_session_id"))),
            .detach_pristine => try std.testing.expect(try field(result, "resume_session_id") == .null),
            .acknowledge_full_access, .acknowledge_full_access_failure => {
                const params = try field(request.value, "params");
                try std.testing.expectEqual(@as(usize, 0), params.object.count());
                const acknowledged = (try field(result, "acknowledged")).bool;
                try std.testing.expectEqual(kind == .acknowledge_full_access, acknowledged);
                if (acknowledged) {
                    try std.testing.expect(result.object.get("message") == null);
                } else {
                    try std.testing.expect(std.mem.find(u8, try string(try field(result, "message")), "AccessDenied") != null);
                }
            },
            .child_snapshot => {
                try requireFields(result, &.{ "session", "seq", "blocks", "draft", "interactions", "status", "progress", "activity", "children", "background", "usage", "config", "crew" });
                try std.testing.expect(result.object.get("snapshot") == null);
                try std.testing.expectEqualStrings("session-protocol-reviewer", try string(try field(try field(result, "session"), "session_id")));
                inline for (.{ "interactions", "children", "background" }) |name| try std.testing.expectEqual(@as(usize, 0), (try field(result, name)).array.items.len);
                try std.testing.expectEqual(@as(i64, 0), (try field(try field(result, "draft"), "revision")).integer);
                try std.testing.expectEqualStrings("", try string(try field(try field(result, "draft"), "text")));
                try std.testing.expect(!(try field(try field(result, "config"), "full_access_acknowledged")).bool);
                try std.testing.expectEqual(std.meta.tags(BlockKind).len, (try field(result, "blocks")).array.items.len);
            },
            .attach_blob, .child_snapshot_blob => {
                try requireFields(result, &.{ "snapshot_blob", "snapshot_seq" });
                try std.testing.expect(result.object.get("snapshot") == null);
                try std.testing.expect(result.object.get("session") == null);
                try std.testing.expectEqual(@as(i64, std.meta.tags(EventType).len), (try field(result, "snapshot_seq")).integer);
                const ref = try field(result, "snapshot_blob");
                try requireFields(ref, &.{ "blob_id", "mime_type", "size", "name" });
                try std.testing.expectEqualStrings("application/json", try string(try field(ref, "mime_type")));
                try std.testing.expect((try field(ref, "size")).integer > snapshot_transport.max_inline_snapshot_bytes);
                if (kind == .attach_blob) {
                    try std.testing.expectEqualStrings(session_id, try string(try field(result, "session_id")));
                    try expectCrewFixture(try field(result, "crew"));
                } else {
                    try std.testing.expectEqualStrings("session-protocol-reviewer", try string(try field(result, "child_session_id")));
                }
            },
            .background_snapshot, .background_snapshot_blob, .background_unsubscribe => {
                const params = try field(request.value, "params");
                try requireFields(params, &.{ "session_id", "turn_id" });
                try std.testing.expectEqual(@as(usize, 2), params.object.count());
                try std.testing.expectEqualStrings(session_id, try string(try field(params, "session_id")));
                try std.testing.expectEqual(@as(i64, background_turn_id), (try field(params, "turn_id")).integer);
                if (kind == .background_unsubscribe) {
                    try std.testing.expectEqual(@as(usize, 0), result.object.count());
                } else {
                    try std.testing.expectEqual(@as(usize, 3), result.object.count());
                    try std.testing.expectEqual(@as(i64, background_turn_id), (try field(result, "turn_id")).integer);
                    if (kind == .background_snapshot) {
                        try requireFields(result, &.{ "turn_id", "seq", "blocks" });
                        try std.testing.expectEqual(@as(i64, std.meta.tags(EventType).len), (try field(result, "seq")).integer);
                        const blocks = (try field(result, "blocks")).array.items;
                        try std.testing.expectEqual(std.meta.tags(BlockKind).len, blocks.len);
                        for (blocks) |block| try std.testing.expectEqualStrings(std.fmt.comptimePrint("{d}", .{background_turn_id}), try string(try field(block, "turn_id")));
                    } else {
                        try requireFields(result, &.{ "turn_id", "snapshot_seq", "snapshot_blob" });
                        try std.testing.expectEqual(@as(i64, std.meta.tags(EventType).len), (try field(result, "snapshot_seq")).integer);
                        const ref = try field(result, "snapshot_blob");
                        try requireFields(ref, &.{ "blob_id", "mime_type", "size", "name" });
                        try std.testing.expectEqualStrings("blob-background-snapshot", try string(try field(ref, "blob_id")));
                        try std.testing.expectEqualStrings("application/json", try string(try field(ref, "mime_type")));
                        try std.testing.expectEqual(@as(i64, snapshot_transport.max_inline_snapshot_bytes + 1), (try field(ref, "size")).integer);
                    }
                }
            },
            .mcp_servers => {
                try requireFields(result, &.{ "revision", "servers", "configuration_issues" });
                for ((try field(result, "servers")).array.items) |server| try requireFields(server, &.{ "name", "identity", "source", "scope", "workspace_admission", "required", "transport", "protocol_version", "connection", "reloading", "authentication", "counts", "failure" });
            },
            .mcp_tools => try requireFields(result, &.{"tools"}),
            .mcp_resources => try requireFields(result, &.{ "resources", "templates" }),
            .mcp_prompts => try requireFields(result, &.{"prompts"}),
            .mcp_tools_preview, .mcp_resources_preview, .mcp_prompts_preview => try requireFields(result, &.{ "display", "insert" }),
            .mcp_resources_complete, .mcp_prompts_complete => try requireFields(result, &.{"values"}),
            .mcp_action, .mcp_confirm, .mcp_action_add_env => try requireFields(result, &.{ "feedback", "failed", "revision", "servers", "configuration_issues" }),
            .mcp_action_interaction => {
                try std.testing.expectEqualStrings("interaction", try string(try field(result, "kind")));
                try requireFields(result, &.{"interaction_id"});
            },
            .skills => try requireFields(result, &.{"skills"}),
            .providers => for ((try field(result, "providers")).array.items) |provider| try requireFields(provider, &.{ "id", "protocol", "base_url", "auth", "credential" }),
            .provider_add_rejected => {
                try std.testing.expect(!(try field(result, "added")).bool);
                try requireFields(try field(result, "errors"), &.{ "name", "base_url", "api_key" });
            },
            .provider_use, .services_run => try requireFields(result, &.{ "kind", "text" }),
            .auth_login => {
                try std.testing.expect((try field(result, "signed_in")).bool);
                try std.testing.expectEqualStrings("demo", try string(try field(result, "account")));
            },
            .auth_status => try requireFields(result, &.{ "signed_in", "account", "gateway_url" }),
            .auth_logout => try std.testing.expectEqual(@as(usize, 0), result.object.count()),
            .update_respond => try requireFields(result, &.{ "current_version", "state" }),
            .workspace_folders => try requireFields(result, &.{ "kind", "primary_directory", "additional_directories" }),
            .sessions_all, .sessions_search => try requireFields(result, &.{"sessions"}),
            .daemon_status, .daemon_status_unavailable => {
                try requireFields(result, &.{ "version", "pid", "started_at_ms", "connections", "sessions_open", "turns_running", "interactions_pending", "remote", "autostart" });
                const remote = try field(result, "remote");
                try std.testing.expect(try field(remote, "connections") == .integer);
                try std.testing.expect(try field(remote, "online") == .bool);
                if (kind == .daemon_status_unavailable) {
                    try std.testing.expectEqualStrings("durable_path_unsafe", try string(try field(remote, "unavailable")));
                    try std.testing.expectEqualStrings("durable_path_unsafe", try string(try field(result, "autostart_unavailable")));
                } else {
                    try std.testing.expect(remote.object.get("unavailable") == null);
                    try std.testing.expect(result.object.get("autostart_unavailable") == null);
                }
            },
            .visual_dispatch => try requireFields(result, &.{ "visual_id", "state_rev" }),
            .visual_query => try requireFields(result, &.{ "visual_id", "source", "total", "offset", "limit", "rows" }),
            .visual_raster => try requireFields(result, &.{ "visual_id", "node_id", "width_px", "height_px", "encoding" }),
        }
    }
    try std.testing.expect(lines.next() == null);
}

test "protocol command fixtures pair execute requests with unchanged outcomes" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeCategory(std.testing.allocator, &out.writer, .commands, .en);
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    inline for (comptime [_][]const u8{ "/version", "/workspace list", "/model", "/login", "/quit", "/usage", "/status", "/permissions", "/permissions", "/trace", "/cost" }, 100..) |command, id| {
        const request = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, lines.next().?, .{});
        defer request.deinit();
        const response = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, lines.next().?, .{});
        defer response.deinit();
        try std.testing.expectEqual(@as(i64, id), (try field(request.value, "id")).integer);
        try std.testing.expectEqual(@as(i64, id), (try field(response.value, "id")).integer);
        try std.testing.expectEqualStrings("_reirin/command/execute", try string(try field(request.value, "method")));
        const params = try field(request.value, "params");
        try std.testing.expectEqualStrings(session_id, try string(try field(params, "session_id")));
        try std.testing.expectEqualStrings(command, try string(try field(params, "line")));
        _ = try field(response.value, "result");
    }
    inline for (comptime std.meta.tags(ServiceCommand), service_command_first_id..) |command, id| {
        const request = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, lines.next().?, .{});
        defer request.deinit();
        const response = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, lines.next().?, .{});
        defer response.deinit();
        try std.testing.expectEqual(@as(i64, id), (try field(request.value, "id")).integer);
        try std.testing.expectEqual(@as(i64, id), (try field(response.value, "id")).integer);
        try std.testing.expectEqualStrings(comptime serviceCommandLine(command), try string(try field(try field(request.value, "params"), "line")));
        const result = try field(response.value, "result");
        try std.testing.expectEqualStrings(if (command == .review) "none" else "text", try string(try field(result, "kind")));
        try std.testing.expectEqual(@as(usize, if (command == .review) 1 else 2), result.object.count());
    }
    try std.testing.expect(lines.next() == null);
}

test "protocol command fixtures show localized prose and keep wire identifiers" {
    const alloc = std.testing.allocator;
    for ([_]struct { locale: i18n.Locale, auth: []const u8, permission: []const u8, usage: []const u8, workspace: []const u8 }{
        .{ .locale = .zh, .auth = "已配置的提供商", .permission = "询问", .usage = "用量（会话）", .workspace = "附加目录" },
        .{ .locale = .ja, .auth = "設定済みプロバイダー", .permission = "確認", .usage = "使用量（セッション）", .workspace = "追加ディレクトリ" },
    }) |case| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeCategory(alloc, &out.writer, .commands, case.locale);
        var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
        var checked: usize = 0;
        while (lines.next()) |line| {
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
            defer parsed.deinit();
            const result = parsed.value.object.get("result") orelse continue;
            const id = (try field(parsed.value, "id")).integer;
            switch (id) {
                101, 105, 106, 110 => {},
                else => continue,
            }
            const body = try string(try field(result, "text"));
            const snapshot = try field(result, "snapshot");
            switch (id) {
                101 => {
                    try std.testing.expect(std.mem.find(u8, body, case.workspace) != null);
                    try std.testing.expectEqualStrings("list", try string(try field(snapshot, "action")));
                },
                105, 110 => {
                    try std.testing.expect(std.mem.find(u8, body, case.usage) != null);
                    try std.testing.expectEqualStrings("session", try string(try field(snapshot, "period")));
                },
                106 => {
                    try std.testing.expect(std.mem.find(u8, body, case.auth) != null);
                    try std.testing.expect(std.mem.find(u8, body, case.permission) != null);
                    try std.testing.expectEqualStrings("ask", try string(try field(snapshot, "permission_mode")));
                },
                else => unreachable,
            }
            checked += 1;
        }
        try std.testing.expectEqual(@as(usize, 4), checked);
    }
}

fn expectCleanLabel(value: std.json.Value) !void {
    const text = try string(value);
    try std.testing.expect(std.mem.findAny(u8, text, "\r\n\t") == null);
    try std.testing.expectEqualStrings(std.mem.trim(u8, text, " "), text);
}

fn expectServicesFixture(services: std.json.Value) !void {
    // Wire order of transcript.zig ServiceKind; the generator stays free of the runtime graph.
    const kinds = [_][]const u8{ "review", "plan", "comic", "retro" };
    const items = services.array.items;
    try std.testing.expectEqual(kinds.len, items.len);
    for (items, kinds) |item, kind| {
        try std.testing.expectEqualStrings(kind, try string(try field(item, "kind")));
        try std.testing.expect((try field(item, "elapsed_ms")).integer >= 0);
    }
}

fn expectInteractionLocale(interaction: std.json.Value, locale: i18n.Locale) !void {
    const kind = std.meta.stringToEnum(InteractionKind, try string(try field(interaction, "kind"))) orelse return error.UnknownFixtureKind;
    switch (kind) {
        .permission => {
            try std.testing.expectEqualStrings(i18n.ui_approval.text(locale, .question_write_file), try string(try field(interaction, "title")));
            const action = try field(interaction, "action");
            try std.testing.expectEqualStrings("edit", try string(try field(action, "tool")));
            try std.testing.expectEqualStrings("edit_file docs/transport.md", try string(try field(action, "summary")));
            const permission_presentation = try field(interaction, "presentation");
            try requireFields(permission_presentation, &.{ "version", "label", "root_request", "file", "amendment_allowed", "confirmation_only" });
            try std.testing.expectEqual(@as(i64, 1), (try field(permission_presentation, "version")).integer);
            try std.testing.expectEqual(@as(i64, 1), (try field(permission_presentation, "request_id")).integer);
            try std.testing.expectEqualStrings("edit_file docs/transport.md", try string(try field(permission_presentation, "label")));
            try std.testing.expectEqualStrings("Update the transport guide to describe JSON-RPC 2.0", try string(try field(permission_presentation, "root_request")));
            try std.testing.expect((try field(permission_presentation, "amendment_allowed")).bool);
            try std.testing.expect(!(try field(permission_presentation, "confirmation_only")).bool);
            const file = try field(permission_presentation, "file");
            try std.testing.expectEqualStrings("edit", try string(try field(file, "kind")));
            try std.testing.expectEqualStrings("mutation", try string(try field(file, "intent")));
            try std.testing.expectEqual(@as(i64, 2), (try field(file, "row_count")).integer);
            try requireFields(try field(file, "preview"), &.{ "path", "path_basename_start", "path_source_truncated", "lines", "additions", "deletions", "truncated" });
            try std.testing.expectEqualStrings("workspace_files", try string(try field(try field(file, "scope"), "kind")));
            const choices = (try field(interaction, "choices")).array.items;
            const labels = [_][]const u8{ i18n.acp.text(locale, .allow_once), i18n.acp.text(locale, .allow_session), i18n.acp.text(locale, .reject) };
            const scopes = [_][]const u8{ "once", "always", "deny" };
            try std.testing.expectEqual(labels.len, choices.len);
            for (choices, labels, scopes) |choice, label, scope| {
                try expectCleanLabel(try field(choice, "label"));
                try std.testing.expectEqualStrings(label, try string(try field(choice, "label")));
                try std.testing.expectEqualStrings(scope, try string(try field(choice, "scope")));
            }
        },
        .question => {
            try std.testing.expectEqualStrings(gateway_login_messages.text(locale, .login_title), try string(try field(interaction, "title")));
            const question = (try field(interaction, "questions")).array.items[0];
            const options = (try field(question, "options")).array.items;
            try std.testing.expectEqualStrings(gateway_login_messages.text(locale, .log_in), try string(try field(options[0], "label")));
            try std.testing.expectEqualStrings(gateway_login_messages.text(locale, .register), try string(try field(options[1], "label")));
            try std.testing.expectEqualStrings(gateway_login_messages.text(locale, .choose_prompt), try string(try field(question, "prompt")));
            try expectCleanLabel(try field(question, "prompt"));
            try std.testing.expect(std.mem.find(u8, try string(try field(interaction, "description")), "https://gateway.example.com") != null);
        },
        .secret => {
            try std.testing.expectEqualStrings(gateway_login_messages.text(locale, .login_title), try string(try field(interaction, "title")));
            try std.testing.expectEqualStrings(switch (locale) {
                .en => "Password",
                .zh => "密码",
                .ja => "パスワード",
            }, try string(try field(interaction, "field_label")));
            try std.testing.expectEqualStrings(gateway_login_messages.text(locale, .password_question), try string(try field(interaction, "prompt")));
            try expectCleanLabel(try field(interaction, "field_label"));
            try std.testing.expect(std.mem.find(u8, try string(try field(interaction, "description")), "https://gateway.example.com") != null);
        },
        .confirm => try std.testing.expectEqualStrings(i18n.app_commands.text(locale, .permission_revoke), try string(try field(interaction, "confirm_label"))),
        .form => {
            try std.testing.expectEqualStrings(app_settings_messages.text(locale, .provider_title), try string(try field(interaction, "title")));
            try std.testing.expectEqualStrings(app_settings_messages.text(locale, .provider_name_description), try string(try field(interaction, "description")));
            try std.testing.expectEqualStrings(i18n.mcp.text(locale, .submit), try string(try field(interaction, "submit_label")));
            const fields = (try field(interaction, "fields")).array.items;
            for (fields) |entry| try expectCleanLabel(try field(entry, "label"));
            try std.testing.expectEqualStrings(app_settings_messages.text(locale, .provider_name), try string(try field(fields[0], "label")));
            const options = (try field(fields[1], "options")).array.items;
            try std.testing.expectEqualStrings(app_settings_messages.text(locale, .back), try string(try field(options[1], "label")));
        },
        .choice => {
            try std.testing.expectEqualStrings(app_settings_messages.text(locale, .provider_title), try string(try field(interaction, "title")));
            try std.testing.expectEqualStrings(app_settings_messages.text(locale, .provider_confirm), try string(try field(interaction, "prompt")));
            const options = (try field(interaction, "options")).array.items;
            try expectCleanLabel(try field(interaction, "prompt"));
            for (options) |option| try expectCleanLabel(try field(option, "label"));
            try std.testing.expectEqualStrings(app_settings_messages.text(locale, .save_provider), try string(try field(options[0], "label")));
            try std.testing.expectEqualStrings(app_settings_messages.text(locale, .cancel), try string(try field(options[2], "label")));
            const review_rows = (try field(interaction, "review_rows")).array.items;
            try std.testing.expectEqual(@as(usize, 5), review_rows.len);
            try std.testing.expectEqualStrings(app_settings_messages.text(locale, .confirm_base_url), try string(try field(review_rows[2], "label")));
            try std.testing.expectEqualStrings("https://api.anthropic.com", try string(try field(review_rows[2], "value")));
        },
        .elicitation => try std.testing.expectEqualStrings("Select the documentation destination", try string(try field(interaction, "title"))),
        .visual => try std.testing.expectEqualStrings("Review transport configuration", try string(try field(interaction, "title"))),
    }
}

test "protocol locale fixtures use host catalogs without semantic metadata or identity drift" {
    // Renders and parses every category, including the ~480 KB query fixture
    // with its frame-crossing blob line, once per locale plus the English reference.
    try @import("test_tier").requireSlow();
    const allocator = std.testing.allocator;
    inline for (comptime std.meta.tags(Category)) |category| {
        var english: std.Io.Writer.Allocating = .init(allocator);
        defer english.deinit();
        try writeCategory(allocator, &english.writer, category, .en);
        inline for (comptime [_]i18n.Locale{ .en, .zh, .ja }) |locale| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try writeCategory(allocator, &out.writer, category, locale);
            try std.testing.expect(std.mem.find(u8, out.written(), "_reirin_localized") == null);
            var reference = std.mem.tokenizeScalar(u8, english.written(), '\n');
            var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
            while (lines.next()) |line| {
                const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
                defer parsed.deinit();
                const expected = try std.json.parseFromSlice(std.json.Value, allocator, reference.next().?, .{});
                defer expected.deinit();
                const message = parsed.value;
                if (expected.value.object.get("id")) |id| try std.testing.expectEqual(id.integer, (try field(message, "id")).integer);
                if (expected.value.object.get("method")) |method| try std.testing.expectEqualStrings(method.string, try string(try field(message, "method")));
                if (message.object.get("params")) |params| {
                    if (params.object.get("seq")) |seq| try std.testing.expectEqual((try field(try field(expected.value, "params"), "seq")).integer, seq.integer);
                    if (params.object.get("interaction")) |interaction| try expectInteractionLocale(interaction, locale);
                    if (params.object.get("config")) |config| {
                        try std.testing.expectEqualStrings("full-access", try string(try field(config, "permission_mode")));
                        try std.testing.expect(!(try field(config, "full_access_acknowledged")).bool);
                        const notifications = try field(config, "notifications");
                        inline for (.{ "turn_end", "attention_required", "max" }) |name| try std.testing.expect(!(try field(notifications, name)).bool);
                    }
                    if (params.object.get("_meta")) |meta| try std.testing.expectEqualStrings(@tagName(locale), try string(try field(try field(meta, "reirin"), "locale")));
                }
                if (message.object.get("result")) |result| {
                    if (result.object.get("_meta")) |meta| try std.testing.expectEqualStrings(@tagName(locale), try string(try field(try field(meta, "reirin"), "locale")));
                    if (result.object.get("snapshot")) |snapshot| {
                        if (snapshot.object.get("interactions")) |interactions| for (interactions.array.items) |interaction| try expectInteractionLocale(interaction, locale);
                        if (snapshot.object.get("full_access_acknowledged")) |acknowledged| try std.testing.expectEqual((try field(message, "id")).integer == 108, acknowledged.bool);
                    }
                    if (result.object.get("scope") != null) {
                        if (result.object.get("rows")) |rows| {
                            const scope = try string(try field(result, "scope"));
                            const row_id, const label, const category_label = if (std.mem.eql(u8, scope, "project"))
                                .{ "max_agent_steps", i18n.config.text(locale, .max_agent_steps_label), i18n.settings.text(locale, .category_project) }
                            else if (std.mem.eql(u8, scope, "profile"))
                                .{ "animations", i18n.config.text(locale, .animations_label), i18n.settings.text(locale, .category_interface) }
                            else
                                return error.UnexpectedSettingsScope;
                            const row = for (rows.array.items) |item| {
                                if (std.mem.eql(u8, try string(try field(item, "id")), row_id)) break item;
                            } else return error.SettingRowMissing;
                            try std.testing.expectEqualStrings(label, try string(try field(row, "label")));
                            try std.testing.expectEqualStrings(category_label, try string(try field(row, "category_label")));
                        }
                    }
                    if (result.object.get("commands")) |items| try std.testing.expectEqualStrings(i18n.commands.text(locale, .slash_help), try string(try field(items.array.items[0], "description")));
                    if (result.object.get("acknowledged")) |acknowledged| {
                        if (acknowledged.bool) {
                            try std.testing.expect(result.object.get("message") == null);
                        } else {
                            const text = localized.format(.app_commands, "settings_not_saved", &.{ .{ .text = localized.text(.app_commands, "process_only") }, .{ .string = "AccessDenied" } });
                            const rendered = try text.render(allocator, locale);
                            defer allocator.free(rendered);
                            try std.testing.expectEqualStrings(rendered, try string(try field(result, "message")));
                        }
                    }
                }
            }
            try std.testing.expect(reference.next() == null);
        }
    }
}

fn expectTraceFixture(result: std.json.Value) !void {
    const snapshot = try field(result, "snapshot");
    try requireFields(snapshot, &.{ "blob_id", "mime_type", "size", "name" });
    try std.testing.expectEqual(@as(usize, 4), snapshot.object.count());
    try std.testing.expectEqualStrings(trace_blob_id, try string(try field(snapshot, "blob_id")));
    try std.testing.expectEqualStrings("text/markdown", try string(try field(snapshot, "mime_type")));
    try std.testing.expectEqual(@as(i64, trace_markdown.len), (try field(snapshot, "size")).integer);
    try std.testing.expectEqualStrings(trace_blob_name, try string(try field(snapshot, "name")));
    _ = try string(try field(result, "text"));
}

test "protocol trace fixtures retain direct BlobRef and localized saved notice" {
    const alloc = std.testing.allocator;
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeCategory(alloc, &out.writer, .commands, locale);
        var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
        var found = false;
        while (lines.next()) |line| {
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
            defer parsed.deinit();
            const result = parsed.value.object.get("result") orelse continue;
            const snapshot_type = result.object.get("snapshot_type") orelse continue;
            if (!std.mem.eql(u8, try string(snapshot_type), "trace")) continue;
            try expectTraceFixture(result);
            const notice = try localized.formatTuple(alloc, .app_commands, "trace_saved", .{trace_blob_path});
            defer notice.deinit(alloc);
            const expected = try notice.render(alloc, locale);
            defer alloc.free(expected);
            try std.testing.expectEqualStrings(expected, try string(try field(result, "text")));
            found = true;
        }
        try std.testing.expect(found);
    }
}

test "protocol draft event fixture carries authoritative UTF-8 attachment spans" {
    const alloc = std.testing.allocator;
    const event = try std.json.parseFromSlice(std.json.Value, alloc, eventFields(.draft), .{});
    defer event.deinit();
    const draft = try std.json.parseFromValue(drafts.Draft, alloc, try field(event.value, "draft"), .{});
    defer draft.deinit();
    try drafts.validateAttachmentSpans(draft.value.text, draft.value.attachments);
    const span = draft.value.attachments[0].span.?;
    try std.testing.expectEqualStrings("[Image #1]", draft.value.text[span.start..span.end]);
    try std.testing.expectEqual(@as(u32, draft_text.len - "[Image #1]".len), span.start);
    try std.testing.expectEqual(@as(u32, draft_text.len), span.end);
    const token = draft.value.skill_tokens.?[0];
    try std.testing.expectEqualStrings("$protocol-review", draft.value.text[token.start..token.end]);
    try std.testing.expectEqualStrings("protocol-review", token.name);
    try std.testing.expectEqualStrings(draft.value.skill_paths.?[0].path, token.path);
    try std.testing.expectEqual(@as(?@import("../skills/skill_contract.zig").SkillSource, .workspace_reirin), token.display_source);
    try std.testing.expect(token.owns_trailing_separator);
}
