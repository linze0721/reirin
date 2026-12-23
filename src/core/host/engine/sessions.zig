const std = @import("std");
const test_tier = @import("test_tier");
const builtin = @import("builtin");
const io_mod = @import("../../shared/io.zig");
const test_env = @import("../../shared/test_env.zig");
const telemetry = @import("../../telemetry/telemetry.zig");
const mem_utils = @import("../../shared/mem_utils.zig");
const i18n = @import("../../i18n/i18n.zig");
const jsonrpc = @import("../../shared/jsonrpc.zig");
const TestRpcCapture = @import("test_rpc_capture.zig").Capture;
const acp_types = @import("types.zig");
const mcp_servers = @import("mcp_servers.zig");
const server = @import("runtime.zig");
const session_codec = @import("../../session/session_codec.zig");
const session_display_metadata = @import("../../session/session_display_metadata.zig");
const session_store = @import("../../session/session_store.zig");
const js_host_session_store = @import("../../session/js_host_session_store.zig");
const session_runtime = @import("../../session/session.zig");
const agent_execution_memory = @import("../../agent/execution_memory.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const tool_call_presentation = @import("tool_call_presentation.zig");
const mcp_runtime = @import("../../mcp/mcp_runtime.zig");
const mcp_contract = @import("../../mcp/mcp_contract.zig");
const project_config = @import("../../mcp/project_config.zig");
const workspace_config = @import("../../mcp/workspace_config.zig");
const config_runtime = @import("../../config/config_runtime.zig");
const model_catalog = @import("../../providers/model_catalog.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const provider_set = @import("../../providers/provider_set.zig");
const host = @import("../../hosts/host.zig");
const host_target = @import("../../hosts/target.zig");
const image_attachments = @import("../../images/image_attachments.zig");
const credentials = @import("../../auth/credentials.zig");
const model_provider = @import("../../config/model_provider.zig");
const mode_registry = @import("../../modes/mode_registry.zig");
const subagent_resume_admission = @import("../../subagent/resume_admission.zig");
const types = @import("../../shared/types.zig");
const context_contract = @import("../../workspace/context_contract.zig");
const session_host = @import("../../host/session_host.zig");

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;
const writeJsonStr = jsonrpc.writeJsonStr;

/// Borrowed presentation view: replay never changes the session writer, catalog,
/// mode, MCP authority, or a running root's negotiated capabilities.
const Presentation = struct {
    runtime: *server.ServerState,
    writer: *jsonrpc.Writer,
    locale: i18n.Locale,
    active_session: ?*session_host.State,
    cfg: *server.Config,
    configured_providers: *@FieldType(server.ServerState, "configured_providers"),
    capability_resolver: *@FieldType(server.ServerState, "capability_resolver"),
    refresh_catalog: bool = false,

    fn init(state: *server.ServerState, writer: *jsonrpc.Writer, locale: i18n.Locale) Presentation {
        return .{
            .runtime = state,
            .writer = writer,
            .locale = locale,
            .active_session = if (state.active_session) |*active| active else null,
            .cfg = &state.cfg,
            .configured_providers = &state.configured_providers,
            .capability_resolver = &state.capability_resolver,
            .refresh_catalog = true,
        };
    }
};

fn presentationRuntime(state: anytype) *server.ServerState {
    return if (@TypeOf(state) == Presentation) state.runtime else state;
}

fn presentationSession(state: anytype) ?*session_host.State {
    return if (@TypeOf(state) == Presentation) state.active_session else if (state.active_session) |*active| active else null;
}

pub fn handleNewLibreirinSession(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
) !void {
    try server.releaseActiveSession(state);
    const session_id = try session_store.generateSessionId(alloc);
    var session_id_owned = true;
    defer if (session_id_owned) mem_utils.free(alloc, session_id);
    const model = try mem_utils.dupe(alloc, state.selected_model);
    var model_owned = true;
    defer if (model_owned) mem_utils.free(alloc, model);
    var session_rt: session_runtime.SessionRuntime = .{};
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);

    state.active_session = .{
        .session_id = session_id,
        .model = model,
        .provider = state.provider,
        .mode = state.cfg.mode_registry.default_mode_id,
        .workspace_root = state.workspace_root,
        .api_key = state.api_key,
        .credential_source = state.credential_source,
        .account_id = state.account_id,
        .agent_step_limit = state.agent_step_limit,
        .max_tool_result_bytes = state.max_tool_result_bytes,
        .fast_mode = state.fast_mode,
        .effort = state.effort,
        .permission_mode = state.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = session_rt,
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    session_id_owned = false;
    model_owned = false;
    session_rt_owned = false;
    try writeNewSessionResponse(state, alloc, msg, session_id);
}

pub fn handleNewWasmSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    try server.releaseActiveSession(state);

    var durable = try freshAcpState(state, alloc);
    var durable_owned = true;
    defer if (durable_owned) durable.deinit(alloc);
    const session_id = try mem_utils.dupe(alloc, durable.id);
    var session_id_owned = true;
    defer if (session_id_owned) mem_utils.free(alloc, session_id);
    const model = try mem_utils.dupe(alloc, durable.preferences.model);
    var model_owned = true;
    defer if (model_owned) mem_utils.free(alloc, model);
    var session_rt: session_runtime.SessionRuntime = .{};
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    const revision = js_host_session_store.commit(alloc, durable, null) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to create session",
        });
    var revision_owned = true;
    defer if (revision_owned) mem_utils.free(alloc, revision);

    state.active_session = .{
        .session_id = session_id,
        .wasm_state = durable,
        .wasm_revision = revision,
        .model = model,
        .provider = durable.preferences.provider,
        .mode = state.cfg.mode_registry.default_mode_id,
        .workspace_root = state.workspace_root,
        .api_key = state.api_key,
        .credential_source = state.credential_source,
        .account_id = state.account_id,
        .agent_step_limit = state.agent_step_limit,
        .max_tool_result_bytes = state.max_tool_result_bytes,
        .fast_mode = state.fast_mode,
        .effort = state.effort,
        .permission_mode = state.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = session_rt,
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    durable_owned = false;
    revision_owned = false;
    session_id_owned = false;
    model_owned = false;
    session_rt_owned = false;

    try writeNewSessionResponse(state, alloc, msg, session_id);
}

/// Null retains the live history; compaction supplies its prepared replacement
/// so revision conflicts cannot publish new history before the host commits it.
pub fn commitWasmSessionLocked(alloc: Allocator, session: *session_host.State, replacement_history: ?[]const types.HistoryTurn) !void {
    const base = if (session.wasm_state) |*value| value else return error.SessionPersistenceUnavailable;
    var next = try base.dupe(alloc);
    var next_owned = true;
    defer if (next_owned) next.deinit(alloc);
    const history = if (replacement_history) |replacement| try session_runtime.dupeHistoryTurnSlice(alloc, replacement) else try session.session_rt.snapshotHistory(alloc);
    types.freeHistoryTurnSlice(alloc, next.history);
    next.history = history;
    const permission_state = try session.session_rt.snapshotPermissionState(alloc);
    next.permission_state.deinit(alloc);
    next.permission_state = permission_state;
    next.context_history_start = 0;
    next.conversation_language = session.session_rt.languageSnapshot();
    next.updated_at_ms = io_mod.milliTimestamp();
    mem_utils.free(alloc, next.preferences.model);
    next.preferences.model = try mem_utils.dupe(alloc, session.model);
    next.preferences.provider = session.provider;
    next.preferences.effort = session.effort;
    next.preferences.fast_mode = session.fast_mode;
    const usage = try session.session_rt.usage.snapshot(alloc);
    if (next.usage) |*old| old.deinit(alloc);
    next.usage = usage;
    next.total_input_tokens = usage.input_tokens;
    next.total_output_tokens = usage.output_tokens;

    const revision = try js_host_session_store.commit(alloc, next, session.wasm_revision);
    if (session.wasm_revision) |old| mem_utils.free(alloc, old);
    session.wasm_revision = revision;
    base.deinit(alloc);
    session.wasm_state = next;
    next_owned = false;
}

pub fn commitWasmSession(alloc: Allocator, session: *session_host.State) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    try commitWasmSessionLocked(alloc, session, null);
}

pub fn handleNewSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    var mcp_configs = mcp_servers.parse(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = mcp_servers.parseErrorMessage(err),
        }),
    };
    defer mcp_configs.deinit(alloc);
    if (!state.cfg.allow_acp_mcp and mcp_configs.items.items.len > 0) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "MCP servers are unavailable in this runtime",
        });
    }
    if (state.cfg.allow_acp_mcp) try appendProjectMcpConfigs(state, alloc, &mcp_configs, state.workspace_root);
    retireReducedActiveMcp(state, alloc, mcp_configs.items.items);
    var mcp_preparation = try mcp_servers.prepare(
        alloc,
        state.workspace_root,
        &mcp_configs,
        state.client_elicitation,
        server.legacyUrlCompletionSink(state),
    );
    defer mcp_preparation.deinit(alloc);
    switch (mcp_preparation) {
        .ready => {},
        .failed => |message| return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
        }),
    }
    const session_mcp = mcp_preparation.takeRuntime();
    var session_mcp_owned = true;
    defer if (session_mcp_owned) {
        if (session_mcp) |runtime| {
            runtime.deinit();
            alloc.destroy(runtime);
        }
    };

    const deferred_model_persistence = server.interactiveAdmission(state) and state.selected_model.len == 0;
    var store: ?session_store.Store = null;
    var store_owned = true;
    defer if (store_owned) if (store) |*value| value.deinit(alloc);
    if (!deferred_model_persistence) {
        store = (if (state.cfg.home_override) |home|
            session_store.Store.initFromHome(alloc, home, state.workspace_root)
        else
            session_store.Store.init(alloc, state.workspace_root)) catch |err| unavailable: {
            if (err == error.OutOfMemory) return err;
            if (!state.cfg.allow_non_durable_create) return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.internal_error,
                .message = "Session store not available",
            });
            try reportNonDurableCreateFailure(state, err, false);
            break :unavailable null;
        };
    }

    var initial: ?session_codec.DurableSessionState = if (store != null) try freshAcpState(state, alloc) else null;
    defer if (initial) |*value| value.deinit(alloc);
    var writable: ?session_store.LoadedWritableSession = null;
    var writable_owned = true;
    defer if (writable_owned) if (writable) |*value| value.deinit(alloc);
    if (store) |value| {
        writable = value.startWritableSessionWithOptions(alloc, initial.?, .{}) catch |err| unavailable: {
            if (err == error.OutOfMemory) return err;
            if (!state.cfg.allow_non_durable_create) return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = "Failed to create session" });
            try reportNonDurableCreateFailure(state, err, true);
            break :unavailable null;
        };
        if (writable == null) {
            store.?.deinit(alloc);
            store = null;
        }
    }

    const session_id = if (initial) |value| try mem_utils.dupe(alloc, value.id) else try session_store.generateSessionId(alloc);
    var session_id_owned = true;
    defer if (session_id_owned) mem_utils.free(alloc, session_id);
    const model_copy = try mem_utils.dupe(alloc, state.selected_model);
    var model_owned = true;
    defer if (model_owned) mem_utils.free(alloc, model_copy);
    var session_rt: session_runtime.SessionRuntime = .{};
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    _ = try session_rt.initializeProfileUsage(alloc, state.cfg.home_override orelse io_mod.getenv("HOME"));
    if (writable) |*value| {
        if (value.state.usage) |usage| try session_rt.usage.restore(alloc, usage, value.state.created_at_ms);
        value.releaseHydrationHistory(alloc);
        const session_dir = try session_store.sessionDirPath(alloc, store.?.sessions_dir, value.active_id);
        defer mem_utils.free(alloc, session_dir);
        session_rt.configureWebFetchArtifacts(alloc, session_dir);
    }
    server.cancelAndReapActivePrompt(state);
    activateSession(state, store, .{
        .session_id = session_id,
        .writable = writable,
        .deferred_model_persistence = deferred_model_persistence,
        .model = model_copy,
        .provider = state.provider,
        .fast_mode = state.fast_mode,
        .effort = state.effort,
        .session_rt = session_rt,
        .mcp = session_mcp,
    }) catch |err| {
        if (store) |value| if (writable) |*writer| {
            _ = value.discardPristineStartedSession(alloc, writer);
            writable_owned = false;
        };
        if (err == error.OutOfMemory) return err;
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to save active session",
        });
    };
    writable_owned = false;
    store_owned = false;
    session_id_owned = false;
    model_owned = false;
    session_rt_owned = false;
    session_mcp_owned = false;

    try writeNewSessionResponse(state, alloc, msg, session_id);
}

/// Optional store initialization is diagnostic-only. A failed fresh writer
/// start is a localized session warning, also shared by deferred model setup.
pub fn reportNonDurableCreateFailure(state: *server.ServerState, err: anyerror, writer_start: bool) !void {
    if (err == error.OutOfMemory) return err;
    if (!writer_start) {
        telemetry.log(.warn, "session", .{}, "optional persistence initialization failed err={s}", .{@errorName(err)});
        return;
    }
    if (state.command_host) |owner| {
        if (owner.capture) {
            owner.pending_creation_warning = err;
            return;
        }
        telemetry.log(.warn, "session", .{}, "session persistence unavailable err={s}", .{@errorName(err)});
        const text = @import("../../i18n/localized_text.zig");
        try owner.notice(text.format(.app_sessions, "non_durable", &.{ .{ .text = text.text(.app_sessions, "creation_failed") }, .{ .string = @errorName(err) } }), "warning", "session");
    }
}

fn writeNewSessionResponse(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session_id: []const u8,
) !void {
    try server.refreshModelCatalogForOptions(state);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    writeNewSessionResult(state, session_id, &out.writer) catch return error.OutOfMemory;
    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
    try sendAvailableCommands(state, alloc, session_id, "[]");
}

/// This boundary only writes to the response's allocating memory sink.
fn writeNewSessionResult(state: *server.ServerState, session_id: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, writer);
    try writer.writeAll(",\"configOptions\":[");
    if (comptime !host_target.is_wasm) {
        try writeProviderConfigOption(writer, state.locale, state.active_session.?.provider, state.configured_providers.definitions);
        try writer.writeAll(",");
    }
    try writeModelConfigOption(
        writer,
        state.locale,
        state.active_session.?.model,
        state.capability_resolver.catalogEntries(),
    );
    try writer.writeAll(",");
    try writeModeConfigOption(
        writer,
        state.locale,
        state.cfg.mode_registry,
        state.cfg.mode_registry.default_mode_id,
    );
    if (effortConfigState(state)) |config| {
        try writer.writeAll(",");
        try writeEffortConfigOption(writer, state.locale, config.efforts, config.current);
    }
    try writer.writeAll("],\"modes\":{\"currentModeId\":");
    try writeJsonStr(state.cfg.mode_registry.default_mode_id, writer);
    try writer.writeAll(",\"availableModes\":");
    try writeModesArray(writer, state.locale, state.cfg.mode_registry);
    try writer.writeAll("}}");
}

pub fn handleLoadWasmSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    return handleLoadWasmSessionForClient(state, alloc, msg, &state.writer);
}

pub fn handleLoadWasmSessionForClient(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message, writer: *jsonrpc.Writer) !void {
    state.last_session_restore_error = error.SessionRuntimeRejected;
    const params = msg.params_raw orelse return writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();
    const session_id = if (parsed.value == .object)
        if (parsed.value.object.get("sessionId")) |value|
            if (value == .string) value.string else return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" })
        else
            return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" })
    else
        return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" });

    if (state.active_session) |*active| {
        if (std.mem.eql(u8, active.session_id, session_id)) {
            const presentation = Presentation.init(state, writer, state.locale);
            for (active.session_rt.agent.history.items) |turn| try sendHistoryTurnAsUpdates(presentation, alloc, session_id, turn);
            try sendActiveSessionInfoUpdate(presentation, alloc);
            return writeLoadSessionResponse(presentation, alloc, msg, active.model);
        }
    }

    var loaded = (js_host_session_store.load(alloc, session_id) catch
        return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = "Session could not be loaded" })) orelse
        return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Session not found" });
    var loaded_owned = true;
    defer if (loaded_owned) loaded.deinit(alloc);
    const sid_copy = try mem_utils.dupe(alloc, loaded.state.id);
    var sid_owned = true;
    defer if (sid_owned) mem_utils.free(alloc, sid_copy);
    const model_copy = try mem_utils.dupe(alloc, loaded.state.preferences.model);
    var model_owned = true;
    defer if (model_owned) mem_utils.free(alloc, model_copy);
    var session_rt: session_runtime.SessionRuntime = .{};
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    try session_rt.restoreWithPermissionState(
        alloc,
        loaded.state.conversation_language,
        loaded.state.history,
        loaded.state.permission_state,
    );
    if (loaded.state.usage) |usage| try session_rt.usage.restore(alloc, usage, loaded.state.created_at_ms);

    try server.releaseActiveSession(state);
    state.active_session = .{
        .session_id = sid_copy,
        .wasm_state = loaded.state,
        .wasm_revision = loaded.revision,
        .model = model_copy,
        .provider = loaded.state.preferences.provider,
        .mode = state.cfg.mode_registry.default_mode_id,
        .workspace_root = state.workspace_root,
        .api_key = state.api_key,
        .credential_source = state.credential_source,
        .account_id = state.account_id,
        .agent_step_limit = state.agent_step_limit,
        .max_tool_result_bytes = state.max_tool_result_bytes,
        .fast_mode = loaded.state.preferences.fast_mode,
        .effort = loaded.state.preferences.effort,
        .permission_mode = state.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = session_rt,
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    loaded_owned = false;
    sid_owned = false;
    model_owned = false;
    session_rt_owned = false;
    const presentation = Presentation.init(state, writer, state.locale);
    for (state.active_session.?.session_rt.agent.history.items) |turn| try sendHistoryTurnAsUpdates(presentation, alloc, session_id, turn);
    try sendActiveSessionInfoUpdate(presentation, alloc);
    try writeLoadSessionResponse(presentation, alloc, msg, state.active_session.?.model);
}

pub fn handleListWasmSessions(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const entries = js_host_session_store.list(alloc) catch
        return state.writer.writeResponse(alloc, msg.id, "{\"sessions\":[]}");
    defer {
        for (entries) |*entry| entry.deinit(alloc);
        mem_utils.free(alloc, entries);
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"sessions\":[");
    for (entries, 0..) |entry, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(entry.id, &out.writer);
        try out.writer.writeAll(",\"cwd\":");
        try writeJsonStr(state.workspace_root, &out.writer);
        try out.writer.writeAll(",\"updatedAt\":");
        const iso = try formatIso8601(alloc, entry.updated_at_ms);
        defer mem_utils.free(alloc, iso);
        try writeJsonStr(iso, &out.writer);
        try out.writer.writeByte('}');
    }
    try out.writer.writeAll("]}");
    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
}

pub fn handleRemoveWasmSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing params" });
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();
    const value = if (parsed.value == .object) parsed.value.object.get("sessionId") else null;
    const session_id = if (value) |id| if (id == .string) id.string else return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" }) else return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" });
    js_host_session_store.remove(session_id) catch return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = "Failed to remove session" });
    if (state.active_session) |*active| {
        if (std.mem.eql(u8, active.session_id, session_id)) try server.releaseActiveSession(state);
    }
    try state.writer.writeResponse(alloc, msg.id, "null");
}

pub const RestoreKind = enum {
    load,
    reconnect,

    fn replaysHistory(self: RestoreKind) bool {
        return self == .load;
    }
};

pub fn handleLoadSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    return handleRestoreSession(state, alloc, msg, .load, state.client_elicitation, &state.writer);
}

pub fn handleResumeSession(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    return handleRestoreSession(state, alloc, msg, .reconnect, state.client_elicitation, &state.writer);
}

pub fn handleRestoreForClient(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message, kind: RestoreKind, capabilities: @import("../../mcp/elicitation.zig").Capabilities, writer: *jsonrpc.Writer) !void {
    return handleRestoreSession(state, alloc, msg, kind, capabilities, writer);
}

/// Attaches another view without replacing shared product authority or stopping
/// work. The caller serializes session dispatch and supplies the origin writer.
pub fn handleSharedRestoreSession(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    writer: *jsonrpc.Writer,
    locale: i18n.Locale,
) !void {
    state.last_session_restore_error = error.SessionRuntimeRejected;
    const raw = msg.params_raw orelse return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing params" });
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch
        return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();
    const supplied = if (parsed.value == .object) parsed.value.object.get("sessionId") else null;
    if (supplied == null or supplied.? != .string) return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" });
    const active = if (state.active_session) |*session| session else return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Session not found" });
    if (!std.mem.eql(u8, active.session_id, supplied.?.string)) return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Session not found" });
    var configs = mcp_servers.parse(alloc, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = mcp_servers.parseErrorMessage(err) }),
    };
    defer configs.deinit(alloc);
    if (!state.cfg.allow_acp_mcp and configs.items.items.len != 0) return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "MCP servers are unavailable in this runtime" });
    if (state.cfg.allow_acp_mcp) try appendProjectMcpConfigs(state, alloc, &configs, state.workspace_root);
    const unchanged = unchanged: {
        const runtime = active.mcp orelse break :unchanged configs.items.items.len == 0;
        runtime.server_mutex.lockSharedUncancelable(io_mod.getIo());
        defer runtime.server_mutex.unlockShared(io_mod.getIo());
        if (runtime.servers.items.len != configs.items.items.len) break :unchanged false;
        for (configs.items.items) |config| {
            const found = for (runtime.servers.items) |current| {
                if (project_config.sameServerConfig(current.config, config)) break true;
            } else false;
            if (!found) break :unchanged false;
        }
        break :unchanged true;
    };
    if (!unchanged) return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.internal_error, .message = "Session is busy" });
    const presentation = Presentation{
        .runtime = state,
        .writer = writer,
        .locale = locale,
        .active_session = active,
        .cfg = &state.cfg,
        .configured_providers = &state.configured_providers,
        .capability_resolver = &state.capability_resolver,
    };
    if (std.mem.eql(u8, msg.method, "session/load")) try sendActiveHistoryUpdates(presentation, alloc, active.session_id);
    try sendPendingRecoveryUpdate(presentation, alloc, active.session_id, if (active.writable) |*writable| writable.state.recovery_checkpoint else null);
    try sendActiveSessionInfoUpdate(presentation, alloc);
    try writeLoadSessionResponse(presentation, alloc, msg, active.model);
}

fn handleRestoreSession(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    kind: RestoreKind,
    capabilities: @import("../../mcp/elicitation.zig").Capabilities,
    writer: *jsonrpc.Writer,
) !void {
    state.last_session_restore_error = error.SessionRuntimeRejected;
    const params = msg.params_raw orelse return writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();

    const session_id = blk: {
        if (parsed.value == .object) {
            if (parsed.value.object.get("sessionId")) |v| {
                if (v == .string) break :blk v.string;
            }
        }
        return writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing sessionId" });
    };

    var mcp_configs = mcp_servers.parse(alloc, msg.params_raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = mcp_servers.parseErrorMessage(err),
        }),
    };
    defer mcp_configs.deinit(alloc);
    if (!state.cfg.allow_acp_mcp) {
        if (mcp_configs.items.items.len > 0) {
            return writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "MCP servers are unavailable in this runtime",
            });
        }
    } else {
        try appendProjectMcpConfigs(state, alloc, &mcp_configs, state.workspace_root);
    }
    retireReducedActiveMcp(state, alloc, mcp_configs.items.items);
    var mcp_preparation = try mcp_servers.prepare(
        alloc,
        state.workspace_root,
        &mcp_configs,
        capabilities,
        server.legacyUrlCompletionSink(state),
    );
    defer mcp_preparation.deinit(alloc);
    switch (mcp_preparation) {
        .ready => {},
        .failed => |message| return writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
        }),
    }
    const session_mcp = mcp_preparation.takeRuntime();
    var session_mcp_owned = true;
    defer if (session_mcp_owned) {
        if (session_mcp) |runtime| {
            runtime.deinit();
            alloc.destroy(runtime);
        }
    };

    if (state.active_session) |*active| {
        if (std.mem.eql(u8, active.session_id, session_id)) {
            server.cancelAndReapActivePrompt(state);
            server.disableSubagentHost(state);
            state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
            const previous_mcp = active.mcp;
            active.mcp = session_mcp;
            active.mcp_source = .acp_supplied;
            session_mcp_owned = false;
            server.applySessionMode(
                state.cfg.mode_registry,
                active,
                state.cfg.mode_registry.default_mode_id,
            );
            state.subagent_authority_mutex.unlock(io_mod.getIo());
            if (previous_mcp) |runtime| {
                runtime.retireAndWait();
                runtime.deinit();
                alloc.destroy(runtime);
            }
            server.enableSubagentHost(state);
            const presentation = Presentation.init(state, writer, state.locale);
            if (kind.replaysHistory()) {
                try sendActiveHistoryUpdates(presentation, alloc, session_id);
            }
            try sendPendingRecoveryUpdate(
                presentation,
                alloc,
                session_id,
                if (active.writable) |*writable| writable.state.recovery_checkpoint else null,
            );
            try sendActiveSessionInfoUpdate(presentation, alloc);
            return writeLoadSessionResponse(
                presentation,
                alloc,
                msg,
                active.model,
            );
        }
    }

    var store = (if (state.cfg.home_override) |home|
        session_store.Store.initFromHome(alloc, home, state.workspace_root)
    else
        session_store.Store.init(alloc, state.workspace_root)) catch
        return writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Session store not available",
        });
    var store_owned = true;
    defer if (store_owned) store.deinit(alloc);

    // Interactive clients surface contention at once and retry on demand, as
    // the in-process picker did; waiting would also stall the daemon registry.
    var resume_options: session_store.ResumeOptions = .{};
    if (server.interactiveAdmission(state)) resume_options.log.session_lock_deadline_ms = 0;
    var writable = subagent_resume_admission.resumeForExternalPrompt(
        store,
        alloc,
        .{ .id = session_id },
        state.workspace_root,
        resume_options,
    ) catch |err| return handleLoadFailure(state, alloc, msg, err, writer);
    var writable_owned = true;
    defer if (writable_owned) writable.deinit(alloc);

    const sid_copy = try mem_utils.dupe(alloc, writable.state.id);
    var sid_owned = true;
    defer if (sid_owned) mem_utils.free(alloc, sid_copy);
    const effective_provider = if (state.process_provider_override)
        state.provider
    else
        writable.state.preferences.provider;
    const effective_model = if (state.process_model_override or state.process_provider_override)
        state.selected_model
    else
        writable.state.preferences.model;
    var credential_missing = false;
    var staged_credential = server.prepareCredentialForProvider(state, effective_provider) catch |err| credential: {
        if (err != error.ProviderCredentialUnavailable) return err;
        // Interactive admission reports the missing slot at startup; the
        // session never borrows another provider's startup credential.
        if (server.interactiveAdmission(state)) {
            credential_missing = true;
            break :credential null;
        }
        return writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = if (effective_provider.isSelected())
                credentials.missing_configured_credential_message
            else
                credentials.missing_credential_message,
        });
    };
    defer if (staged_credential) |*credential| credential.deinit(alloc);
    const model_copy = try mem_utils.dupe(alloc, effective_model);
    var model_owned = true;
    defer if (model_owned) mem_utils.free(alloc, model_copy);

    var session_rt: session_runtime.SessionRuntime = .{};
    var session_rt_owned = true;
    defer if (session_rt_owned) session_rt.deinit(alloc);
    _ = try session_rt.initializeProfileUsage(alloc, io_mod.getenv("HOME"));
    try session_rt.restoreWithPermissionState(
        alloc,
        writable.state.conversation_language,
        writable.state.history,
        writable.state.permission_state,
    );
    if (state.managed_executions) |shared| session_runtime.updateStaleShellHandles(
        &session_rt,
        alloc,
        writable.state.history,
        &shared.runtime,
        .{ .session_id = session_id },
    );
    if (writable.state.usage) |usage| {
        try session_rt.usage.restore(
            alloc,
            usage,
            writable.state.created_at_ms,
        );
    }
    const session_dir = try session_store.sessionDirPath(alloc, store.sessions_dir, session_id);
    defer mem_utils.free(alloc, session_dir);

    writable.releaseHydrationHistory(alloc);
    session_rt.configureWebFetchArtifacts(alloc, session_dir);
    server.cancelAndReapActivePrompt(state);
    activateSession(state, store, .{
        .session_id = sid_copy,
        .writable = writable,
        .model = model_copy,
        .provider = effective_provider,
        .credential = if (staged_credential) |*credential| credential else null,
        .credential_missing = credential_missing,
        .fast_mode = state.cfg.fast_override orelse state.cfg.launch.fast orelse writable.state.preferences.fast_mode,
        .effort = if (state.cfg.effort_override) |raw|
            types.ReasoningEffort.parse(raw) orelse return error.InvalidParams
        else
            state.cfg.launch.effort orelse writable.state.preferences.effort,
        .session_rt = session_rt,
        .mcp = session_mcp,
    }) catch
        return writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to save active session",
        });
    writable_owned = false;
    store_owned = false;
    sid_owned = false;
    model_owned = false;
    session_rt_owned = false;
    session_mcp_owned = false;
    const presentation = Presentation.init(state, writer, state.locale);
    if (kind.replaysHistory()) {
        try sendActiveHistoryUpdates(presentation, alloc, session_id);
    }
    try sendPendingRecoveryUpdate(
        presentation,
        alloc,
        session_id,
        state.active_session.?.writable.?.state.recovery_checkpoint,
    );
    try sendActiveSessionInfoUpdate(presentation, alloc);

    try writeLoadSessionResponse(
        presentation,
        alloc,
        msg,
        state.active_session.?.model,
    );
}

fn detachActiveMcpForAuthorityReduction(
    state: *server.ServerState,
    active: *session_host.State,
) *mcp_runtime.McpRuntime {
    server.cancelAndReapActivePrompt(state);
    server.disableSubagentHost(state);
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    const previous = active.mcp.?;
    active.mcp = null;
    state.subagent_authority_mutex.unlock(io_mod.getIo());
    return previous;
}

/// Hosted replacement uses a fresh ServerState, but a live project-policy
/// reduction must retire the previous connection target before required startup.
/// The canonical handler still owns malformed/unsupported request diagnostics.
pub fn retireReducedActiveMcpForRequest(state: *server.ServerState, params: ?[]const u8, workspace_root: []const u8) !void {
    const active = if (state.active_session) |*value| value else return;
    if (active.mcp == null) return;
    const alloc = state.alloc;
    var configs = mcp_servers.parse(alloc, params) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer configs.deinit(alloc);
    if (!state.cfg.allow_acp_mcp) {
        if (configs.items.items.len != 0) return;
    } else try appendProjectMcpConfigs(state, alloc, &configs, workspace_root);
    retireReducedActiveMcp(state, alloc, configs.items.items);
}

fn retireReducedActiveMcp(
    state: *server.ServerState,
    alloc: Allocator,
    next_configs: []const mcp_contract.McpServerConfig,
) void {
    const active = if (state.active_session) |*value| value else return;
    const runtime = active.mcp orelse return;
    if (!runtime.workspaceAuthorityReducedAgainstConfigs(
        next_configs,
        .acp_startup,
    )) return;
    const previous = detachActiveMcpForAuthorityReduction(state, active);
    previous.retireAndWait();
    previous.deinit();
    alloc.destroy(previous);
    server.enableSubagentHost(state);
}

fn appendProjectMcpConfigs(
    state: *server.ServerState,
    alloc: Allocator,
    configs: *mcp_servers.OwnedServerConfigs,
    workspace_root: []const u8,
) !void {
    var choices = if (state.cfg.home_override) |home|
        config_runtime.loadProjectMcpChoicesFromHome(alloc, home, workspace_root) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            telemetry.log(.warn, "mcp", .{}, "ACP workspace MCP choices unavailable err={s}", .{@errorName(err)});
            return;
        }
    else
        config_runtime.loadProjectMcpChoices(alloc, workspace_root) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            telemetry.log(.warn, "mcp", .{}, "ACP workspace MCP choices unavailable err={s}", .{@errorName(err)});
            return;
        };
    defer choices.deinit(alloc);

    var workspace = try workspace_config.load(
        alloc,
        workspace_root,
        .workspace,
        choices.choices,
    );
    defer workspace.deinit(alloc);
    for (workspace.diagnostics.items) |diagnostic| {
        telemetry.log(
            .warn,
            "mcp",
            .{},
            "ACP workspace MCP config skipped cause={s} server_bytes={d} field={s} variable_bytes={d}",
            .{
                @tagName(diagnostic.cause),
                if (diagnostic.server_name) |name| name.len else 0,
                if (diagnostic.environment_field) |field| @tagName(field) else "none",
                if (diagnostic.environment_variable) |name| name.len else 0,
            },
        );
    }
    try project_config.appendWorkspaceAfterAcpPrimary(
        alloc,
        &configs.items,
        &workspace.configs,
    );
}

fn sendPendingRecoveryUpdate(
    state: anytype,
    alloc: Allocator,
    session_id: []const u8,
    checkpoint: ?session_codec.RecoveryCheckpoint,
) !void {
    const recovery = checkpoint orelse return;
    try sendUserHistoryTurn(state, alloc, session_id, recovery.user);
    try sendExecutionHistory(state, alloc, session_id, recovery.execution);
    if (recovery.assistant_source.len > 0) {
        try sendAgentHistoryChunk(state, alloc, session_id, recovery.assistant_source);
    }
    const attempt = recovery.consumed_provider_attempts +| @intFromBool(recovery.outstanding_reservation);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeModelRecoveryInfoUpdate(&out.writer, state.locale, .{
        .kind = .terminal_provider_error,
        .failed_attempt = attempt,
        .attempt_limit = recovery.max_provider_attempts,
        .cause = recovery.cause,
        .action = .paused,
        .required_action = if (recovery.tool_state == .uncertain)
            .inspect_uncertain_tool
        else
            .continue_later,
        .diagnostic = types.ModelFailureDiagnostic.forCause(recovery.cause),
    }, true);
    try out.writer.writeByte('}');
    try state.writer.writeNotification(
        alloc,
        "session/update",
        out.writer.buffered(),
    );
}

fn writeLoadSessionResponse(
    state: anytype,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    model: []const u8,
) !void {
    if (@TypeOf(state) == *server.ServerState) {
        try server.refreshModelCatalogForOptions(state);
    } else if (state.refresh_catalog) {
        try server.refreshModelCatalogForOptions(state.runtime);
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"configOptions\":[");
    if (comptime !host_target.is_wasm) {
        try writeProviderConfigOption(&out.writer, state.locale, state.active_session.?.provider, state.configured_providers.definitions);
        try out.writer.writeAll(",");
    }
    try writeModelConfigOption(
        &out.writer,
        state.locale,
        model,
        state.capability_resolver.catalogEntries(),
    );
    try out.writer.writeAll(",");
    try writeModeConfigOption(
        &out.writer,
        state.locale,
        state.cfg.mode_registry,
        state.active_session.?.mode,
    );
    if (effortConfigState(presentationRuntime(state))) |config| {
        try out.writer.writeAll(",");
        try writeEffortConfigOption(&out.writer, state.locale, config.efforts, config.current);
    }
    try out.writer.writeAll("],\"modes\":{\"currentModeId\":");
    try writeJsonStr(state.active_session.?.mode, &out.writer);
    try out.writer.writeAll(",\"availableModes\":");
    try writeModesArray(&out.writer, state.locale, state.cfg.mode_registry);
    try out.writer.writeAll("}}");

    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
    presentationRuntime(state).last_session_restore_error = null;
}

fn freshAcpState(
    state: *server.ServerState,
    alloc: Allocator,
) !session_codec.DurableSessionState {
    const now = io_mod.milliTimestamp();
    const id = try session_store.generateSessionId(alloc);
    errdefer mem_utils.free(alloc, id);
    const origin = try mem_utils.dupe(alloc, state.workspace_root);
    errdefer mem_utils.free(alloc, origin);
    const workspace = try mem_utils.dupe(alloc, state.workspace_root);
    errdefer mem_utils.free(alloc, workspace);
    const model = try mem_utils.dupe(alloc, state.configured_model);
    errdefer mem_utils.free(alloc, model);
    const history = try alloc.alloc(types.HistoryTurn, 0);
    errdefer mem_utils.free(alloc, history);
    return .{
        .id = id,
        .origin_workspace_root = origin,
        .workspace_root = workspace,
        .created_at_ms = now,
        .updated_at_ms = now,
        .conversation_language = session_runtime.ConversationLanguage.default(),
        .preferences = .{
            .provider = state.provider,
            .model = model,
            .effort = state.effort,
            .fast_mode = state.fast_mode,
        },
        .history = history,
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
}

const SessionActivation = struct {
    session_id: []u8,
    writable: ?session_store.LoadedWritableSession,
    deferred_model_persistence: bool = false,
    model: []u8,
    provider: model_provider.ProviderId,
    credential: ?*credentials.Credential = null,
    /// The route has no credential: drop any other provider's startup key.
    credential_missing: bool = false,
    fast_mode: bool,
    effort: types.ReasoningEffort,
    session_rt: session_runtime.SessionRuntime,
    mcp: ?*mcp_runtime.McpRuntime,
};

fn activateSession(
    state: *server.ServerState,
    store: ?session_store.Store,
    activation: SessionActivation,
) !void {
    try server.releaseActiveSession(state);
    if (activation.credential) |credential| server.adoptServerCredential(state, credential);
    if (activation.credential_missing) server.releaseServerCredential(state);
    state.active_session = .{
        .session_id = activation.session_id,
        .store = store,
        .writable = activation.writable,
        .deferred_model_persistence = activation.deferred_model_persistence,
        .model = activation.model,
        .provider = activation.provider,
        .mode = state.cfg.mode_registry.default_mode_id,
        .workspace_root = state.workspace_root,
        .api_key = state.api_key,
        .credential_source = state.credential_source,
        .account_id = state.account_id,
        .agent_step_limit = state.agent_step_limit,
        .max_tool_result_bytes = state.max_tool_result_bytes,
        .fast_mode = activation.fast_mode,
        .effort = activation.effort,
        .permission_mode = state.permission_mode,
        .permission_rules = state.permission_rules,
        .session_rt = activation.session_rt,
        .mcp = activation.mcp,
        .mcp_source = .acp_supplied,
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };
    // Only a native writable session admits implicit disk writes; release never
    // flips this process-global flag back, since a daemon hosts other live sessions.
    if (activation.writable != null) telemetry.setEphemeral(false);
    server.enableSubagentHost(state);
    if (comptime !host_target.is_wasm) if (!state.cfg.minimal_kernel) state.side_services.startSession(activation.session_id);
    state.active_session.?.session_rt.attachProfileUsagePublisher(state.alloc);
    state.active_session.?.session_rt.usage.clearReconciliationCredential();
}

fn handleLoadFailure(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    err: anyerror,
    writer: *jsonrpc.Writer,
) !void {
    state.last_session_restore_error = err;
    telemetry.log(
        .err,
        "acp",
        .{},
        "session operation=load outcome=failed error={s}",
        .{@errorName(err)},
    );
    if (err == error.SessionWorkspaceRebindFailed) {
        return writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to persist session workspace rebind",
        });
    }
    if (err == error.SessionBusy) {
        return writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Session is busy",
        });
    }
    if (err == error.InvalidSessionId) {
        return writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid session ID",
        });
    }
    if (err == error.OneOffSessionNotResumable) {
        return writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Subagent child sessions cannot be resumed directly",
        });
    }
    if (err == error.InvalidSessionFormat or
        err == error.UnsupportedSessionSchema or
        err == error.SessionAuthorityBoundaryUnavailable or
        err == error.SessionAuthorityIntentCleanupPending or
        err == error.SessionPathUnsafe or
        err == error.DurablePathUnsafe)
    {
        return writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Session could not be loaded",
        });
    }
    return writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Session not found",
    });
}

pub fn handleListSessions(state: *server.ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    var params_arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(params_arena);
    const params = parseListSessionsParams(params_arena.allocator(), msg) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid params",
        });
    var store = (if (state.cfg.home_override) |home|
        session_store.Store.initReadOnlyFromHome(alloc, home, params.cwd orelse state.workspace_root)
    else
        session_store.Store.initReadOnly(alloc, params.cwd orelse state.workspace_root)) catch |err| {
        telemetry.log(.warn, "acp", .{}, "session list store unavailable err={s}", .{@errorName(err)});
        try state.writer.writeResponse(alloc, msg.id, "{\"sessions\":[]}");
        return;
    };
    defer store.deinit(alloc);

    var page = subagent_resume_admission.listVisiblePage(
        store,
        alloc,
        if (params.cwd != null) .current_workspace else .all_workspaces,
        params.continuation,
        session_store.session_list_default_limit,
    ) catch |err| {
        telemetry.log(.warn, "acp", .{}, "session list unavailable err={s}", .{@errorName(err)});
        try state.writer.writeResponse(alloc, msg.id, "{\"sessions\":[]}");
        return;
    };
    defer page.deinit(alloc);
    var next_cursor_buf: [320]u8 = undefined;
    const next_cursor = if (page.has_more and page.summaries.items.len > 0)
        try std.fmt.bufPrint(&next_cursor_buf, "v1:{d}:{s}", .{
            page.summaries.items[page.summaries.items.len - 1].updated_at_ms,
            page.summaries.items[page.summaries.items.len - 1].id,
        })
    else
        null;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    try out.writer.writeAll("{\"sessions\":[");
    var wrote_session = false;
    for (page.summaries.items) |summary| {
        const workspace_root = summary.workspace_root orelse {
            telemetry.log(
                .warn,
                "acp",
                .{},
                "session operation=list outcome=omitted id={s} reason=workspace_unknown",
                .{summary.id},
            );
            continue;
        };
        if (!std.fs.path.isAbsolute(workspace_root)) {
            telemetry.log(
                .warn,
                "acp",
                .{},
                "session operation=list outcome=omitted id={s} reason=workspace_not_absolute",
                .{summary.id},
            );
            continue;
        }
        if (wrote_session) try out.writer.writeAll(",");
        wrote_session = true;
        try out.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(summary.id, &out.writer);
        try out.writer.writeAll(",\"cwd\":");
        try writeJsonStr(workspace_root, &out.writer);
        if (summary.title) |title| {
            try out.writer.writeAll(",\"title\":");
            try writeJsonStr(title, &out.writer);
        }
        try out.writer.writeAll(",\"updatedAt\":");
        const iso = try formatIso8601(alloc, summary.updated_at_ms);
        defer mem_utils.free(alloc, iso);
        try writeJsonStr(iso, &out.writer);
        try out.writer.writeAll("}");
    }
    try out.writer.writeAll("]");
    if (next_cursor) |cursor| {
        try out.writer.writeAll(",\"nextCursor\":");
        try writeJsonStr(cursor, &out.writer);
    }
    try out.writer.writeAll("}");

    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
}

const ListSessionsParams = struct {
    cwd: ?[]const u8 = null,
    continuation: ?session_store.ResumableSessionContinuation = null,
};

fn parseListSessionsParams(
    alloc: Allocator,
    msg: *jsonrpc.Message,
) !ListSessionsParams {
    const raw = msg.params_raw orelse return .{};
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch
        return error.InvalidParams;
    if (parsed.value != .object) return error.InvalidParams;
    var result = ListSessionsParams{};
    if (parsed.value.object.get("cwd")) |cwd| {
        if (cwd != .null) {
            if (cwd != .string or !std.fs.path.isAbsolute(cwd.string)) {
                return error.InvalidParams;
            }
            result.cwd = cwd.string;
        }
    }
    if (parsed.value.object.get("cursor")) |cursor| {
        if (cursor != .null) {
            if (cursor != .string) return error.InvalidParams;
            result.continuation = parseListCursor(cursor.string) catch
                return error.InvalidParams;
        }
    }
    return result;
}

fn parseListCursor(raw: []const u8) !session_store.ResumableSessionContinuation {
    if (raw.len == 0 or raw.len > 320) return error.InvalidParams;
    var fields = std.mem.splitScalar(u8, raw, ':');
    if (!std.mem.eql(u8, fields.next() orelse return error.InvalidParams, "v1")) {
        return error.InvalidParams;
    }
    const updated_at_ms = std.fmt.parseInt(
        i64,
        fields.next() orelse return error.InvalidParams,
        10,
    ) catch return error.InvalidParams;
    const id = fields.next() orelse return error.InvalidParams;
    if (updated_at_ms < 0 or fields.next() != null) return error.InvalidParams;
    session_store.validateSessionId(id) catch return error.InvalidParams;
    return .{ .updated_at_ms = updated_at_ms, .id = id };
}

fn sendActiveHistoryUpdates(state: anytype, alloc: Allocator, session_id: []const u8) !void {
    const active = presentationSession(state) orelse return;
    if (active.store) |store| {
        const State = @TypeOf(state);
        const Visitor = struct {
            state: State,
            alloc: Allocator,
            session_id: []const u8,

            pub fn append(self: *@This(), turn: types.HistoryTurn) !void {
                try sendHistoryTurnAsUpdates(self.state, self.alloc, self.session_id, turn);
            }
        };
        var visitor = Visitor{ .state = state, .alloc = alloc, .session_id = session_id };
        return store.visitConversationHistory(alloc, session_id, &visitor);
    }
    for (active.session_rt.agent.history.items) |turn| {
        try sendHistoryTurnAsUpdates(state, alloc, session_id, turn);
    }
}

fn sendHistoryTurnAsUpdates(state: anytype, alloc: Allocator, session_id: []const u8, turn: types.HistoryTurn) !void {
    switch (turn) {
        .assistant => |assistant| try sendUserHistoryTurn(state, alloc, session_id, assistant.user),
        .interrupted => |interrupted| try sendUserHistoryTurn(state, alloc, session_id, interrupted.user),
        .compacted_summary => return,
    }

    switch (turn) {
        .assistant => |assistant| {
            try sendExecutionHistory(state, alloc, session_id, assistant.execution);
            try sendAgentHistoryChunk(state, alloc, session_id, assistant.assistant);
        },
        .interrupted => |i| {
            try sendExecutionHistory(state, alloc, session_id, i.execution);
            if (i.assistant) |assistant| {
                if (assistant.len > 0) try sendAgentHistoryChunk(state, alloc, session_id, assistant);
            }
            const notice = try session_runtime.interruptedTurnNotice(i).body.render(alloc, state.locale);
            defer alloc.free(notice);
            try sendAgentHistoryChunk(
                state,
                alloc,
                session_id,
                notice,
            );
        },
        .compacted_summary => {},
    }
}

fn sendUserHistoryTurn(
    state: anytype,
    alloc: Allocator,
    session_id: []const u8,
    user: types.UserTurn,
) !void {
    var message_id: acp_types.MessageIdBuffer = undefined;
    const stable_message_id = acp_types.generateMessageId(&message_id);
    if (user.text.len > 0) {
        try sendUserHistoryChunk(state, alloc, session_id, stable_message_id, user.text);
    }
    for (user.images) |attachment| {
        var snapshot = image_attachments.loadVerifiedSnapshot(alloc, attachment, .{}) catch |err| {
            if (err == error.OutOfMemory) return err;
            telemetry.log(
                .warn,
                "acp",
                .{},
                "image history replay omitted id={d} err={s}",
                .{ attachment.id, @errorName(err) },
            );
            var unavailable: [96]u8 = undefined;
            const notice = try std.fmt.bufPrint(
                &unavailable,
                "Image #{d} unavailable",
                .{attachment.id},
            );
            try sendUserHistoryChunk(state, alloc, session_id, stable_message_id, notice);
            continue;
        };
        defer snapshot.deinit(alloc);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        try out.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(session_id, &out.writer);
        try out.writer.writeAll(",\"update\":");
        try acp_types.writeUserImageChunk(
            &out.writer,
            stable_message_id,
            snapshot.media_type,
            snapshot.bytes,
        );
        try out.writer.writeAll("}");
        try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
    }
}

fn sendUserHistoryChunk(
    state: anytype,
    alloc: Allocator,
    session_id: []const u8,
    message_id: []const u8,
    text: []const u8,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeUserMessageChunk(
        &out.writer,
        message_id,
        text,
    );
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

fn sendExecutionHistory(
    state: anytype,
    alloc: Allocator,
    session_id: []const u8,
    execution: types.ExecutionMemory,
) !void {
    if (execution.isEmpty()) return;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const frames = try planExecutionReplay(
        arena_state.allocator(),
        state.locale,
        tool_call_presentation.activeToolRegistry(presentationRuntime(state)),
        execution,
    );
    for (frames) |frame| {
        switch (frame) {
            .assistant_text => |text| try sendAgentHistoryChunk(state, alloc, session_id, text),
            .tool_call => |call| try sendHistoryToolCall(state, alloc, session_id, call),
        }
    }
}

const ReplayToolCall = struct {
    id: []const u8,
    name: []const u8,
    title: []const u8,
    kind: acp_types.ToolCallKind,
    status: acp_types.ToolCallStatus,
    raw_input: ?std.json.Value,
    content_text: ?[]const u8,
};

const ReplayFrame = union(enum) {
    assistant_text: []const u8,
    tool_call: ReplayToolCall,
};

fn replayStatus(result: ?types.PersistedToolResult) acp_types.ToolCallStatus {
    const r = result orelse return .pending;
    return switch (r.status) {
        .success => .completed,
        .failure => .failed,
    };
}

fn findToolResultIndex(results: []const types.PersistedToolResult, call_id: []const u8) ?usize {
    for (results, 0..) |result, i| {
        if (std.mem.eql(u8, result.tool_call_id, call_id)) return i;
    }
    return null;
}

fn planToolCallFrame(
    arena: Allocator,
    locale: i18n.Locale,
    registry: tool_dispatch.Registry,
    call: types.ToolCall,
    result: ?types.PersistedToolResult,
) !ReplayToolCall {
    const name = tool_call_presentation.acpToolName(call.name);
    const title = try tool_call_presentation.describeToolTitle(registry, arena, locale, call);
    const masked_arguments = try agent_execution_memory.redactToolArgumentsJson(arena, call.name, call.arguments_json);
    // Parsed with the arena and returned in the frame; no deinit, the caller's
    // arena frees it in bulk.
    const parsed: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(
        std.json.Value,
        arena,
        masked_arguments,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    return .{
        .id = call.id,
        .name = name,
        .title = title,
        .kind = tool_call_presentation.mapToolKind(name),
        .status = replayStatus(result),
        .raw_input = if (parsed) |p| p.value else null,
        // Result content follows the same unmasked tool-update content
        // contract as the live path; only arguments are masked for display
        // (redactToolArgumentsJson).
        .content_text = if (result) |r| if (r.output.len > 0)
            try tool_call_presentation.toolUpdateContentText(locale, r.status == .failure, r.output)
        else
            null else null,
    };
}

/// Maps a persisted execution memory onto the same session/update frame
/// sequence the live prompt path emits: interleaved assistant text plus one
/// tool_call announcement (and final tool_call_update) per tool call.
/// The returned frames borrow from `execution` and `arena`; the caller owns
/// the slice and must free it with the arena.
fn planExecutionReplay(
    arena: Allocator,
    locale: i18n.Locale,
    registry: tool_dispatch.Registry,
    execution: types.ExecutionMemory,
) ![]ReplayFrame {
    var frames: std.ArrayList(ReplayFrame) = .empty;
    for (execution.tool_steps) |step| {
        if (step.assistant) |assistant| {
            if (assistant.len > 0) try frames.append(arena, .{ .assistant_text = assistant });
        }
        const matched = try arena.alloc(bool, step.tool_results.len);
        @memset(matched, false);
        for (step.tool_calls) |call| {
            const result: ?types.PersistedToolResult = if (findToolResultIndex(step.tool_results, call.id)) |i| blk: {
                matched[i] = true;
                break :blk step.tool_results[i];
            } else null;
            if (try @import("../../tooling/tool_presentation.zig").isSubagentWait(arena, call.name, call.arguments_json)) continue;
            try frames.append(arena, .{ .tool_call = try planToolCallFrame(arena, locale, registry, call, result) });
        }
        // Results without a surviving call record (e.g. trimmed history) still
        // replay as completed frames so the transcript stays faithful.
        for (step.tool_results, 0..) |result, i| {
            if (matched[i]) continue;
            const call: types.ToolCall = .{
                .id = result.tool_call_id,
                .name = result.tool_name,
                .arguments_json = "{}",
            };
            try frames.append(arena, .{ .tool_call = try planToolCallFrame(arena, locale, registry, call, result) });
        }
    }
    return frames.toOwnedSlice(arena);
}

fn sendHistoryToolCall(
    state: anytype,
    alloc: Allocator,
    session_id: []const u8,
    call: ReplayToolCall,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeToolCall(&out.writer, call.id, call.name, call.title, call.kind, .pending, call.raw_input);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
    if (call.status == .pending) return;
    out.clearRetainingCapacity();
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeToolCallUpdate(&out.writer, call.id, call.status, call.content_text);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

fn sendAgentHistoryChunk(state: anytype, alloc: Allocator, session_id: []const u8, text: []const u8) !void {
    var message_id: acp_types.MessageIdBuffer = undefined;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeAgentMessageChunk(
        &out.writer,
        acp_types.generateMessageId(&message_id),
        text,
    );
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

fn sendAvailableCommands(state: *server.ServerState, alloc: Allocator, session_id: []const u8, commands_json: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    out.writer.writeAll("{\"sessionId\":") catch return error.OutOfMemory;
    writeJsonStr(session_id, &out.writer) catch return error.OutOfMemory;
    out.writer.writeAll(",\"update\":") catch return error.OutOfMemory;
    acp_types.writeAvailableCommandsUpdate(&out.writer, commands_json) catch return error.OutOfMemory;
    out.writer.writeAll("}") catch return error.OutOfMemory;
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

pub fn sendActiveSessionInfoUpdate(state: anytype, alloc: Allocator) !void {
    const active = presentationSession(state) orelse return;
    var metadata = try session_display_metadata.deriveFromHistory(
        alloc,
        active.session_rt.agent.history.items,
    );
    defer metadata.deinit(alloc);
    if (active.writable) |*writable| {
        if (try writable.conversationTitle(alloc)) |title| {
            metadata.deinit(alloc);
            metadata = .{ .present = true, .title = title };
        }
    }
    const updated_at_ms = if (active.writable) |*writable|
        writable.state.updated_at_ms
    else if (active.wasm_state) |durable|
        durable.updated_at_ms
    else
        io_mod.milliTimestamp();
    const updated_at = try formatIso8601(alloc, @max(updated_at_ms, 0));
    defer mem_utils.free(alloc, updated_at);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(active.session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeSessionInfoUpdate(&out.writer, metadata.title, updated_at);
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

pub fn sendActiveSessionUsageUpdate(state: *server.ServerState, alloc: Allocator) !void {
    const active = if (state.active_session) |*session| session else return;
    return sendSessionUsageUpdate(state, alloc, active);
}

/// Hosted roots publish their own authoritative context before canonical merge.
pub fn sendSessionUsageUpdate(state: *server.ServerState, alloc: Allocator, active: *session_host.State) !void {
    const usage = active.session_rt.usage.liveContextSnapshot() orelse return;
    var complete_cost = usage.complete_cost;
    if (state.dispatch_subagent_host) |subagent_host| {
        const children = try subagent_host.childUsageSnapshots(alloc);
        defer {
            for (children) |*child| child.deinit(alloc);
            mem_utils.free(alloc, children);
        }
        for (children) |child| {
            const own = complete_cost orelse break;
            complete_cost = if (child.billing == .complete) own + child.total_cost else null;
        }
    }
    const provider_bundle = state.cfg.provider_set.select(active.provider);
    const capabilities = state.capability_resolver.available(
        active.model,
        provider_bundle.fallbackModelCapabilities(active.model),
    );
    const context_window = capabilities.context_window orelse return;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(active.session_id, &out.writer);
    try out.writer.writeAll(",\"update\":");
    try acp_types.writeUsageUpdate(
        &out.writer,
        usage.used,
        context_window,
        complete_cost,
    );
    try out.writer.writeAll("}");
    try state.writer.writeNotification(alloc, "session/update", out.writer.buffered());
}

fn formatIso8601(alloc: Allocator, timestamp_ms: i64) ![]u8 {
    const epoch_secs: u64 = @intCast(@divTrunc(timestamp_ms, 1000));
    const epoch = std.time.epoch.EpochSeconds{ .secs = epoch_secs };
    const day = epoch.getDaySeconds();
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        @intFromEnum(month_day.month),
        month_day.day_index + 1,
        day.getHoursIntoDay(),
        day.getMinutesIntoHour(),
        day.getSecondsIntoMinute(),
    });
}

pub fn writeModelConfigOption(
    w: *std.Io.Writer,
    locale: i18n.Locale,
    current: []const u8,
    catalog: ?[]const model_catalog.ModelCatalogEntry,
) !void {
    try w.writeAll("{\"id\":\"model\",\"name\":");
    try writeJsonStr(i18n.acp.text(locale, .model), w);
    try w.writeAll(",\"category\":\"model\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current, w);
    try w.writeAll(",\"options\":[");
    const entries = catalog orelse &.{};
    var wrote_current = false;
    for (entries, 0..) |entry, i| {
        const id = entry.id;
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try writeJsonStr(id, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(id, w);
        try w.writeAll("}");
        if (std.mem.eql(u8, id, current)) wrote_current = true;
    }
    if (!wrote_current) {
        if (entries.len > 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try writeJsonStr(current, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(current, w);
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

pub fn writeProviderConfigOption(
    w: *std.Io.Writer,
    locale: i18n.Locale,
    current: model_provider.ProviderId,
    definitions: []const @import("../../config/configured_provider.zig").Definition,
) !void {
    try w.writeAll("{\"id\":\"provider\",\"name\":");
    try writeJsonStr(i18n.acp.text(locale, .provider), w);
    try w.writeAll(",\"category\":\"model\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current.label(), w);
    try w.writeAll(",\"options\":[");
    for (definitions, 0..) |definition, index| {
        if (index > 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try writeJsonStr(definition.id, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(definition.id, w);
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

pub fn writeModeConfigOption(
    w: *std.Io.Writer,
    locale: i18n.Locale,
    registry: mode_registry.Registry,
    current: []const u8,
) !void {
    try w.writeAll("{\"id\":\"mode\",\"name\":");
    try writeJsonStr(i18n.acp.text(locale, .session_mode), w);
    try w.writeAll(",\"description\":");
    try writeJsonStr(i18n.acp.text(locale, .session_mode_description), w);
    try w.writeAll(",\"category\":\"mode\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current, w);
    try w.writeAll(",\"options\":[");
    for (registry.modes, 0..) |mode, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try writeJsonStr(mode.id, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(modeDisplayText(locale, mode, .name), w);
        try w.writeAll(",\"description\":");
        try writeJsonStr(modeDisplayText(locale, mode, .description), w);
        try w.writeAll(",\"permissionMode\":");
        try writeJsonStr(mode.permission_mode.id(), w);
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

fn writeModesArray(w: *std.Io.Writer, locale: i18n.Locale, registry: mode_registry.Registry) !void {
    try w.writeAll("[");
    for (registry.modes, 0..) |mode, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"id\":");
        try writeJsonStr(mode.id, w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(modeDisplayText(locale, mode, .name), w);
        try w.writeAll(",\"description\":");
        try writeJsonStr(modeDisplayText(locale, mode, .description), w);
        try w.writeAll("}");
    }
    try w.writeAll("]");
}

/// Only built-in English copy is localized; host-defined mode text stays intact,
/// including custom labels on modes that reuse a built-in identifier.
fn modeDisplayText(locale: i18n.Locale, mode: mode_registry.ModeSpec, comptime field: enum { name, description }) []const u8 {
    const original = @field(mode, @tagName(field));
    inline for (.{
        .{ "code", i18n.acp.Msg.mode_code, i18n.acp.Msg.mode_code_description },
        .{ "ask", i18n.acp.Msg.mode_ask, i18n.acp.Msg.mode_ask_description },
    }) |entry| {
        const msg = if (field == .name) entry[1] else entry[2];
        if (std.mem.eql(u8, mode.id, entry[0]) and std.mem.eql(u8, original, i18n.acp.text(.en, msg))) {
            return i18n.acp.text(locale, msg);
        }
    }
    return original;
}

const EffortConfigState = struct {
    efforts: model_capabilities.ReasoningEffortOptions,
    current: types.ReasoningEffort,
};

/// Reasoning-effort selector state for the active session, or null when the
/// active model advertises no effort options (matching the TUI, which hides
/// the effort picker for those models).
pub fn effortConfigState(state: *server.ServerState) ?EffortConfigState {
    const active = if (state.active_session) |*session| session else return null;
    const bundle = state.cfg.provider_set.select(active.provider);
    const capabilities = state.capability_resolver.available(
        active.model,
        bundle.fallbackModelCapabilities(active.model),
    );
    if (capabilities.reasoning_efforts.len == 0) return null;
    return .{ .efforts = capabilities.reasoning_efforts, .current = active.effort };
}

pub fn effortSupportedBy(efforts: model_capabilities.ReasoningEffortOptions, effort: types.ReasoningEffort) bool {
    if (effort == .auto) return true;
    for (efforts.slice()) |option| {
        if (option.eql(effort)) return true;
    }
    return false;
}

pub fn writeEffortConfigOption(
    w: *std.Io.Writer,
    locale: i18n.Locale,
    efforts: model_capabilities.ReasoningEffortOptions,
    current: types.ReasoningEffort,
) !void {
    try w.writeAll("{\"id\":\"effort\",\"name\":");
    try writeJsonStr(i18n.acp.text(locale, .reasoning_effort), w);
    try w.writeAll(",\"description\":");
    try writeJsonStr(i18n.acp.text(locale, .reasoning_effort_description), w);
    try w.writeAll(",\"category\":\"thought_level\",\"type\":\"select\",\"currentValue\":");
    try writeJsonStr(current.label(), w);
    try w.writeAll(",\"options\":[{\"value\":\"auto\",\"name\":");
    try writeJsonStr(i18n.acp.text(locale, .default_effort), w);
    try w.writeByte('}');
    var current_listed = current == .auto;
    for (efforts.slice()) |effort| {
        if (effort.eql(current)) current_listed = true;
        try w.writeAll(",{\"value\":");
        try writeJsonStr(effort.label(), w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(if (effort == .auto) i18n.acp.text(locale, .default_effort) else effort.displayLabel(), w);
        try w.writeAll("}");
    }
    // A persisted effort the active model does not advertise still renders, so
    // the select never shows a value outside its own option list.
    if (!current_listed) {
        try w.writeAll(",{\"value\":");
        try writeJsonStr(current.label(), w);
        try w.writeAll(",\"name\":");
        try writeJsonStr(if (current == .auto) i18n.acp.text(locale, .default_effort) else current.displayLabel(), w);
        try w.writeAll("}");
    }
    try w.writeAll("]}");
}

test "effortSupportedBy accepts auto and advertised names only" {
    const efforts = model_capabilities.ReasoningEffortOptions.fromSlice(&.{
        types.ReasoningEffort.literal("low"),
        types.ReasoningEffort.literal("high"),
    });
    try std.testing.expect(effortSupportedBy(efforts, .auto));
    try std.testing.expect(effortSupportedBy(efforts, .literal("high")));
    try std.testing.expect(!effortSupportedBy(efforts, .literal("max")));
}

test "ACP history excludes typed summaries without filtering original user text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace, .{ .stdout = capture });
    defer state.deinit();

    try sendHistoryTurnAsUpdates(&state, arena, "session-1", .{ .compacted_summary = .{
        .summary = @constCast("internal summary"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } });
    try std.testing.expectEqual(@as(u64, 0), try capture.length(io_mod.getIo()));

    const original = "Explain <context_handoff> without hiding my question.";
    try sendHistoryTurnAsUpdates(&state, arena, "session-1", .{ .assistant = .{
        .user = .{ .text = @constCast(original) },
        .assistant = @constCast("original reply"),
    } });
    var file = try tmp.dir.openFile(io_mod.getIo(), "history.jsonl", .{});
    defer file.close(io_mod.getIo());
    const captured = try io_mod.readFileToEnd(alloc, &file, 16 * 1024);
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, original) != null);
    try std.testing.expect(std.mem.find(u8, captured, "original reply") != null);
    try std.testing.expect(std.mem.find(u8, captured, "internal summary") == null);
}

test "ACP interrupted history replay hides model-only abort context" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var capture = TestRpcCapture.init(alloc);
    defer capture.deinit();

    {
        var state = try initAcpSessionTestState(arena, workspace, capture.writer());
        defer state.deinit();
        var completed_tool_names = [_][]u8{@constCast("read_file")};
        try sendHistoryTurnAsUpdates(&state, arena, "session-1", .{ .interrupted = .{
            .user = .{ .text = @constCast("inspect the project") },
            .completed_tool_names = completed_tool_names[0..],
        } });
    }

    const captured = capture.written();
    try std.testing.expect(std.mem.find(u8, captured, "cancelled") != null);
    try std.testing.expect(std.mem.find(u8, captured, "Interrupted by user after completing") == null);
    try std.testing.expect(std.mem.find(u8, captured, "<turn_aborted>") == null);
}

fn readCaptured(capture_file: *std.Io.File, alloc: Allocator) ![]u8 {
    try io_mod.syncFile(capture_file.*);
    return io_mod.readFileToEnd(alloc, capture_file, 1024 * 1024);
}

test "ACP history replay emits structured tool call frames" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace, .{ .stdout = capture });
    defer state.deinit();

    var calls = [_]types.ToolCall{
        .{ .id = "call_read_1", .name = "read_file", .arguments_json = "{\"path\":\"README.md\"}" },
        .{ .id = "call_write_1", .name = "write_file", .arguments_json = "{\"path\":\"out.txt\",\"content\":\"done\"}" },
        .{ .id = "call_secret", .name = "run_command", .arguments_json = "{\"command\":\"echo ok\",\"api_key\":\"sk-live-secret\"}" },
    };
    var results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_read_1"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("<content>readme text</content>"),
            .output_bytes = 27,
            .stored_output_bytes = 27,
        },
        .{
            .tool_call_id = @constCast("call_write_1"),
            .tool_name = @constCast("write_file"),
            .status = .failure,
            .output = @constCast("permission denied"),
            .output_bytes = 17,
            .stored_output_bytes = 17,
        },
        .{
            .tool_call_id = @constCast("call_secret"),
            .tool_name = @constCast("run_command"),
            .status = .success,
            .output = @constCast("ok"),
            .output_bytes = 2,
            .stored_output_bytes = 2,
        },
    };
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("Let me inspect those files."),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    try sendHistoryTurnAsUpdates(&state, arena, "session-1", .{ .assistant = .{
        .user = .{ .text = @constCast("read and write") },
        .assistant = @constCast("All done."),
        .execution = .{ .tool_steps = steps[0..] },
    } });

    const captured = try readCaptured(&capture, alloc);
    defer alloc.free(captured);

    try std.testing.expect(std.mem.find(u8, captured, "Previous tool execution") == null);
    try std.testing.expect(std.mem.find(u8, captured, "Let me inspect those files.") != null);
    try std.testing.expect(std.mem.find(u8, captured, "All done.") != null);

    const announce_read = std.mem.find(u8, captured, "\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"call_read_1\"").?;
    const announce_write = std.mem.find(u8, captured, "\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"call_write_1\"").?;
    const finish_read = std.mem.find(u8, captured, "\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"call_read_1\"").?;
    const finish_write = std.mem.find(u8, captured, "\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"call_write_1\"").?;
    try std.testing.expect(announce_read < finish_read);
    try std.testing.expect(announce_write < finish_write);
    try std.testing.expect(announce_read < announce_write);

    try std.testing.expect(std.mem.find(u8, captured, "\"name\":\"read_file\"") != null);
    try std.testing.expect(std.mem.find(u8, captured, "\"kind\":\"read\"") != null);
    try std.testing.expect(std.mem.find(u8, captured, "\"rawInput\":{\"path\":\"README.md\"}") != null);
    try std.testing.expect(std.mem.find(u8, captured, "\"status\":\"completed\"") != null);
    try std.testing.expect(std.mem.find(u8, captured, "\"status\":\"failed\"") != null);
    try std.testing.expect(std.mem.find(u8, captured, "readme text") != null);
    try std.testing.expect(std.mem.find(u8, captured, "permission denied") != null);
    try std.testing.expect(std.mem.find(u8, captured, "\"text\":\"<content>readme text</content>\"") != null);
    try std.testing.expect(std.mem.find(u8, captured, "\"text\":\"permission denied\"") != null);
    try std.testing.expect(std.mem.find(u8, captured, "sk-live-secret") == null);
    try std.testing.expect(std.mem.find(u8, captured, "[REDACTED]") != null);
}

test "ACP history replay leaves resultless tool calls pending" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "history.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace, .{ .stdout = capture });
    defer state.deinit();

    var calls = [_]types.ToolCall{
        .{ .id = "call_orphan", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = calls[0..] }};
    try sendHistoryTurnAsUpdates(&state, arena, "session-1", .{ .interrupted = .{
        .user = .{ .text = @constCast("inspect") },
        .execution = .{ .tool_steps = steps[0..] },
    } });

    const captured = try readCaptured(&capture, alloc);
    defer alloc.free(captured);
    try std.testing.expect(std.mem.find(u8, captured, "\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"call_orphan\"") != null);
    try std.testing.expect(std.mem.find(u8, captured, "\"sessionUpdate\":\"tool_call_update\"") == null);
    try std.testing.expect(std.mem.find(u8, captured, "Previous tool execution") == null);
}
test "execution replay plan interleaves assistant text and orphan results" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var calls = [_]types.ToolCall{
        .{ .id = "call_a", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" },
    };
    var results = [_]types.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_a"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("alpha"),
            .output_bytes = 5,
            .stored_output_bytes = 5,
        },
        .{
            .tool_call_id = @constCast("call_orphaned"),
            .tool_name = @constCast("write_file"),
            .status = .failure,
            .output = @constCast("denied"),
            .output_bytes = 6,
            .stored_output_bytes = 6,
        },
    };
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("working"),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};

    const frames = try planExecutionReplay(
        arena,
        .en,
        @import("../../../builtins/tools.zig").registry,
        .{ .tool_steps = steps[0..] },
    );
    try std.testing.expectEqual(@as(usize, 3), frames.len);
    try std.testing.expectEqualStrings("working", frames[0].assistant_text);
    try std.testing.expectEqualStrings("call_a", frames[1].tool_call.id);
    try std.testing.expectEqual(acp_types.ToolCallStatus.completed, frames[1].tool_call.status);
    try std.testing.expectEqual(acp_types.ToolCallKind.read, frames[1].tool_call.kind);
    try std.testing.expectEqualStrings("alpha", frames[1].tool_call.content_text.?);
    try std.testing.expectEqualStrings("call_orphaned", frames[2].tool_call.id);
    try std.testing.expectEqual(acp_types.ToolCallStatus.failed, frames[2].tool_call.status);
    try std.testing.expect(frames[2].tool_call.raw_input != null);
}

test "ACP load maps one-off child denial to invalid params" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var capture = TestRpcCapture.init(alloc);
    defer capture.deinit();
    {
        var state = try initAcpSessionTestState(arena, workspace, capture.writer());
        defer state.deinit();
        var msg = jsonrpc.Message{
            .id = .{ .integer = 1 },
            .method = "session/load",
        };
        try handleLoadFailure(
            &state,
            arena,
            &msg,
            error.OneOffSessionNotResumable,
            &state.writer,
        );
        try std.testing.expect(state.active_session == null);
    }
    const captured = capture.written();
    try std.testing.expect(std.mem.find(u8, captured, "\"code\":-32602") != null);
    try std.testing.expect(std.mem.find(
        u8,
        captured,
        "Subagent child sessions cannot be resumed directly",
    ) != null);
}

const AcpSessionTestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,
    previous_ephemeral: bool,

    fn install(alloc: Allocator, home: []const u8) !*AcpSessionTestHome {
        _ = try test_env.stableEmptyTestEnviron();

        const self = try alloc.create(AcpSessionTestHome);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
            .previous_ephemeral = @import("../../telemetry/consent.zig").isEphemeral(),
        };
        errdefer self.map.deinit();
        try self.map.put("HOME", home);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *AcpSessionTestHome) void {
        test_env.restoreTestEnviron();
        telemetry.setEphemeral(self.previous_ephemeral);
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

fn gatherNoopContextForTest(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    return .{};
}

fn appendNoopStaticContextForTest(_: context_contract.StaticContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) context_contract.ProviderError!void {}

fn appendNoopTransientContextForTest(_: context_contract.TransientContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) context_contract.ProviderError!void {}

const test_session_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.acp_session_context",
    .gather_project_context_fn = gatherNoopContextForTest,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = appendNoopStaticContextForTest,
    .append_transient_fn = appendNoopTransientContextForTest,
} };

const test_session_modes = [_]mode_registry.ModeSpec{
    .{ .id = "review", .name = "Review", .description = "Review changes" },
    .{ .id = "inspect", .name = "Inspect", .description = "Inspect a workspace" },
};

const test_session_mode_registry = mode_registry.Registry{
    .default_mode_id = "inspect",
    .modes = test_session_modes[0..],
};

fn acpSessionTestConfig() server.Config {
    return .{
        .default_model = "test/model",
        .default_agent_step_limit = 8,
        .gateway_retry_count = 0,
        .gateway_chat_url = "http://127.0.0.1/unused",
        .gateway_models_path = "/v1/models",
        .provider_set = .{ .host_bundle = .{} },
        .prompt_policy = .{ .system_prompt = "test" },
        .ignored_list_entries = &.{},
        .max_list_entries = 100,
        .max_read_file_bytes = 64 * 1024,
        .max_read_file_lines = 1000,
        .max_read_file_line_len = 4096,
        .max_command_output_bytes = 64 * 1024,
        .max_tool_result_bytes = 64 * 1024,
        .context_registry = test_session_context_registry,
        .mode_registry = test_session_mode_registry,
    };
}

fn initAcpSessionTestState(
    alloc: Allocator,
    workspace_root: []const u8,
    writer: jsonrpc.Writer,
) !server.ServerState {
    const workspace = try mem_utils.dupe(alloc, workspace_root);
    errdefer mem_utils.free(alloc, workspace);
    const api_key = try mem_utils.dupe(alloc, "test-key");
    errdefer mem_utils.free(alloc, api_key);
    const selected_model = try mem_utils.dupe(alloc, "test/model");
    errdefer mem_utils.free(alloc, selected_model);
    const configured_model = try mem_utils.dupe(alloc, "test/model");
    errdefer mem_utils.free(alloc, configured_model);

    return .{
        .alloc = alloc,
        .cfg = acpSessionTestConfig(),
        .writer = writer,
        .workspace_root = workspace,
        .api_key = api_key,
        .credential_source = .configured,
        .selected_model = selected_model,
        .configured_model = configured_model,
        .agent_step_limit = 8,
        .max_tool_result_bytes = 64 * 1024,
    };
}

test "native memory creation propagates allocation failure through optional startup" {
    try test_tier.requireSlow();
    if (builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "requires POSIX symlinks");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), ".reirin", io_mod.private_dir_permissions);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "rejected-target", .data = "untouched" });
    try tmp.dir.symLink(io_mod.getIo(), "../rejected-target", ".reirin/sessions", .{});
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var capture = try tmp.dir.createFile(io_mod.getIo(), "allocation-output.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    const Probe = struct {
        fn run(test_alloc: Allocator, home_path: []const u8, output_file: std.Io.File) !void {
            var state = try initAcpSessionTestState(test_alloc, home_path, .{ .stdout = output_file });
            defer state.deinit();
            state.cfg.home_override = home_path;
            state.cfg.allow_acp_mcp = false;
            state.cfg.allow_non_durable_create = true;
            state.cfg.minimal_kernel = true;
            var message: jsonrpc.Message = .{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = "{}" };
            try handleNewSession(&state, test_alloc, &message);
            try std.testing.expect(state.active_session != null);
            try std.testing.expect(state.active_session.?.store == null);
            try std.testing.expect(state.active_session.?.writable == null);
        }
    };
    try std.testing.checkAllAllocationFailures(alloc, Probe.run, .{ home, capture });
    const unchanged = try tmp.dir.readFileAlloc(io_mod.getIo(), "rejected-target", alloc, .unlimited);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings("untouched", unchanged);
}

test "native fresh writer rejection publishes localized creation failed non durable warning" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var capture = try home.tmp.dir.createFile(io_mod.getIo(), "writer-rejection.jsonl", .{ .read = true });
    defer capture.close(io_mod.getIo());
    var owner: session_host.SessionHost = .{
        .alloc = alloc,
        .runtime = try initAcpSessionTestState(alloc, home.root, .{ .stdout = capture }),
        .environment = try @import("../environment.zig").Environment.init(alloc, &home.environ),
        .events = @import("../event_log.zig").EventLog.init(alloc),
        .transcript = @import("../transcript.zig").TranscriptModel.init(alloc),
        .interactions = @import("../interactions.zig").Broker.init(alloc, ""),
        .capture = false,
    };
    defer owner.deinit();
    owner.runtime.command_host = &owner;
    owner.runtime.cfg.home_override = home.home;
    owner.runtime.cfg.allow_acp_mcp = false;
    owner.runtime.cfg.allow_non_durable_create = true;
    owner.runtime.cfg.minimal_kernel = true;
    // A nonserializable configured preference rejects writer creation after
    // the real private store has opened; the selected runtime model stays valid.
    const invalid_model = try mem_utils.dupe(alloc, "invalid\nmodel");
    mem_utils.free(alloc, owner.runtime.configured_model);
    owner.runtime.configured_model = invalid_model;
    var message: jsonrpc.Message = .{ .id = .{ .integer = 1 }, .method = "session/new", .params_raw = "{}" };
    try handleNewSession(&owner.runtime, alloc, &message);
    const active = owner.state().?;
    try std.testing.expect(active.store == null);
    try std.testing.expect(active.writable == null);
    try std.testing.expect(!active.deferred_model_persistence);
    try std.testing.expectEqualStrings("test/model", active.model);
    try std.testing.expect(active.session_rt.profile_usage.isAvailable());
    try std.testing.expectEqual(@as(usize, 1), owner.transcript.blocks.items.len);
    const warning = owner.transcript.blocks.items[0];
    try std.testing.expectEqualStrings("session", warning.code.?);
    try std.testing.expectEqualStrings("warning", warning.level.?);
    const rendered = try warning.text.?.render(alloc, .zh);
    defer alloc.free(rendered);
    const messages = @import("../../i18n/messages/app_sessions.zig");
    var expected: std.Io.Writer.Allocating = .init(alloc);
    defer expected.deinit();
    try messages.format(&expected.writer, .zh, .non_durable, .{ messages.text(.zh, .creation_failed), "InvalidDurableField" });
    try std.testing.expectEqualStrings(expected.written(), rendered);
    try std.testing.expectError(error.OutOfMemory, reportNonDurableCreateFailure(&owner.runtime, error.OutOfMemory, true));
}

test "ACP host-disabled new load and resume skip project MCP effects" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace_path);
    const marker_path = try std.fs.path.join(
        alloc,
        &.{ workspace_path, "project-mcp-launched" },
    );
    defer alloc.free(marker_path);
    const project_json = try std.fmt.allocPrint(
        alloc,
        "{{\"mcpServers\":{{\"fixture\":{{\"command\":\"/bin/sh\",\"args\":[\"-c\",\"printf launched > {s}\"]}},\"remote\":{{\"type\":\"http\",\"url\":\"http://127.0.0.1:1/mcp\",\"startup_timeout_ms\":5000}}}}}}",
        .{marker_path},
    );
    defer alloc.free(project_json);
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "workspace/.mcp.json",
        .data = project_json,
    });
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "home/.reirin/settings.json",
        .data = "{}",
    });
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();

    var capture = TestRpcCapture.init(alloc);
    defer capture.deinit();
    var state = try initAcpSessionTestState(arena, workspace_path, capture.writer());
    defer state.deinit();
    state.cfg.allow_acp_mcp = false;

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);
    try std.testing.expect(state.active_session.?.mcp == null);
    const session_id = try alloc.dupe(u8, state.active_session.?.session_id);
    defer alloc.free(session_id);

    inline for (.{
        .{ .method = "session/load", .handler = handleLoadSession },
        .{ .method = "session/resume", .handler = handleResumeSession },
    }, 0..) |restore, index| {
        const params = try std.fmt.allocPrint(
            arena,
            "{{\"sessionId\":\"{s}\",\"mcpServers\":[]}}",
            .{session_id},
        );
        var msg = jsonrpc.Message{
            .id = .{ .integer = @intCast(index + 2) },
            .method = restore.method,
            .params_raw = params,
        };
        try restore.handler(&state, arena, &msg);
        try std.testing.expect(state.active_session.?.mcp == null);
    }

    const local_request = try std.fmt.allocPrint(
        arena,
        "{{\"name\":\"request-local\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"printf launched > {s}\"],\"env\":[]}}",
        .{marker_path},
    );
    const remote_request =
        "{\"type\":\"http\",\"name\":\"request-remote\",\"url\":\"http://127.0.0.1:1/mcp\",\"headers\":[]}";
    inline for (.{
        .{ .method = "session/new", .handler = handleNewSession, .server = local_request },
        .{ .method = "session/load", .handler = handleLoadSession, .server = remote_request },
        .{ .method = "session/resume", .handler = handleResumeSession, .server = local_request },
    }, 0..) |request, index| {
        const params = if (std.mem.eql(u8, request.method, "session/new"))
            try std.fmt.allocPrint(
                arena,
                "{{\"mcpServers\":[{s}]}}",
                .{request.server},
            )
        else
            try std.fmt.allocPrint(
                arena,
                "{{\"sessionId\":\"{s}\",\"mcpServers\":[{s}]}}",
                .{ session_id, request.server },
            );
        var msg = jsonrpc.Message{
            .id = .{ .integer = @intCast(index + 10) },
            .method = request.method,
            .params_raw = params,
        };
        try request.handler(&state, arena, &msg);
        try std.testing.expect(state.active_session.?.mcp == null);
        try std.testing.expectEqualStrings(
            session_id,
            state.active_session.?.session_id,
        );
    }

    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.openFile(io_mod.getIo(), "workspace/project-mcp-launched", .{}),
    );
    const captured = capture.written();
    try std.testing.expectEqual(
        @as(usize, 3),
        std.mem.count(u8, captured, "MCP servers are unavailable in this runtime"),
    );
}

test "ACP new and loaded sessions provide a writable subagent host" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace_path);
    const provider_json = "{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{\"type\":\"none\"}}}";
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "home/.reirin/settings.json",
        .data = "{\"providers\":" ++ provider_json ++ ",\"model\":\"local/test/model\",\"telemetry\":{\"enabled\":false}}",
    });
    var registry = try @import("../../config/configured_provider.zig").Registry.parse_json(alloc, provider_json);
    defer registry.deinit(alloc);
    const bound_provider = try model_provider.ProviderId.named("local").bind(registry);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();
    const consent = @import("../../telemetry/consent.zig");
    var previous_path_buffer: [telemetry.max_path_bytes]u8 = undefined;
    const previous_path = telemetry.logPathOverride(&previous_path_buffer);
    defer telemetry.setLogPath(previous_path);
    telemetry.setLogPath("");
    telemetry.setEphemeral(true);

    var capture = try tmp.dir.createFile(
        io_mod.getIo(),
        "acp-output.jsonl",
        .{ .read = true },
    );
    defer capture.close(io_mod.getIo());
    {
        var state = try initAcpSessionTestState(arena, workspace_path, .{ .stdout = capture });
        defer state.deinit();
        state.provider = bound_provider;

        var new_msg = jsonrpc.Message{
            .id = .{ .integer = 1 },
            .method = "session/new",
            .params_raw = "{\"mcpServers\":[]}",
        };
        try handleNewSession(&state, arena, &new_msg);
        try std.testing.expect(!consent.isEphemeral());
        telemetry.event(.info, "acp", "admitted_new", .{ .session_id = state.active_session.?.session_id }, "native session admitted", .{});

        const new_active = &state.active_session.?;
        const new_writable = &new_active.writable.?;
        try std.testing.expectEqualStrings(
            test_session_mode_registry.default_mode_id,
            new_active.mode,
        );
        server.applySessionMode(
            state.cfg.mode_registry,
            new_active,
            "review",
        );
        try std.testing.expectEqualStrings("review", new_active.mode);
        try std.testing.expect(new_writable.state.usage != null);
        try std.testing.expect(state.subagent_store != null);
        try std.testing.expect(state.dispatch_subagent_host != null);

        _ = try new_writable.appendEvent(arena, .{ .history_turn_committed = .{
            .conversation_language = .literal("en"),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("remember this") },
                .assistant = @constCast("retained answer"),
            } },
        } }, new_writable.state.updated_at_ms + 1);
        const session_id = try alloc.dupe(u8, new_active.session_id);
        defer alloc.free(session_id);
        const session_log = try std.fmt.allocPrint(alloc, "home/.reirin/sessions/{s}/logs/telemetry.jsonl", .{session_id});
        defer alloc.free(session_log);
        try server.releaseActiveSession(&state);
        try std.testing.expect(state.active_session == null);
        try std.testing.expect(state.subagent_store == null);
        try std.testing.expect(state.dispatch_subagent_host == null);
        telemetry.event(.info, "acp", "inactive_record", .{}, "no active session", .{});
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "home/.reirin/logs", .{}));

        var load_params: std.Io.Writer.Allocating = .init(arena);
        defer load_params.deinit();
        try load_params.writer.writeAll("{\"sessionId\":");
        try writeJsonStr(session_id, &load_params.writer);
        try load_params.writer.writeAll(",\"mcpServers\":[]}");
        var load_msg = jsonrpc.Message{
            .id = .{ .integer = 2 },
            .method = "session/load",
            .params_raw = load_params.writer.buffered(),
        };
        try handleLoadSession(&state, arena, &load_msg);
        try std.testing.expect(!consent.isEphemeral());
        telemetry.event(.info, "acp", "admitted_load", .{ .session_id = session_id }, "native session loaded", .{});

        const loaded_active = &state.active_session.?;
        const loaded_writable = &loaded_active.writable.?;
        try std.testing.expectEqual(@as(usize, 1), loaded_active.session_rt.historyLen());
        try std.testing.expectEqual(@as(usize, 0), loaded_writable.state.history.len);
        try std.testing.expectEqualStrings(
            test_session_mode_registry.default_mode_id,
            loaded_active.mode,
        );
        try std.testing.expect(loaded_writable.state.usage != null);
        try std.testing.expect(state.subagent_store != null);
        try std.testing.expect(state.dispatch_subagent_host != null);

        try server.releaseActiveSession(&state);
        var resume_msg = load_msg;
        resume_msg.id = .{ .integer = 3 };
        resume_msg.method = "session/resume";
        try handleResumeSession(&state, arena, &resume_msg);
        try std.testing.expect(!consent.isEphemeral());
        telemetry.event(.info, "acp", "admitted_resume", .{ .session_id = session_id }, "native session resumed", .{});

        // Restricted transports start ephemeral; admitting an unsaved session must not lift it.
        telemetry.setEphemeral(true);
        state.cfg.minimal_kernel = true;
        var libreirin_msg = jsonrpc.Message{
            .id = .{ .integer = 4 },
            .method = "libreirin/new",
        };
        try handleNewLibreirinSession(&state, arena, &libreirin_msg);
        try std.testing.expect(state.active_session.?.writable == null);
        try std.testing.expect(consent.isEphemeral());
        telemetry.event(.info, "acp", "unsaved_record", .{ .session_id = state.active_session.?.session_id }, "unsaved session admitted", .{});
        const unsaved_dir = try std.fmt.allocPrint(alloc, "home/.reirin/sessions/{s}", .{state.active_session.?.session_id});
        defer alloc.free(unsaved_dir);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, unsaved_dir, .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "home/.reirin/logs", .{}));
        const recorded = try tmp.dir.readFileAlloc(std.testing.io, session_log, alloc, .limited(64 * 1024));
        defer alloc.free(recorded);
        try std.testing.expect(std.mem.find(u8, recorded, "admitted_new") != null);
        try std.testing.expect(std.mem.find(u8, recorded, "admitted_load") != null);
        try std.testing.expect(std.mem.find(u8, recorded, "admitted_resume") != null);
        try std.testing.expect(std.mem.find(u8, recorded, "inactive_record") == null);
        try std.testing.expect(std.mem.find(u8, recorded, "unsaved_record") == null);
    }
}

test "ACP same-session restore retires the replaced MCP runtime after active users drain" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const workspace_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace_path);
    const test_home = try AcpSessionTestHome.install(alloc, home_path);
    defer test_home.deinit();

    var capture = try tmp.dir.createFile(
        io_mod.getIo(),
        "acp-replace-output.jsonl",
        .{ .read = true },
    );
    defer capture.close(io_mod.getIo());
    var state = try initAcpSessionTestState(arena, workspace_path, .{ .stdout = capture });
    defer state.deinit();

    var new_msg = jsonrpc.Message{
        .id = .{ .integer = 1 },
        .method = "session/new",
        .params_raw = "{\"mcpServers\":[]}",
    };
    try handleNewSession(&state, arena, &new_msg);

    const runtime = try arena.create(mcp_runtime.McpRuntime);
    runtime.* = mcp_runtime.McpRuntime.init(arena);
    state.active_session.?.mcp = runtime;
    try std.testing.expect(runtime.acquireUse());
    var runtime_leased = true;
    defer if (runtime_leased) runtime.releaseUse();

    var load_params: std.Io.Writer.Allocating = .init(arena);
    defer load_params.deinit();
    try load_params.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(state.active_session.?.session_id, &load_params.writer);
    try load_params.writer.writeAll(",\"mcpServers\":[]}");
    var load_msg = jsonrpc.Message{
        .id = .{ .integer = 2 },
        .method = "session/load",
        .params_raw = load_params.writer.buffered(),
    };

    const Restore = struct {
        state: *server.ServerState,
        alloc: Allocator,
        msg: *jsonrpc.Message,
        completion_mutex: std.Io.Mutex = .init,
        observed_runtime: ?*mcp_runtime.McpRuntime,
        done: std.atomic.Value(bool) = .init(false),
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            handleLoadSession(self.state, self.alloc, self.msg) catch |err| {
                self.err = err;
            };
            self.completion_mutex.lockUncancelable(io_mod.getIo());
            defer self.completion_mutex.unlock(io_mod.getIo());
            if (self.observed_runtime) |observed| {
                observed.lifecycle_mutex.lockUncancelable(io_mod.getIo());
                defer observed.lifecycle_mutex.unlock(io_mod.getIo());
                self.done.store(true, .release);
                observed.lifecycle_cond.broadcast(io_mod.getIo());
            } else {
                self.done.store(true, .release);
            }
        }
    };
    var restore = Restore{
        .state = &state,
        .alloc = arena,
        .msg = &load_msg,
        .observed_runtime = runtime,
    };
    const restore_thread = try io_mod.spawnThread(.{}, Restore.run, .{&restore});
    var joined = false;
    defer if (!joined) restore_thread.join();

    runtime.lifecycle_mutex.lockUncancelable(io_mod.getIo());
    while (!restore.done.load(.acquire) and !runtime.retiring.load(.acquire)) {
        runtime.lifecycle_cond.waitUncancelable(io_mod.getIo(), &runtime.lifecycle_mutex);
    }
    const retired_before_destroy = runtime.retiring.load(.acquire);
    const completed_while_leased = restore.done.load(.acquire);
    runtime.lifecycle_mutex.unlock(io_mod.getIo());

    // Stop completion notifications before releasing the lease that keeps the
    // observed runtime alive through retirement.
    restore.completion_mutex.lockUncancelable(io_mod.getIo());
    restore.observed_runtime = null;
    restore.completion_mutex.unlock(io_mod.getIo());

    runtime.releaseUse();
    runtime_leased = false;
    restore_thread.join();
    joined = true;

    if (restore.err) |err| return err;
    try std.testing.expect(retired_before_destroy);
    try std.testing.expect(!completed_while_leased);
}
