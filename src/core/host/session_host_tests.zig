//! Acceptance coverage through the real registry, writable session store and
//! ACP worker. The existing in-process FakeGateway is the only fake boundary;
//! no HTTP server, Bun runtime, credentials or live provider are required.
const std = @import("std");
const test_tier = @import("test_tier");
const acp = @import("engine/runtime.zig");
const host_mod = @import("host.zig");
const session_host = @import("session_host.zig");
const registry_mod = @import("registry.zig");
const io_mod = @import("../shared/io.zig");
const test_env = @import("../shared/test_env.zig");
const support = @import("../agent/runtime/tests/support.zig");
const stream_provider = @import("../agent/stream_provider.zig");
const provider_set = @import("../providers/provider_set.zig");
const model_catalog = @import("../providers/model_catalog.zig");
const configured_provider = @import("../config/configured_provider.zig");
const context_contract = @import("../workspace/context_contract.zig");
const otel = @import("../telemetry/telemetry.zig");

const Allocator = std.mem.Allocator;
const environment_key = "SESSION_HOST_ACCEPTANCE_VALUE";
const fixture_model = "session-host-acceptance";
const provider_settings =
    \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:1/v1","auth":{"type":"none"},"tool_choice_mode":"send"}},"model":"local/session-host-acceptance"}
;
const wait_timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };

fn config(home: []const u8, gateway: *support.FakeGateway) acp.Config {
    return .{
        .auth_mode = .host_managed,
        .default_model = fixture_model,
        .default_agent_step_limit = 4,
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .gateway_models_path = "",
        .provider_set = .{
            .host_bundle = .{ .agent_stream = gateway.provider() },
            .host_settings_json = provider_settings,
        },
        .prompt_policy = .{ .system_prompt = "Answer the acceptance prompt without tools." },
        .ignored_list_entries = &.{},
        .max_list_entries = 0,
        .max_read_file_bytes = 0,
        .max_read_file_lines = 0,
        .max_read_file_line_len = 0,
        .max_command_output_bytes = 0,
        .max_tool_result_bytes = 64 * 1024,
        .context_registry = .{ .default_provider = context_contract.empty_provider },
        .mode_registry = @import("../../builtins/modes.zig").registry,
        .home_override = home,
        .allow_acp_mcp = false,
        .allow_native_tools = false,
        .minimal_kernel = true,
    };
}

/// Native (non-minimal) startup resolves the selected model through the
/// provider catalog, even when a test never submits a model request.
fn nativeHostBundle(gateway: *support.FakeGateway) provider_set.Bundle {
    var stream = gateway.provider();
    stream.stream_fn = nativeFixtureStream;
    return .{
        .agent_stream = stream,
        .model_catalog = .{ .fetch_fn = fixtureCatalog, .provider_id = support.fakeProviderId() },
    };
}

fn nativeFixtureStream(context: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
    if (request.usage_origin == .planner) {
        // The native planner runs concurrently. Its requests must not consume
        // the ordered responses or mutate the root request recorder.
        try request.admission.admit();
        request.delivery.markPossiblySent();
        return .{ .completed = .{ .completion = .{
            .content =
            \\{"mode":"inquiry","goal":"Answer the prompt","steps":[{"key":"answer","intent":"Answer the prompt","state":"done"}],"decision":{"action":"stop"}}
            ,
            .finish_reason = .stop,
        } } };
    }
    const gateway: *support.FakeGateway = @ptrCast(@alignCast(context.?));
    return gateway.provider().stream_fn(context, alloc, request);
}

fn fixtureCatalog(_: ?*anyopaque, catalog_alloc: Allocator, _: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(catalog_alloc, &entries);
    const id = try catalog_alloc.dupe(u8, fixture_model);
    errdefer catalog_alloc.free(id);
    const model_type = try catalog_alloc.dupe(u8, "language");
    errdefer catalog_alloc.free(model_type);
    try entries.append(catalog_alloc, .{
        .id = id,
        .model_type = model_type,
        .has_tool_use = true,
        .context_window = 128_000,
        .max_tokens = 16_000,
    });
    return .{ .catalog = entries };
}

fn fixtureCapabilities(_: []const u8) @import("../config/model_capabilities.zig").Capabilities {
    return .{ .context_window = 128_000, .max_output_tokens = 16_000 };
}

fn environment(alloc: Allocator, home: []const u8, value: []const u8) !std.process.Environ.Map {
    var result: std.process.Environ.Map = .init(alloc);
    errdefer result.deinit();
    try result.put("HOME", home);
    try result.put(environment_key, value);
    return result;
}

/// Captures the actual terminal JSON-RPC response. Notifications remain live
/// host output, not a test-owned replacement for worker execution.
const ResponseCapture = struct {
    alloc: Allocator,
    request_id: i64 = 7,
    response: ?[]u8 = null,
    received: std.Io.Event = .unset,
    permission_requested: std.Io.Event = .unset,
    prompt_cancelled: std.Io.Event = .unset,
    children_changed: std.Io.Event = .unset,
    expected_update_text: ?[]const u8 = null,
    saw_expected_update: bool = false,
    require_prompt_cancelled: bool = false,
    response_preceded_cancellation: bool = false,
    response_reserved: bool = false,
    prepared_count: usize = 0,

    const Prepared = struct {
        response: ?[]u8 = null,
        children_changed: bool = false,
        expected_update: bool = false,
        permission_requested: bool = false,
        prompt_cancelled: bool = false,
    };

    fn deinit(self: *ResponseCapture) void {
        std.debug.assert(!self.response_reserved);
        std.debug.assert(self.prepared_count == 0);
        if (self.response) |bytes| self.alloc.free(bytes);
    }

    fn connection(self: *ResponseCapture, id: u64, acp_client: bool) host_mod.Connection {
        return .{
            .id = id,
            .info = .{ .kind = if (acp_client) .acp else .desktop, .locale = "en" },
            .ctx = self,
            .send_fn = send,
            .prepare_fn = prepare,
            .close_fn = close,
        };
    }

    fn send(raw: *anyopaque, line: []const u8) host_mod.SendError!void {
        var prepared = try prepare(raw, line);
        prepared.commit();
    }

    fn prepare(raw: *anyopaque, line: []const u8) host_mod.SendError!host_mod.PreparedSend {
        const self: *ResponseCapture = @ptrCast(@alignCast(raw));
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.WriteFailed;
        defer parsed.deinit();
        if (parsed.value != .object) return error.WriteFailed;
        const prepared = try self.alloc.create(Prepared);
        errdefer self.alloc.destroy(prepared);
        prepared.* = .{};
        const object = parsed.value.object;
        if (object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "_reirin/session/event")) {
                if (object.get("params")) |params| prepared.children_changed = fieldEquals(params, "type", "children");
            }
            if (self.expected_update_text) |expected| {
                if (method == .string and std.mem.eql(u8, method.string, "session/update")) {
                    const update = object.get("params").?.object.get("update").?;
                    if (fieldEquals(update, "sessionUpdate", "agent_message_chunk")) {
                        const content = update.object.get("content").?;
                        if (fieldEquals(content, "type", "text") and fieldEquals(content, "text", expected)) {
                            const message_id = update.object.get("messageId") orelse return error.WriteFailed;
                            if (message_id != .string) return error.WriteFailed;
                            prepared.expected_update = true;
                        }
                    }
                }
            }
            prepared.permission_requested = method == .string and std.mem.eql(u8, method.string, "session/request_permission");
        }
        if (object.get("id")) |id| {
            if (id == .integer and id.integer == 7) if (object.get("result")) |result| {
                if (result == .object) if (result.object.get("stopReason")) |reason| {
                    prepared.prompt_cancelled = reason == .string and std.mem.eql(u8, reason.string, "cancelled");
                };
            };
            if (id == .integer and id.integer == self.request_id and (object.get("result") != null or object.get("error") != null)) {
                if (self.response != null or self.response_reserved) return error.WriteFailed;
                prepared.response = try self.alloc.dupe(u8, line);
                self.response_reserved = true;
            }
        }
        self.prepared_count += 1;
        return .{ .frame = .{ .ctx = self, .token = prepared, .commit_fn = commit, .discard_fn = discard } };
    }

    fn commit(raw: *anyopaque, token: *anyopaque) void {
        const self: *ResponseCapture = @ptrCast(@alignCast(raw));
        const prepared: *Prepared = @ptrCast(@alignCast(token));
        defer self.alloc.destroy(prepared);
        self.prepared_count -= 1;
        if (prepared.children_changed) self.children_changed.set(io_mod.getIo());
        if (prepared.expected_update) self.saw_expected_update = true;
        if (prepared.permission_requested) self.permission_requested.set(io_mod.getIo());
        if (prepared.prompt_cancelled) self.prompt_cancelled.set(io_mod.getIo());
        if (prepared.response) |response| {
            self.response_reserved = false;
            if (self.require_prompt_cancelled and !self.prompt_cancelled.isSet()) self.response_preceded_cancellation = true;
            self.response = response;
            self.received.set(io_mod.getIo());
        }
    }

    fn discard(raw: *anyopaque, token: *anyopaque) void {
        const self: *ResponseCapture = @ptrCast(@alignCast(raw));
        const prepared: *Prepared = @ptrCast(@alignCast(token));
        if (prepared.response) |response| {
            self.response_reserved = false;
            self.alloc.free(response);
        }
        self.prepared_count -= 1;
        self.alloc.destroy(prepared);
    }

    fn close(_: *anyopaque) void {}

    fn request(self: *ResponseCapture, host: *host_mod.Host, conn: *host_mod.Connection, method: []const u8, params: anytype) !std.json.Parsed(std.json.Value) {
        if (self.response) |bytes| self.alloc.free(bytes);
        self.response = null;
        self.received = .unset;
        self.request_id += 1;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = self.request_id, .method = method, .params = params }, .{}, &out.writer);
        host.message(conn, out.written());
        try self.received.waitTimeout(io_mod.getIo(), wait_timeout);
        return std.json.parseFromSlice(std.json.Value, self.alloc, self.response.?, .{ .allocate = .alloc_always });
    }

    fn wait(self: *ResponseCapture) !std.json.Parsed(std.json.Value) {
        try self.received.waitTimeout(io_mod.getIo(), wait_timeout);
        return std.json.parseFromSlice(std.json.Value, self.alloc, self.response.?, .{});
    }

    fn completedTurn(self: *ResponseCapture, host: *session_host.SessionHost) !void {
        const response = try self.wait();
        defer response.deinit();
        // ACP marks the worker reapable before sending this response. Joining
        // here makes history, telemetry and subsequent writer assertions final.
        acp.reapRuntime(&host.runtime);
        try std.testing.expect(host.runtime.active_prompt == null);
        try std.testing.expect(response.value.object.get("error") == null);
        const result = response.value.object.get("result") orelse return error.MissingPromptResult;
        try std.testing.expectEqualStrings("end_turn", result.object.get("stopReason").?.string);
        try std.testing.expectEqual(@as(usize, 0), host.liveness().turns);
    }
};

fn attach(registry: *registry_mod.Registry, host: *session_host.SessionHost, connection: *host_mod.Connection) !void {
    const attached = try registry.attach(host.id(), .{
        .id = connection.id,
        .ctx = connection,
        .send_fn = sendConnection,
        .prepare_fn = prepareConnection,
        .acp = connection.info.kind == .acp and !connection.info.reirin,
        .client_capabilities = connection.client_capabilities,
    });
    try std.testing.expect(attached == host);
}

fn sendConnection(raw: ?*anyopaque, line: []const u8) !void {
    const connection: *host_mod.Connection = @ptrCast(@alignCast(raw.?));
    try connection.send_fn(connection.ctx, line);
}

fn prepareConnection(raw: ?*anyopaque, line: []const u8) !host_mod.PreparedSend {
    const connection: *host_mod.Connection = @ptrCast(@alignCast(raw.?));
    return connection.prepare_fn(connection.ctx, line);
}

fn submit(registry: *registry_mod.Registry, connection: *host_mod.Connection, session_id: []const u8, text: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(registry.alloc);
    defer out.deinit();
    try std.json.Stringify.value(.{
        .jsonrpc = "2.0",
        .id = @as(i64, 7),
        .method = "session/prompt",
        .params = .{ .sessionId = session_id, .prompt = &.{.{ .type = "text", .text = text }} },
    }, .{}, &out.writer);
    registry.message(connection, out.written());
}

fn requestAttach(registry: *registry_mod.Registry, connection: *host_mod.Connection, session_id: []const u8, workspace: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(registry.alloc);
    defer out.deinit();
    try std.json.Stringify.value(.{
        .jsonrpc = "2.0",
        .id = @as(i64, 7),
        .method = "_reirin/session/attach",
        .params = .{ .session_id = session_id, .workspace_root = workspace },
    }, .{}, &out.writer);
    registry.message(connection, out.written());
}

fn expectTranscript(host: *session_host.SessionHost, expected: []const []const u8, forbidden: ?[]const u8) !void {
    const alloc = std.testing.allocator;
    const snapshot = try host.snapshot(alloc, .en);
    defer alloc.free(snapshot);
    if (forbidden) |text| try std.testing.expect(std.mem.find(u8, snapshot, text) == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, snapshot, .{});
    defer parsed.deinit();
    var index: usize = 0;
    for (parsed.value.object.get("blocks").?.array.items) |block| {
        if (!std.mem.eql(u8, block.object.get("kind").?.string, "assistant")) continue;
        try std.testing.expect(index < expected.len);
        try std.testing.expectEqualStrings(expected[index], block.object.get("text").?.string);
        try std.testing.expect(!block.object.get("streaming").?.bool);
        index += 1;
    }
    try std.testing.expectEqual(expected.len, index);
    try std.testing.expect(!parsed.value.object.get("session").?.object.get("running").?.bool);
}

const ProviderGate = struct {
    entered: std.atomic.Value(usize) = .init(0),
    both_started: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
};

const ProviderProbe = struct {
    gate: *ProviderGate,
    value: []const u8,
    session_id: []const u8 = "",
    trace: ?otel.Context = null,
    failure: ?anyerror = null,

    fn onChunk(raw: *anyopaque, request: stream_provider.ModelRequest) !void {
        const self: *ProviderProbe = @ptrCast(@alignCast(raw));
        self.observe(request) catch |err| {
            self.failure = err;
            return err;
        };
    }

    fn observe(self: *ProviderProbe, request: stream_provider.ModelRequest) !void {
        try std.testing.expectEqualStrings(self.value, io_mod.getenv(environment_key) orelse return error.MissingWorkerEnvironment);
        try std.testing.expectEqualStrings(self.session_id, request.session_id orelse return error.MissingProviderSession);
        try std.testing.expectEqualStrings(self.session_id, request.trace_ctx.session_id orelse return error.MissingTelemetrySession);
        self.trace = request.trace_ctx;
        if (self.gate.entered.fetchAdd(1, .acq_rel) + 1 == 2) self.gate.both_started.set(io_mod.getIo());
        try self.gate.release.waitTimeout(io_mod.getIo(), wait_timeout);
        // Recheck after the other root entered its provider. A process-global
        // environment/current-session selector fails this interleaving.
        try std.testing.expectEqualStrings(self.value, io_mod.getenv(environment_key) orelse return error.MissingWorkerEnvironment);
        try std.testing.expectEqualStrings(self.session_id, request.trace_ctx.session_id.?);
        otel.event(.info, "session-host-acceptance", "provider_environment", request.trace_ctx, "environment={s}", .{self.value});
    }
};

/// Routes to existing fixtures using the actual worker-bound environment. Each
/// fixture has a single worker owner; FakeGateway itself need not be shared.
const ProviderRoutes = struct {
    first: *support.FakeGateway,
    second: *support.FakeGateway,

    fn bundle(raw: *anyopaque, _: *const configured_provider.Definition) provider_set.Bundle {
        const self: *ProviderRoutes = @ptrCast(@alignCast(raw));
        const value = io_mod.getenv(environment_key) orelse return .{};
        const gateway = if (std.mem.eql(u8, value, "alpha")) self.first else if (std.mem.eql(u8, value, "beta")) self.second else return .{};
        return .{ .agent_stream = gateway.provider() };
    }
};

fn expectTelemetry(probe: *const ProviderProbe, other: *const ProviderProbe) !void {
    const alloc = std.testing.allocator;
    var path_buffer: [otel.max_path_bytes]u8 = undefined;
    const path = otel.currentPath(.{ .session_id = probe.session_id }, &path_buffer) orelse return error.MissingTelemetryPath;
    const bytes = try test_env.readAbsoluteFile(alloc, path, 1024 * 1024);
    defer alloc.free(bytes);
    const own_trace = std.fmt.bytesToHex(probe.trace.?.trace_id, .lower);
    const other_trace = std.fmt.bytesToHex(other.trace.?.trace_id, .lower);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    var provider_spans: usize = 0;
    var environment_logs: usize = 0;
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const record = parsed.value.object;
        const attrs = record.get("attrs").?.object;
        try std.testing.expectEqualStrings(probe.session_id, attrs.get("session.id").?.string);
        try std.testing.expect(!std.mem.eql(u8, &other_trace, record.get("trace_id").?.string));
        if (record.get("name")) |name| {
            if (std.mem.eql(u8, name.string, "chat " ++ fixture_model)) {
                try std.testing.expectEqualStrings(&own_trace, record.get("trace_id").?.string);
                try std.testing.expectEqualStrings("ok", record.get("status").?.string);
                provider_spans += 1;
            }
        }
        if (record.get("event")) |event| {
            if (event == .string and std.mem.eql(u8, event.string, "provider_environment")) {
                const expected = try std.fmt.allocPrint(alloc, "environment={s}", .{probe.value});
                defer alloc.free(expected);
                try std.testing.expectEqualStrings(expected, record.get("body").?.string);
                try std.testing.expectEqualStrings(&own_trace, record.get("trace_id").?.string);
                environment_logs += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 1), provider_spans);
    try std.testing.expectEqual(@as(usize, 1), environment_logs);
}

test "SessionHost concurrent registry turns isolate output environment and telemetry" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const consent = otel.overrideConsentForTest(.{ .enabled = false });
    defer consent.restore();
    const debug = otel.overrideDebugForTest(.{ .log_level = .debug });
    defer debug.restore();
    var previous_path_buffer: [otel.max_path_bytes]u8 = undefined;
    const previous_path = otel.logPathOverride(&previous_path_buffer);
    otel.setLogPath("");
    defer otel.setLogPath(previous_path);

    // Only this immutable HOME map is installed process-wide. Session values
    // are supplied explicitly and never change the daemon's environment.
    var alpha_env = try environment(alloc, home.home, "alpha");
    defer alpha_env.deinit();
    var beta_env = try environment(alloc, home.home, "beta");
    defer beta_env.deinit();
    var first = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"ALPHA_OUTPUT"}, .content = "ALPHA_OUTPUT" }});
    defer first.deinit();
    var second = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"BETA_OUTPUT"}, .content = "BETA_OUTPUT" }});
    defer second.deinit();
    var gate: ProviderGate = .{};
    var alpha_probe: ProviderProbe = .{ .gate = &gate, .value = "alpha" };
    var beta_probe: ProviderProbe = .{ .gate = &gate, .value = "beta" };
    first.on_content_chunk_ctx = &alpha_probe;
    first.on_content_chunk = ProviderProbe.onChunk;
    second.on_content_chunk_ctx = &beta_probe;
    second.on_content_chunk = ProviderProbe.onChunk;
    var routes: ProviderRoutes = .{ .first = &first, .second = &second };
    var cfg = config(home.home, &first);
    cfg.provider_set.host_bundle = null;
    cfg.provider_set.host_configured = .{ .context = &routes, .bundle_fn = ProviderRoutes.bundle };
    var alpha_capture: ResponseCapture = .{ .alloc = alloc };
    defer alpha_capture.deinit();
    var beta_capture: ResponseCapture = .{ .alloc = alloc };
    defer beta_capture.deinit();
    var alpha_connection = alpha_capture.connection(101, true);
    var beta_connection = beta_capture.connection(102, true);
    var registry = try registry_mod.Registry.init(alloc, cfg);
    defer registry.deinit();
    defer gate.release.set(io_mod.getIo());
    const alpha = try registry.create(.{ .workspace_root = home.root, .environment = &alpha_env });
    const beta = try registry.create(.{ .workspace_root = home.root, .environment = &beta_env });
    alpha_probe.session_id = alpha.id();
    beta_probe.session_id = beta.id();
    try std.testing.expect(alpha != beta);
    try std.testing.expect(!std.mem.eql(u8, alpha.id(), beta.id()));
    try attach(&registry, alpha, &alpha_connection);
    try attach(&registry, beta, &beta_connection);
    try submit(&registry, &alpha_connection, alpha.id(), "ALPHA_PROMPT");
    try submit(&registry, &beta_connection, beta.id(), "BETA_PROMPT");
    try gate.both_started.waitTimeout(io_mod.getIo(), wait_timeout);
    try std.testing.expectEqual(@as(usize, 2), gate.entered.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), registry.keepAlive().running_turns);
    std.testing.expect(io_mod.getenv(environment_key) == null) catch return error.DaemonEnvironmentWasRebound;
    gate.release.set(io_mod.getIo());
    try alpha_capture.completedTurn(alpha);
    try beta_capture.completedTurn(beta);
    if (alpha_probe.failure) |err| return err;
    if (beta_probe.failure) |err| return err;
    try expectTranscript(alpha, &.{"ALPHA_OUTPUT"}, "BETA_OUTPUT");
    try expectTranscript(beta, &.{"BETA_OUTPUT"}, "ALPHA_OUTPUT");
    support.expectBodyContains(&first, 0, "ALPHA_PROMPT") catch return error.AlphaRequestLostOwnPrompt;
    support.expectBodyNotContains(&first, 0, "BETA_PROMPT") catch return error.AlphaRequestContainsBetaPrompt;
    support.expectBodyContains(&second, 0, "BETA_PROMPT") catch return error.BetaRequestLostOwnPrompt;
    support.expectBodyNotContains(&second, 0, "ALPHA_PROMPT") catch return error.BetaRequestContainsAlphaPrompt;
    try std.testing.expectEqual(@as(usize, 1), first.request_session_ids.items.len);
    try std.testing.expectEqual(@as(usize, 1), second.request_session_ids.items.len);
    try std.testing.expectEqualStrings(alpha.id(), first.request_session_ids.items[0].?);
    try std.testing.expectEqualStrings(beta.id(), second.request_session_ids.items[0].?);
    std.testing.expect(!std.mem.eql(u8, &alpha_probe.trace.?.trace_id, &beta_probe.trace.?.trace_id)) catch return error.RootsShareTelemetryTrace;
    try std.testing.expectEqual(alpha.turn_id, alpha_probe.trace.?.turn_id);
    try std.testing.expectEqual(beta.turn_id, beta_probe.trace.?.turn_id);
    try expectTelemetry(&alpha_probe, &beta_probe);
    try expectTelemetry(&beta_probe, &alpha_probe);
}

test "SessionHost saved teardown retains traces while parking and removal expire only the target session trace owner" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const Lifecycle = enum { teardown, park, remove };
    inline for (.{ Lifecycle.teardown, Lifecycle.park, Lifecycle.remove }) |lifecycle| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        try test_env.writeTempFile(&home.tmp, "workspace/saved-trace.md", "saved trace bytes");
        const source = try std.fs.path.join(alloc, &.{ home.root, "saved-trace.md" });
        defer alloc.free(source);
        const storage = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "daemon", "blobs" });
        defer alloc.free(storage);
        var gateway = support.FakeGateway.init(alloc, &.{});
        defer gateway.deinit();
        var capture: ResponseCapture = .{ .alloc = alloc };
        defer capture.deinit();
        var connection = capture.connection(650, false);
        connection.info.reirin = true;
        const service = try host_mod.Host.create(alloc, .{ .cfg = config(home.home, &gateway) });
        var service_alive = true;
        defer if (service_alive) service.destroy();
        const session = try service.registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
        try std.testing.expect(session.state().?.writable != null);
        const id = try alloc.dupe(u8, session.id());
        defer alloc.free(id);
        const trace = try service.registry.blobs.importFileForSession(id, "text/markdown", "saved-trace.md", source);
        const trace_id = try alloc.dupe(u8, trace.blob_id);
        defer alloc.free(trace_id);
        const other = try service.registry.blobs.importFileForSession("unrelated-session", "text/markdown", "other-trace.md", source);
        const other_id = try alloc.dupe(u8, other.blob_id);
        defer alloc.free(other_id);
        switch (lifecycle) {
            .teardown => service.shutdown(),
            .park => {
                try session.park();
                try std.testing.expect(session.state() == null);
                try std.testing.expectError(error.BlobNotFound, service.registry.blobs.getVerified(alloc, trace_id));
            },
            .remove => {
                service.connected(&connection);
                var removed = try capture.request(service, &connection, "_reirin/session/remove", .{ .session_id = id });
                defer removed.deinit();
                try std.testing.expect(removed.value.object.get("error") == null);
                try std.testing.expectEqual(@as(usize, 0), removed.value.object.get("result").?.object.count());
                try std.testing.expect(session.state() == null);
                try std.testing.expectError(error.BlobNotFound, service.registry.blobs.getVerified(alloc, trace_id));
            },
        }
        service.destroy();
        service_alive = false;
        var reopened = try @import("queries.zig").BlobStore.open(alloc, storage, .{});
        defer reopened.deinit();
        if (lifecycle != .teardown) {
            try std.testing.expectError(error.BlobNotFound, reopened.getVerified(alloc, trace_id));
        } else {
            var retained = try reopened.getVerified(alloc, trace_id);
            defer retained.deinit(alloc);
            try std.testing.expectEqualStrings("saved trace bytes", retained.bytes);
        }
        var unrelated = try reopened.getVerified(alloc, other_id);
        defer unrelated.deinit(alloc);
        try std.testing.expectEqualStrings("saved trace bytes", unrelated.bytes);
    }
}

test "SessionHost registry parks the writer and reopens durable history in the same host" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    var env = try environment(alloc, home.home, "parked-environment");
    defer env.deinit();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", provider_settings);
    var gateway = support.FakeGateway.init(alloc, &.{ .{ .content = "BEFORE_PARK" }, .{ .content = "AFTER_REOPEN" } });
    defer gateway.deinit();
    var first_capture: ResponseCapture = .{ .alloc = alloc };
    defer first_capture.deinit();
    var next_capture: ResponseCapture = .{ .alloc = alloc };
    defer next_capture.deinit();
    var mode_capture: ResponseCapture = .{ .alloc = alloc };
    defer mode_capture.deinit();
    var first_connection = first_capture.connection(201, true);
    var next_connection = next_capture.connection(202, true);
    var mode_connection = mode_capture.connection(203, true);
    var native_config = config(home.home, &gateway);
    native_config.minimal_kernel = false;
    native_config.provider_set.host_bundle = nativeHostBundle(&gateway);
    var registry = try registry_mod.Registry.init(alloc, native_config);
    defer registry.deinit();
    const host = try registry.create(.{ .workspace_root = home.root, .environment = &env });
    const session_id = try alloc.dupe(u8, host.id());
    defer alloc.free(session_id);
    const session_dir = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "sessions", session_id });
    defer alloc.free(session_dir);
    var dir = io_mod.VerifiedDir{ .dir = try io_mod.openDirAbsoluteNoFollow(session_dir, .{ .iterate = true }) };
    defer dir.close();
    try attach(&registry, host, &first_connection);
    try host.rename("Retained across parking");
    try submit(&registry, &first_connection, session_id, "FIRST_PERSISTED_PROMPT");
    try first_capture.completedTurn(host);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try support.expectBodyContains(&gateway, 0, "FIRST_PERSISTED_PROMPT");
    try expectTranscript(host, &.{"BEFORE_PARK"}, null);
    try std.testing.expectError(error.LockBusy, io_mod.acquireTimedAdvisoryLock(&dir, "session.lock", 0));
    try attach(&registry, host, &mode_connection);
    var mode_request: std.Io.Writer.Allocating = .init(alloc);
    defer mode_request.deinit();
    try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = @as(i64, 7), .method = "session/set_mode", .params = .{ .sessionId = session_id, .modeId = "code" } }, .{}, &mode_request.writer);
    registry.message(&mode_connection, mode_request.written());
    const mode_response = try mode_capture.wait();
    defer mode_response.deinit();
    try std.testing.expect(mode_response.value.object.get("error") == null);
    registry.detach(session_id, mode_connection.id);
    try host.state().?.retainGrant(alloc, "read_file", home.root);

    // Attached clients retain the writer regardless of the injected idle time.
    try registry.parkIdle(1000);
    try std.testing.expect(registry.get(session_id) == host);
    registry.detach(session_id, first_connection.id);
    try registry.parkIdle(1000);
    try registry.parkIdle(1000 + registry_mod.park_after_ms - 1);
    try std.testing.expect(registry.get(session_id) == host);
    try registry.parkIdle(1000 + registry_mod.park_after_ms);
    try std.testing.expect(host.state() == null);
    try std.testing.expect(registry.get(session_id) == null);
    // A separate file description can now own the real writer lock.
    var released_lock = try io_mod.acquireTimedAdvisoryLock(&dir, "session.lock", 0);
    released_lock.release();

    const reopened = try registry.load(.{ .session_id = session_id, .workspace_root = home.root });
    try std.testing.expect(reopened == host);
    try std.testing.expect(reopened.runtime.side_services.alloc != null);
    try std.testing.expect(!reopened.runtime.side_services.stopped);
    try std.testing.expectEqualStrings(session_id, reopened.id());
    try std.testing.expectEqualStrings(reopened.id(), reopened.interactions.session_id);
    try std.testing.expectEqualStrings("Retained across parking", reopened.title);
    try std.testing.expectEqualStrings("parked-environment", reopened.environment.map().get(environment_key).?);
    try std.testing.expectEqualStrings("code", reopened.state().?.mode);
    try std.testing.expectEqual(@import("../shared/types.zig").PermissionMode.auto, reopened.state().?.permission_mode);
    try std.testing.expectEqual(@as(usize, 1), reopened.state().?.session_grants.len);
    try std.testing.expectEqualStrings("read_file", reopened.state().?.session_grants[0].tool_name);
    try std.testing.expectEqualStrings(home.root, reopened.state().?.session_grants[0].target_path);
    try std.testing.expectError(error.LockBusy, io_mod.acquireTimedAdvisoryLock(&dir, "session.lock", 0));
    try expectTranscript(reopened, &.{"BEFORE_PARK"}, null);
    try attach(&registry, reopened, &next_connection);
    try submit(&registry, &next_connection, session_id, "SECOND_PERSISTED_PROMPT");
    try next_capture.completedTurn(reopened);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectTranscript(reopened, &.{ "BEFORE_PARK", "AFTER_REOPEN" }, null);
    try support.expectBodyContains(&gateway, 1, "FIRST_PERSISTED_PROMPT");
    try support.expectBodyContains(&gateway, 1, "BEFORE_PARK");
    try support.expectBodyContains(&gateway, 1, "SECOND_PERSISTED_PROMPT");
    registry.shutdown();
    registry.shutdown();
    try std.testing.expect(registry.get(session_id) == null);
    var shutdown_lock = try io_mod.acquireTimedAdvisoryLock(&dir, "session.lock", 0);
    shutdown_lock.release();
}

test "SessionHost root prompts advertise computer tools only when enabled" {
    try test_tier.requireSlow();
    if (comptime @import("../hosts/target.zig").is_wasm) return;
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();

    for ([_]bool{ false, true }) |enabled| {
        const settings = try std.fmt.allocPrint(alloc, "{{\"computer_use\":{s},\"prompt_correction\":false,{s}", .{
            if (enabled) "true" else "false",
            provider_settings[1..],
        });
        defer alloc.free(settings);
        try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", settings);

        var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "Finished." }});
        defer gateway.deinit();
        var cfg = config(home.home, &gateway);
        cfg.minimal_kernel = false;
        cfg.allow_native_tools = true;
        cfg.provider_set.host_bundle = nativeHostBundle(&gateway);
        const client = try RouteClient.create(alloc, cfg, home.home, home.root);
        defer client.destroy();
        const turn_id = (try client.submitText("Inspect the desktop", "prompt")) orelse return error.MissingTurnId;
        defer alloc.free(turn_id);
        var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn_id });
        defer finished.deinit();
        try std.testing.expect(gateway.request_bodies.items.len != 0);
        const advertised = for (gateway.request_bodies.items) |body| {
            if (std.mem.indexOf(u8, body, "\"name\":\"desktop\"") != null) break true;
        } else false;
        try std.testing.expectEqual(enabled, advertised);
    }
}

test "SessionHost projects a terminal provider HTTP failure live and after reopening" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", "{\"prompt_correction\":false," ++ provider_settings[1..]);
    var gateway = support.FakeGateway.init(alloc, &.{.{
        .status = .not_found,
        .err_body = "{\"error\":{\"type\":\"Not Found\",\"message\":\"No route matches this request\"}}",
        .request_path = "/v1/v1/messages",
    }});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.minimal_kernel = false;
    cfg.provider_set.host_bundle = nativeHostBundle(&gateway);
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const turn_id = (try client.submitText("Send a message", "prompt")) orelse return error.MissingTurnId;
    defer alloc.free(turn_id);
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn_id, .outcome = "failed" });
    defer finished.deinit();
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try support.expectBodyContains(&gateway, 0, "Send a message");

    for ([_]bool{ false, true }) |reopen| {
        if (reopen) {
            var detached = try client.call("_reirin/session/detach", .{ .session_id = client.session_id, .close = true });
            detached.deinit();
        }
        var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id, .workspace_root = home.root });
        defer attached.deinit();
        const snapshot = attached.result().object.get("snapshot").?;
        var notices: usize = 0;
        for (snapshot.object.get("blocks").?.array.items) |block| {
            if (!fieldEquals(block, "kind", "notice") or !fieldEquals(block, "level", "error")) continue;
            const fields = block.object;
            try std.testing.expectEqualStrings("compact_and_full", (fields.get("visibility") orelse return error.MissingNoticeVisibility).string);
            try std.testing.expectEqualStrings(turn_id, (fields.get("turn_id") orelse return error.MissingNoticeTurn).string);
            try std.testing.expectEqualStrings("API request failed  HTTP 404  Not Found: No route matches this request  Request path: /v1/v1/messages", (fields.get("text") orelse return error.MissingNoticeText).string);
            notices += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), notices);
    }
}

test "SessionHost parking releases draft and prompt history directories until reopen" {
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var registry = try registry_mod.Registry.init(alloc, config(home.home, &gateway));
    defer registry.deinit();
    const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    const session_id = try alloc.dupe(u8, host.id());
    defer alloc.free(session_id);
    host.recordAcceptedPrompt("REMEMBERED_PROMPT", false);
    try std.testing.expect(host.drafts.?.dir != null);
    try std.testing.expect(host.prompt_history.store != null);

    // Registry entries outlive parking, so retained handles would accumulate
    // per created session for the daemon's lifetime.
    try host.park();
    try std.testing.expect(host.state() == null);
    try std.testing.expect(host.drafts.?.dir == null);
    try std.testing.expect(host.prompt_history.store == null);

    const reopened = try registry.load(.{ .session_id = session_id, .workspace_root = home.root });
    try std.testing.expect(reopened == host);
    try std.testing.expect(host.drafts.?.dir != null);
    _ = try host.drafts.?.update(0, "DRAFT_AFTER_REOPEN", &.{}, &.{}, null, null);
    const draft_path = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "sessions", session_id, "draft.json" });
    defer alloc.free(draft_path);
    const persisted = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), draft_path, alloc, .unlimited);
    defer alloc.free(persisted);
    try std.testing.expect(std.mem.find(u8, persisted, "DRAFT_AFTER_REOPEN") != null);
}

test "SessionHost registry reports session_busy for an external session.lock and admits after release" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const cfg = config(home.home, &gateway);
    const session_id = blk: {
        var original = try registry_mod.Registry.init(alloc, cfg);
        defer original.deinit();
        const created = try original.create(.{ .workspace_root = home.root, .environment = &home.environ });
        try created.rename("External writer session");
        break :blk try alloc.dupe(u8, created.id());
    };
    defer alloc.free(session_id);
    const session_dir = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "sessions", session_id });
    defer alloc.free(session_dir);
    var dir = io_mod.VerifiedDir{ .dir = try io_mod.openDirAbsoluteNoFollow(session_dir, .{ .iterate = true }) };
    defer dir.close();
    var external_lock = try io_mod.acquireTimedAdvisoryLock(&dir, "session.lock", 0);
    var lock_held = true;
    defer if (lock_held) external_lock.release();
    var denied_capture: ResponseCapture = .{ .alloc = alloc };
    defer denied_capture.deinit();
    var admitted_capture: ResponseCapture = .{ .alloc = alloc };
    defer admitted_capture.deinit();
    var denied_connection = denied_capture.connection(301, false);
    var admitted_connection = admitted_capture.connection(302, false);
    var registry = try registry_mod.Registry.init(alloc, cfg);
    defer registry.deinit();
    try requestAttach(&registry, &denied_connection, session_id, home.root);
    const denied = try denied_capture.wait();
    defer denied.deinit();
    try std.testing.expect(denied.value.object.get("result") == null);
    const failure = denied.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32000), failure.get("code").?.integer);
    try std.testing.expectEqualStrings("session_busy", failure.get("data").?.object.get("code").?.string);
    try std.testing.expect(registry.get(session_id) == null);

    external_lock.release();
    lock_held = false;
    try requestAttach(&registry, &admitted_connection, session_id, home.root);
    const admitted = try admitted_capture.wait();
    defer admitted.deinit();
    try std.testing.expect(admitted.value.object.get("error") == null);
    const snapshot = admitted.value.object.get("result").?.object.get("snapshot").?.object;
    const summary = snapshot.get("session").?.object;
    try std.testing.expectEqualStrings(session_id, summary.get("session_id").?.string);
    try std.testing.expectEqualStrings("External writer session", summary.get("title").?.string);
    const reopened = registry.get(session_id) orelse return error.MissingAdmittedSession;
    try std.testing.expectEqual(@as(usize, 1), reopened.liveness().attached);
    try std.testing.expectError(error.LockBusy, io_mod.acquireTimedAdvisoryLock(&dir, "session.lock", 0));
}

test "SessionHost Host.message rejects invalid profile settings with localized invalid_params and setting key" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var cfg = host_mod.defaultConfig();
    cfg.home_override = home.home;
    const host = try host_mod.Host.create(alloc, .{ .cfg = cfg });
    defer host.destroy();
    const cases = .{
        .{ .settings = "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:9/v1\",\"auth\":{\"type\":\"none\"}}},\"model\":\"local/test-model\",\"language\":\"ja\",\"telemetry\":false}", .key = "telemetry" },
        .{ .settings = "{\"telemetry\":{\"enabled\":\"off\"}}", .key = "telemetry" },
        .{ .settings = "{\"max_agent_steps\":\"many\"}", .key = "max_agent_steps" },
        .{ .settings = "{\"providers\":{\"local\":{\"protocol\":\"bogus\"}}}", .key = "providers" },
        .{ .settings = "{broken", .key = @as(?[]const u8, null) },
    };
    inline for (cases) |case| {
        try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", case.settings);
        inline for (.{ "en", "zh", "ja" }) |locale| {
            var capture: ResponseCapture = .{ .alloc = alloc };
            defer capture.deinit();
            var connection = capture.connection(303, false);
            connection.info.locale = locale;
            connection.info.reirin = true;
            host.connected(&connection);
            defer host.disconnected(&connection);
            var request: std.Io.Writer.Allocating = .init(alloc);
            defer request.deinit();
            try std.json.Stringify.value(.{
                .jsonrpc = "2.0",
                .id = capture.request_id,
                .method = "_reirin/session/create",
                .params = .{ .workspace_root = home.root, .environment = .{ .HOME = home.home }, .model = "local/test-model" },
            }, .{}, &request.writer);
            host.message(&connection, request.written());
            const response = try capture.wait();
            defer response.deinit();
            try std.testing.expect(response.value.object.get("result") == null);
            const failure = response.value.object.get("error").?.object;
            try std.testing.expectEqual(@as(i64, -32000), failure.get("code").?.integer);
            try std.testing.expectEqualStrings("invalid_params", failure.get("data").?.object.get("code").?.string);
            const message = failure.get("message").?.string;
            const expected = @import("../i18n/i18n.zig").app_commands.text(@field(@import("../i18n/i18n.zig").Locale, locale), .host_error_invalid_params);
            try std.testing.expect(std.mem.startsWith(u8, message, expected));
            if (@as(?[]const u8, case.key)) |key| try std.testing.expect(std.mem.find(u8, message, key) != null);
            try std.testing.expectEqual(@as(usize, 0), host.keepAlive().sessions_open);
        }
    }
}

const RouteMatch = struct {
    after: usize = 0,
    timeout: std.Io.Timeout = wait_timeout,
    response_id: ?i64 = null,
    method: []const u8 = "_reirin/session/event",
    event_type: ?[]const u8 = null,
    turn_id: ?[]const u8 = null,
    except_turn_id: ?[]const u8 = null,
    outcome: ?[]const u8 = null,
    member: ?struct {
        collection: []const u8,
        key: []const u8,
        id: []const u8,
        state: ?[]const u8 = null,
        outcome: ?[]const u8 = null,
    } = null,

    fn matches(self: RouteMatch, value: std.json.Value) bool {
        if (value != .object) return false;
        const object = value.object;
        if (self.response_id) |expected| {
            const id = object.get("id") orelse return false;
            return id == .integer and id.integer == expected and (object.get("result") != null or object.get("error") != null);
        }
        const method = object.get("method") orelse return false;
        if (method != .string or !std.mem.eql(u8, method.string, self.method)) return false;
        const params = object.get("params") orelse return false;
        if (params != .object) return false;
        if (self.event_type) |expected| if (!fieldEquals(params, "type", expected)) return false;
        if (self.turn_id) |expected| if (!fieldEquals(params, "turn_id", expected)) return false;
        if (self.except_turn_id) |excluded| if (fieldEquals(params, "turn_id", excluded)) return false;
        if (self.outcome) |expected| if (!fieldEquals(params, "outcome", expected)) return false;
        if (self.member) |member| {
            const rows = params.object.get(member.collection) orelse return false;
            if (rows != .array) return false;
            for (rows.array.items) |row| {
                if (!fieldEquals(row, member.key, member.id)) continue;
                if (member.state) |expected| if (!fieldEquals(row, "state", expected)) continue;
                if (member.outcome) |expected| if (!fieldEquals(row, "outcome", expected)) continue;
                return true;
            }
            return false;
        }
        return true;
    }
};

fn fieldEquals(value: std.json.Value, key: []const u8, expected: []const u8) bool {
    if (value != .object) return false;
    const field = value.object.get(key) orelse return false;
    return field == .string and std.mem.eql(u8, field.string, expected);
}

const CapturedRoute = struct {
    parsed: std.json.Parsed(std.json.Value),
    index: usize,

    fn deinit(self: *CapturedRoute) void {
        self.parsed.deinit();
    }

    fn result(self: CapturedRoute) std.json.Value {
        return self.parsed.value.object.get("result").?;
    }

    fn params(self: CapturedRoute) std.json.Value {
        return self.parsed.value.object.get("params").?;
    }
};

/// A real connected native client. Only the transport's send boundary is
/// captured: creation, drafts, root controls and confirmations use Host.message.
const RouteClient = struct {
    alloc: Allocator,
    host: *host_mod.Host,
    connection: host_mod.Connection,
    session_id: []u8 = &.{},
    draft_revision: u64 = 0,
    next_request: i64 = 1,
    mutex: std.Io.Mutex = .init,
    lines: std.ArrayList([]u8) = .empty,
    reserved_lines: usize = 0,
    waiter: ?*std.Io.Event = null,
    closed: bool = false,

    const PreparedLine = struct { bytes: []u8 };

    fn create(alloc: Allocator, cfg: acp.Config, home: []const u8, workspace: []const u8) !*RouteClient {
        return createWithLogPath(alloc, cfg, home, workspace, null);
    }

    fn createWithLogPath(alloc: Allocator, cfg: acp.Config, home: []const u8, workspace: []const u8, log_path: ?[]const u8) !*RouteClient {
        const self = try alloc.create(RouteClient);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .host = try host_mod.Host.create(alloc, .{ .cfg = cfg }), .connection = undefined };
        errdefer {
            self.host.destroy();
            self.clearLines();
        }
        self.connection = .{ .id = 401, .info = .{ .kind = .desktop, .reirin = true, .locale = "en" }, .ctx = self, .send_fn = receive, .prepare_fn = prepare, .close_fn = close };
        self.host.connected(&self.connection);
        if (log_path) |path| {
            var captured_env: std.json.ObjectMap = .empty;
            defer captured_env.deinit(alloc);
            try captured_env.put(alloc, "HOME", .{ .string = home });
            var preamble: std.json.ObjectMap = .empty;
            defer preamble.deinit(alloc);
            try preamble.put(alloc, "environment", .{ .object = captured_env });
            try preamble.put(alloc, "log_file", .{ .string = path });
            try self.host.configureConnection(&self.connection, .{ .object = preamble });
        }
        var created = try self.call("_reirin/session/create", .{
            .workspace_root = workspace,
            .permission_mode = "full-access",
            .environment = .{ .HOME = home, .SESSION_HOST_ACCEPTANCE_VALUE = "routes" },
        });
        defer created.deinit();
        self.session_id = try alloc.dupe(u8, created.result().object.get("session").?.object.get("session_id").?.string);
        return self;
    }

    fn connectAcp(alloc: Allocator, cfg: acp.Config) !*RouteClient {
        const self = try alloc.create(RouteClient);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .host = try host_mod.Host.create(alloc, .{ .cfg = cfg }), .connection = undefined };
        self.connection = .{ .id = 401, .info = .{ .kind = .acp, .locale = "en" }, .ctx = self, .send_fn = receive, .prepare_fn = prepare, .close_fn = close };
        self.host.connected(&self.connection);
        return self;
    }

    fn destroy(self: *RouteClient) void {
        self.host.destroy();
        self.clearLines();
        self.alloc.free(self.session_id);
        const alloc = self.alloc;
        alloc.destroy(self);
    }

    fn clearLines(self: *RouteClient) void {
        std.debug.assert(self.reserved_lines == 0);
        for (self.lines.items) |line| self.alloc.free(line);
        self.lines.deinit(self.alloc);
        self.lines = .empty;
    }

    fn close(raw: *anyopaque) void {
        const self: *RouteClient = @ptrCast(@alignCast(raw));
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.closed = true;
    }

    fn receive(raw: *anyopaque, line: []const u8) host_mod.SendError!void {
        var prepared = try prepare(raw, line);
        prepared.commit();
    }

    fn prepare(raw: *anyopaque, line: []const u8) host_mod.SendError!host_mod.PreparedSend {
        const self: *RouteClient = @ptrCast(@alignCast(raw));
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.closed) return .disconnected;
        const prepared = try self.alloc.create(PreparedLine);
        errdefer self.alloc.destroy(prepared);
        prepared.bytes = try self.alloc.dupe(u8, line);
        errdefer self.alloc.free(prepared.bytes);
        try self.lines.ensureTotalCapacity(self.alloc, self.lines.items.len + self.reserved_lines + 1);
        self.reserved_lines += 1;
        return .{ .frame = .{ .ctx = self, .token = prepared, .commit_fn = commit, .discard_fn = discard } };
    }

    fn commit(raw: *anyopaque, token: *anyopaque) void {
        const self: *RouteClient = @ptrCast(@alignCast(raw));
        const prepared: *PreparedLine = @ptrCast(@alignCast(token));
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.reserved_lines -= 1;
        self.lines.appendAssumeCapacity(prepared.bytes);
        self.alloc.destroy(prepared);
        if (self.waiter) |waiter| waiter.set(io_mod.getIo());
    }

    fn discard(raw: *anyopaque, token: *anyopaque) void {
        const self: *RouteClient = @ptrCast(@alignCast(raw));
        const prepared: *PreparedLine = @ptrCast(@alignCast(token));
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.reserved_lines -= 1;
        self.alloc.free(prepared.bytes);
        self.alloc.destroy(prepared);
    }

    fn request(self: *RouteClient, method: []const u8, params: anytype) !CapturedRoute {
        const id = self.next_request;
        self.next_request += 1;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = params }, .{}, &out.writer);
        self.host.message(&self.connection, out.written());
        return self.wait(.{ .response_id = id });
    }

    fn call(self: *RouteClient, method: []const u8, params: anytype) !CapturedRoute {
        var response = try self.request(method, params);
        errdefer response.deinit();
        if (response.parsed.value.object.get("error")) |failure| {
            const encoded = try std.json.Stringify.valueAlloc(self.alloc, failure, .{});
            defer self.alloc.free(encoded);
            std.debug.print("Host route {s} rejected: {s}\n", .{ method, encoded });
            return error.HostRouteRejected;
        }
        return response;
    }

    fn wait(self: *RouteClient, match: RouteMatch) !CapturedRoute {
        errdefer std.debug.print("Host route wait failed: response={d} event={s} turn={s} after={d}\n", .{ match.response_id orelse -1, match.event_type orelse "", match.turn_id orelse "", match.after });
        const timeout = match.timeout.toDeadline(io_mod.getIo());
        var index = match.after;
        while (true) {
            var changed: std.Io.Event = .unset;
            self.mutex.lockUncancelable(io_mod.getIo());
            while (index < self.lines.items.len) : (index += 1) {
                const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, self.lines.items[index], .{ .allocate = .alloc_always }) catch |err| {
                    self.mutex.unlock(io_mod.getIo());
                    return err;
                };
                if (match.matches(parsed.value)) {
                    self.mutex.unlock(io_mod.getIo());
                    return .{ .parsed = parsed, .index = index };
                }
                parsed.deinit();
            }
            // Registration and scanning share the send mutex: an event cannot
            // slip between the final scan and installing this stack-owned wake.
            self.waiter = &changed;
            self.mutex.unlock(io_mod.getIo());
            const waited = changed.waitTimeout(io_mod.getIo(), timeout);
            self.mutex.lockUncancelable(io_mod.getIo());
            self.waiter = null;
            self.mutex.unlock(io_mod.getIo());
            try waited;
        }
    }

    fn submitText(self: *RouteClient, text: []const u8, mode: []const u8) !?[]u8 {
        var updated = try self.call("_reirin/draft/update", .{ .session_id = self.session_id, .base_revision = self.draft_revision, .text = text, .attachments = &.{}, .skills = &.{} });
        defer updated.deinit();
        self.draft_revision = @intCast(updated.result().object.get("revision").?.integer);
        var submitted = try self.call("_reirin/turn/submit", .{ .session_id = self.session_id, .draft_revision = self.draft_revision, .mode = mode });
        defer submitted.deinit();
        self.draft_revision += 1;
        const id = submitted.result().object.get("turn_id") orelse return null;
        return if (id == .null) null else try self.alloc.dupe(u8, id.string);
    }

    /// Clients own the confirmation: the request cancels without opening one.
    fn cancelTarget(self: *RouteClient, method: []const u8, target: []const u8) !void {
        var requested = if (std.mem.eql(u8, method, "_reirin/child/cancel"))
            try self.call(method, .{ .session_id = self.session_id, .child_id = target })
        else
            try self.call(method, .{ .session_id = self.session_id, .turn_id = target });
        defer requested.deinit();
        try std.testing.expectEqual(@as(usize, 0), self.session().interactions.pendingCount());
    }

    fn session(self: *RouteClient) *session_host.SessionHost {
        return self.host.registry.get(self.session_id).?;
    }
};

fn seedMemoryStartupUsage(alloc: Allocator, home: []const u8) !void {
    var ledger: @import("../session/profile_usage_runtime.zig").Runtime = .{};
    defer ledger.deinit(alloc);
    try std.testing.expectEqual(.available, try ledger.initialize(alloc, home));
    const sink = ledger.publisherSink(alloc);
    try sink.publish(sink.context, .{ .generation = .{
        .id = @constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"),
        .created_at_ms = @max(io_mod.milliTimestamp() - 1, 0),
        .model = @constCast(fixture_model),
        .input_tokens = 9,
        .output_tokens = 3,
        .cache_read_tokens = 0,
        .cache_write_tokens = 0,
        .reasoning_tokens = null,
        .total_cost = 0.25,
    } });
}

test "SessionHost native unsafe storage starts real memory turns attachments and independent usage retry" {
    try test_tier.requireSlow();
    if (@import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "requires POSIX symlinks");
    const alloc = std.testing.allocator;
    inline for (.{ false, true }) |unsafe_profile| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        try test_env.writeTempFile(&home.tmp, "rejected-target", "untouched private target");
        if (!unsafe_profile) try seedMemoryStartupUsage(alloc, home.home);
        const link = if (unsafe_profile) ".reirin" else ".reirin/sessions";
        try home.tmp.dir.symLink(io_mod.getIo(), if (unsafe_profile) "rejected-target" else "../rejected-target", link, .{});
        var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "MEMORY_STORAGE_ANSWER" }});
        defer gateway.deinit();
        var cfg = config(home.home, &gateway);
        cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider(), .fallback_model_capabilities_fn = snapshotVisionCapabilities };
        const client = try RouteClient.create(alloc, cfg, home.home, home.root);
        defer client.destroy();
        const session = client.session();
        try std.testing.expect(session.state().?.store == null);
        try std.testing.expect(session.state().?.writable == null);
        try std.testing.expect(!session.state().?.deferred_model_persistence);
        try std.testing.expect(session.drafts.?.dir == null);
        try std.testing.expect(session.backgrounds.store != null);
        try std.testing.expect(session.backgrounds.store.?.canonical == null);
        try std.testing.expect(session.backgrounds.store.?.dir == null);
        try std.testing.expect(session.memoryBlobStore() != null);
        var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
        defer attached.deinit();
        try std.testing.expectEqualStrings(client.session_id, attached.result().object.get("snapshot").?.object.get("session").?.object.get("session_id").?.string);
        var shared: RouteClient = .{ .alloc = alloc, .host = client.host, .connection = undefined };
        defer shared.clearLines();
        shared.connection = .{ .id = 402, .info = .{ .kind = .desktop, .reirin = true, .locale = "en" }, .ctx = &shared, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
        client.host.connected(&shared.connection);
        defer client.host.disconnected(&shared.connection);
        var shared_attach = try shared.call("_reirin/session/attach", .{ .session_id = client.session_id });
        defer shared_attach.deinit();
        try std.testing.expectEqualStrings(client.session_id, shared_attach.result().object.get("snapshot").?.object.get("session").?.object.get("session_id").?.string);
        const other = try client.host.registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
        try std.testing.expect(!std.mem.eql(u8, session.id(), other.id()));
        // Optional store initialization is silent, unlike a failed writer start.
        try std.testing.expectEqual(@as(usize, 0), session.transcript.blocks.items.len);
        if (unsafe_profile) {
            var unavailable = try client.request("_reirin/usage/get", .{ .session_id = client.session_id, .scope = "days_30" });
            defer unavailable.deinit();
            try std.testing.expect(unavailable.parsed.value.object.get("error") != null);
            try std.testing.expect(!session.state().?.session_rt.profile_usage.isAvailable());
        } else {
            var partial = try client.call("_reirin/usage/get", .{ .session_id = client.session_id, .scope = "days_30" });
            defer partial.deinit();
            try std.testing.expectEqualStrings("incomplete", partial.result().object.get("completeness").?.string);
            try std.testing.expectEqual(@as(i64, 12), partial.result().object.get("totals").?.object.get("total_tokens").?.integer);
        }
        const png = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(snapshot_png));
        defer alloc.free(png);
        try std.base64.standard.Decoder.decode(png, snapshot_png);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(png, &digest, .{});
        const sha256 = std.fmt.bytesToHex(digest, .lower);
        var uploaded = try client.call("_reirin/blob/put", .{ .mime_type = "image/png", .name = "memory.png", .size = png.len, .sha256 = &sha256 });
        defer uploaded.deinit();
        const blob_id = uploaded.result().object.get("blob_id").?.string;
        var wrong_uploader = try shared.request("_reirin/blob/chunk", .{ .blob_id = blob_id, .offset = 0, .data_b64 = snapshot_png });
        defer wrong_uploader.deinit();
        try std.testing.expect(wrong_uploader.parsed.value.object.get("error") != null);
        var chunked = try client.call("_reirin/blob/chunk", .{ .blob_id = blob_id, .offset = 0, .data_b64 = snapshot_png });
        defer chunked.deinit();
        var preview = try client.call("_reirin/blob/get", .{ .blob_id = blob_id, .offset = 0, .length = png.len });
        defer preview.deinit();
        try std.testing.expectEqualStrings(snapshot_png, preview.result().object.get("data_b64").?.string);
        var pasted = try client.call("_reirin/clipboard/image", .{ .session_id = client.session_id, .blob_id = blob_id });
        defer pasted.deinit();
        var shared_preview = try shared.call("_reirin/blob/get", .{ .blob_id = blob_id, .offset = 0, .length = png.len });
        defer shared_preview.deinit();
        try std.testing.expectEqualStrings(snapshot_png, shared_preview.result().object.get("data_b64").?.string);
        var draft = try session.drafts.?.snapshot(alloc);
        defer draft.deinit();
        var updated = try client.call("_reirin/draft/update", .{ .session_id = client.session_id, .base_revision = draft.draft.revision, .text = "MEMORY_STORAGE_REQUEST", .attachments = draft.draft.attachments, .skills = &.{} });
        defer updated.deinit();
        if (unsafe_profile) {
            // Native unsaved turns retain the same restore-admission lease as
            // durable turns. Reject unsafe workspace coordination, preserving
            // the complete memory draft, then retry after a safe replacement.
            var refused = try client.request("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = updated.result().object.get("revision").?.integer, .mode = "prompt" });
            defer refused.deinit();
            try std.testing.expect(refused.parsed.value.object.get("error") != null);
            try std.testing.expectEqualStrings("request failed: DurablePathUnsafe", refused.parsed.value.object.get("error").?.object.get("message").?.string);
            shared.connection.info.locale = "zh";
            var localized_attach = try shared.call("_reirin/session/attach", .{ .session_id = client.session_id });
            defer localized_attach.deinit();
            var localized_refusal = try shared.request("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = updated.result().object.get("revision").?.integer, .mode = "prompt" });
            defer localized_refusal.deinit();
            try std.testing.expectEqualStrings("请求失败: DurablePathUnsafe", localized_refusal.parsed.value.object.get("error").?.object.get("message").?.string);
            try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
            var retained = try session.drafts.?.snapshot(alloc);
            defer retained.deinit();
            try std.testing.expectEqual(@as(u64, @intCast(updated.result().object.get("revision").?.integer)), retained.draft.revision);
            try std.testing.expectEqualStrings("MEMORY_STORAGE_REQUEST", retained.draft.text);
            try std.testing.expectEqual(@as(usize, 1), retained.draft.attachments.len);
            try std.testing.expectEqualStrings(blob_id, retained.draft.attachments[0].blob_id);
            try std.testing.expectEqual(.sym_link, (try home.tmp.dir.statFile(io_mod.getIo(), link, .{ .follow_symlinks = false })).kind);
            try home.tmp.dir.deleteFile(io_mod.getIo(), link);
            try seedMemoryStartupUsage(alloc, home.home);
            // Query retry is the host seam used by the client's R action.
            var retried = try client.call("_reirin/usage/get", .{ .session_id = client.session_id, .scope = "days_30" });
            defer retried.deinit();
            try std.testing.expectEqual(@as(i64, 12), retried.result().object.get("totals").?.object.get("total_tokens").?.integer);
            try std.testing.expect(session.state().?.session_rt.profile_usage.isAvailable());
            try std.testing.expect(session.state().?.store == null);
        }
        var submitted = try client.call("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = updated.result().object.get("revision").?.integer, .mode = "prompt" });
        defer submitted.deinit();
        var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = submitted.result().object.get("turn_id").?.string, .outcome = "completed" });
        defer finished.deinit();
        try expectTranscript(session, &.{"MEMORY_STORAGE_ANSWER"}, "absent");
        try support.expectBodyContains(&gateway, 0, "MEMORY_STORAGE_REQUEST");
        try std.testing.expectEqual(@as(usize, 1), session.state().?.session_rt.historyLen());
        const trace = try session.blobs.?.importBytesForOwner(.{ .session_id = session.id(), .entity_id = "memory-trace", .lifetime = .until_park }, "text/plain", "memory-trace.txt", "real memory trace bytes");
        const trace_id = try alloc.dupe(u8, trace.blob_id);
        defer alloc.free(trace_id);
        var trace_download = try client.call("_reirin/blob/get", .{ .blob_id = trace_id, .offset = 0, .length = 1024 });
        defer trace_download.deinit();
        try std.testing.expectEqualStrings("cmVhbCBtZW1vcnkgdHJhY2UgYnl0ZXM=", trace_download.result().object.get("data_b64").?.string);
        var shared_detach = try shared.call("_reirin/session/detach", .{ .session_id = client.session_id });
        defer shared_detach.deinit();
        var closed = try client.call("_reirin/session/detach", .{ .session_id = client.session_id, .close = true, .resume_handoff = true });
        defer closed.deinit();
        try std.testing.expect(closed.result().object.get("resume_session_id").? == .null);
        try std.testing.expect(session.state() == null);
        try std.testing.expectError(error.BlobNotFound, session.memoryBlobStore().?.getVerified(alloc, blob_id));
        try std.testing.expectError(error.BlobNotFound, session.memoryBlobStore().?.getVerified(alloc, trace_id));
        const unchanged = try home.tmp.dir.readFileAlloc(io_mod.getIo(), "rejected-target", alloc, .unlimited);
        defer alloc.free(unchanged);
        try std.testing.expectEqualStrings("untouched private target", unchanged);
        if (!unsafe_profile) try std.testing.expectEqual(.sym_link, (try home.tmp.dir.statFile(io_mod.getIo(), link, .{ .follow_symlinks = false })).kind);
    }
}

test "SessionHost native memory startup never replaces explicit resume or plain ACP failures" {
    try test_tier.requireSlow();
    if (@import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "requires POSIX symlinks");
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try test_env.writeTempFile(&home.tmp, "rejected-target", "untouched");
    try home.tmp.dir.createDir(io_mod.getIo(), ".reirin", io_mod.private_dir_permissions);
    try home.tmp.dir.symLink(io_mod.getIo(), "../rejected-target", ".reirin/sessions", .{});
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const cfg = config(home.home, &gateway);
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    var rejected = try client.request("_reirin/session/attach", .{ .session_id = "requested-durable-session", .workspace_root = home.root });
    defer rejected.deinit();
    try std.testing.expect(rejected.parsed.value.object.get("error") != null);
    try std.testing.expect(client.session().state().?.store == null);
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    try std.testing.expectError(error.SessionRuntimeRejected, session_host.SessionHost.create(alloc, cfg, .{ .workspace_root = home.root, .environment = &home.environ, .acp_params = "{\"mcpServers\":[]}", .acp_request_id = .{ .integer = 1 }, .acp_output = &output.writer }));
    try std.testing.expect(std.mem.find(u8, output.written(), "Session store not available") != null);
    inline for (.{ false, true }) |acp_resume| {
        var load_output: std.Io.Writer.Allocating = .init(alloc);
        defer load_output.deinit();
        try std.testing.expectError(error.SessionRuntimeRejected, session_host.SessionHost.load(alloc, cfg, .{ .session_id = "requested-durable-session", .workspace_root = home.root, .environment = &home.environ, .acp_params = "{\"sessionId\":\"requested-durable-session\",\"mcpServers\":[]}", .acp_resume = acp_resume, .acp_request_id = .{ .integer = 2 }, .acp_output = &load_output.writer }));
        try std.testing.expect(std.mem.find(u8, load_output.written(), "\"error\"") != null);
    }
    const unchanged = try home.tmp.dir.readFileAlloc(io_mod.getIo(), "rejected-target", alloc, .unlimited);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings("untouched", unchanged);
}

test "SessionHost native unsafe profile shell creates and shares a live memory identity before provider setup" {
    try test_tier.requireSlow();
    if (@import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "requires POSIX symlinks");
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, "rejected-profile/settings.json", provider_settings);
    try home.tmp.dir.symLink(io_mod.getIo(), "rejected-profile", ".reirin", .{ .is_directory = true });
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.auth_mode = .local;
    cfg.minimal_kernel = false;
    cfg.provider_set.host_settings_json = null;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const session = client.session();
    try std.testing.expect(session.state().?.store == null);
    try std.testing.expect(session.state().?.writable == null);
    try std.testing.expect(!session.state().?.deferred_model_persistence);
    try std.testing.expect(session.memoryBlobStore() != null);
    try std.testing.expect(!session.state().?.provider.isSelected());
    try std.testing.expectEqual(@as(usize, 0), session.state().?.model.len);
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer attached.deinit();
    try std.testing.expectEqualStrings(client.session_id, attached.result().object.get("snapshot").?.object.get("session").?.object.get("session_id").?.string);
    var status = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/status" });
    defer status.deinit();
    var unavailable = try client.request("_reirin/usage/get", .{ .session_id = client.session_id, .scope = "days_30" });
    defer unavailable.deinit();
    try std.testing.expect(unavailable.parsed.value.object.get("error") != null);
    try std.testing.expectEqual(.sym_link, (try home.tmp.dir.statFile(io_mod.getIo(), ".reirin", .{ .follow_symlinks = false })).kind);
    const unchanged = try home.tmp.dir.readFileAlloc(io_mod.getIo(), "rejected-profile/settings.json", alloc, .unlimited);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(provider_settings, unchanged);
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.access(io_mod.getIo(), "rejected-profile/sessions", .{}));
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.access(io_mod.getIo(), "rejected-profile/daemon", .{}));
}

test "SessionHost memory blob uploads share one connection quota across sessions and release on disconnect" {
    try test_tier.requireSlow();
    if (@import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "requires POSIX symlinks");
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try test_env.writeTempFile(&home.tmp, "rejected-target", "untouched");
    try home.tmp.dir.symLink(io_mod.getIo(), "rejected-target", ".reirin", .{});
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("x", &digest, .{});
    const sha256 = std.fmt.bytesToHex(digest, .lower);
    var reserved = try client.call("_reirin/blob/put", .{ .mime_type = "text/plain", .size = @import("blob_leases.zig").max_unattached_bytes_per_connection, .sha256 = &sha256 });
    defer reserved.deinit();
    var second = try client.call("_reirin/session/create", .{ .workspace_root = home.root, .environment = .{ .HOME = home.home } });
    defer second.deinit();
    const second_id = second.result().object.get("session").?.object.get("session_id").?.string;
    var over_budget = try client.request("_reirin/blob/put", .{ .mime_type = "text/plain", .size = 1, .sha256 = &sha256 });
    defer over_budget.deinit();
    try std.testing.expect(over_budget.parsed.value.object.get("error") != null);
    client.host.disconnected(&client.connection);
    client.host.connected(&client.connection);
    var reattached = try client.call("_reirin/session/attach", .{ .session_id = second_id });
    defer reattached.deinit();
    var uploaded = try client.call("_reirin/blob/put", .{ .mime_type = "text/plain", .size = 1, .sha256 = &sha256 });
    defer uploaded.deinit();
    const blob_id = uploaded.result().object.get("blob_id").?.string;
    var chunked = try client.call("_reirin/blob/chunk", .{ .blob_id = blob_id, .offset = 0, .data_b64 = "eA==" });
    defer chunked.deinit();
    var downloaded = try client.call("_reirin/blob/get", .{ .blob_id = blob_id, .offset = 0, .length = 1 });
    defer downloaded.deinit();
    try std.testing.expectEqualStrings("eA==", downloaded.result().object.get("data_b64").?.string);
    const unchanged = try home.tmp.dir.readFileAlloc(io_mod.getIo(), "rejected-target", alloc, .unlimited);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings("untouched", unchanged);
}

test "route capture reserves all outstanding frames before allocation-free commits" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var client: RouteClient = .{ .alloc = failing.allocator(), .host = undefined, .connection = undefined };
    defer client.clearLines();
    var prepared = [_]host_mod.PreparedSend{.disconnected} ** 24;
    defer for (&prepared) |*delivery| delivery.deinit();
    for (&prepared) |*delivery| delivery.* = try RouteClient.prepare(&client, "reserved frame");
    try std.testing.expectEqual(prepared.len, client.reserved_lines);
    try std.testing.expectEqual(@as(usize, 0), client.lines.items.len);
    failing.fail_index = failing.alloc_index;
    for (&prepared, 0..) |*delivery, index| {
        if (index % 2 == 0) delivery.deinit() else delivery.commit();
    }
    try std.testing.expectEqual(@as(usize, 0), client.reserved_lines);
    try std.testing.expectEqual(@as(usize, 12), client.lines.items.len);
    for (client.lines.items) |line| try std.testing.expectEqualStrings("reserved frame", line);
}

test "response capture rolls back staged effects and commits without allocation" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var capture: ResponseCapture = .{ .alloc = failing.allocator() };
    defer capture.deinit();
    const line = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"stopReason\":\"cancelled\"}}";
    var aborted = try ResponseCapture.prepare(&capture, line);
    try std.testing.expect(capture.response_reserved);
    try std.testing.expect(capture.response == null);
    try std.testing.expect(!capture.prompt_cancelled.isSet());
    aborted.deinit();
    try std.testing.expect(!capture.response_reserved);
    var accepted = try ResponseCapture.prepare(&capture, line);
    defer accepted.deinit();
    failing.fail_index = failing.alloc_index;
    accepted.commit();
    try std.testing.expect(!capture.response_reserved);
    try std.testing.expect(capture.prompt_cancelled.isSet());
    try std.testing.expect(capture.received.isSet());
    try std.testing.expectEqualStrings(line, capture.response.?);
}

/// Holding the existing fixture at its content callback keeps a real provider
/// request live while control requests traverse the host. No sleep/poll loop.
const HeldProvider = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    session_id: ?[]const u8 = null,

    fn onChunk(raw: *anyopaque, request: stream_provider.ModelRequest) !void {
        const self: *HeldProvider = @ptrCast(@alignCast(raw));
        self.cancel_flag = request.cancel_flag;
        self.session_id = request.session_id;
        self.entered.set(io_mod.getIo());
        try self.release.waitTimeout(io_mod.getIo(), wait_timeout);
    }

    fn install(self: *HeldProvider, gateway: *support.FakeGateway) void {
        gateway.on_content_chunk_ctx = self;
        gateway.on_content_chunk = onChunk;
    }
};

fn expectAcpClaimBusy(response: std.json.Value) !void {
    try std.testing.expect(response.object.get("result") == null);
    const failure = response.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32603), failure.get("code").?.integer);
    try std.testing.expectEqualStrings("Session is busy", failure.get("message").?.string);
}

fn expectAcpRestored(response: std.json.Value, session: *session_host.SessionHost, id: []const u8) !void {
    const result = response.object.get("result").?.object;
    try std.testing.expect(result.get("sessionId") == null);
    try std.testing.expectEqualStrings(id, session.id());
    const active = session.state().?;
    try std.testing.expectEqualStrings(active.mode, result.get("modes").?.object.get("currentModeId").?.string);
    const options = result.get("configOptions").?.array.items;
    for (options) |option| {
        if (!fieldEquals(option, "id", "model")) continue;
        try std.testing.expectEqualStrings(active.model, option.object.get("currentValue").?.string);
        return;
    }
    return error.MissingRestoredModelOption;
}

test "SessionHost ACP target switches cancel the previous owned prompt only after target admission succeeds" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    inline for (.{ "session/new", "session/load", "session/resume" }) |method| {
        inline for (.{ false, true }) |shared| {
            var home: test_env.LeaseHome = undefined;
            try home.install(alloc);
            defer home.deinit(alloc);
            const sync_guard = io_mod.suppressDurableSyncForTest();
            defer sync_guard.restore();
            const ToolCall = @import("../shared/types.zig").ToolCall;
            const writes = [_]ToolCall{.{ .id = "switch-owned-write", .name = "write_file", .arguments_json = "{\"path\":\"switch-owned.txt\",\"content\":\"MUST_NOT_BE_WRITTEN\"}" }};
            var gateway = support.FakeGateway.init(alloc, &.{.{ .tool_calls = &writes }});
            defer gateway.deinit();
            var cfg = config(home.home, &gateway);
            cfg.allow_native_tools = true;
            cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider(), .fallback_model_capabilities_fn = routeCapabilities };
            var owner: ResponseCapture = .{ .alloc = alloc };
            defer owner.deinit();
            var other: ResponseCapture = .{ .alloc = alloc };
            defer other.deinit();
            var meta: ResponseCapture = .{ .alloc = alloc };
            defer meta.deinit();
            var owner_conn = owner.connection(611, true);
            var other_conn = other.connection(612, true);
            var meta_conn = meta.connection(613, false);
            meta_conn.info.reirin = true;
            const host = try host_mod.Host.create(alloc, .{ .cfg = cfg });
            defer host.destroy();
            host.connected(&owner_conn);
            host.connected(&other_conn);
            host.connected(&meta_conn);
            var created = try owner.request(host, &owner_conn, "session/new", .{ .cwd = home.root, .mcpServers = &.{} });
            defer created.deinit();
            try std.testing.expect(created.value.object.get("error") == null);
            const previous_id = try alloc.dupe(u8, created.value.object.get("result").?.object.get("sessionId").?.string);
            defer alloc.free(previous_id);
            const previous = host.registry.get(previous_id).?;
            // The default mode is auto, which admits a routine workspace write
            // without asking; the ACP client selects ask to receive the prompt.
            var asking = try owner.request(host, &owner_conn, "session/set_mode", .{ .sessionId = previous_id, .modeId = "ask" });
            defer asking.deinit();
            try std.testing.expect(asking.value.object.get("error") == null);
            if (shared) {
                var attached = try meta.request(host, &meta_conn, "_reirin/session/attach", .{ .session_id = previous_id });
                defer attached.deinit();
                try std.testing.expect(attached.value.object.get("error") == null);
            }
            var prepared_id: ?[]u8 = null;
            defer if (prepared_id) |id| alloc.free(id);
            if (!std.mem.eql(u8, method, "session/new")) {
                const prepared = try host.registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
                prepared_id = try alloc.dupe(u8, prepared.id());
            }
            try submit(&host.registry, &owner_conn, previous_id, "SWITCH_OWNED_PERMISSION_WAIT");
            try owner.permission_requested.waitTimeout(io_mod.getIo(), wait_timeout);
            const root = previous.backgrounds.foreground().?;
            var failed = try owner.request(host, &owner_conn, "session/load", .{ .sessionId = "missing-switch-target", .cwd = home.root, .mcpServers = &.{} });
            defer failed.deinit();
            try std.testing.expect(failed.value.object.get("error") != null);
            try std.testing.expect(!root.state.cancel_flag.load(.acquire));
            try std.testing.expect(!owner.prompt_cancelled.isSet());
            try std.testing.expect(previous.running.load(.acquire));
            var still_claimed = try other.request(host, &other_conn, "session/load", .{ .sessionId = previous_id, .cwd = home.root, .mcpServers = &.{} });
            defer still_claimed.deinit();
            try expectAcpClaimBusy(still_claimed.value);
            owner.require_prompt_cancelled = true;
            var switched = if (std.mem.eql(u8, method, "session/new"))
                try owner.request(host, &owner_conn, method, .{ .cwd = home.root, .mcpServers = &.{} })
            else
                try owner.request(host, &owner_conn, method, .{ .sessionId = prepared_id.?, .cwd = home.root, .mcpServers = &.{} });
            defer switched.deinit();
            try std.testing.expect(switched.value.object.get("error") == null);
            try std.testing.expect(owner.prompt_cancelled.isSet());
            try std.testing.expect(!owner.response_preceded_cancellation);
            const target_id = if (prepared_id) |id| id else switched.value.object.get("result").?.object.get("sessionId").?.string;
            try std.testing.expect(host.registry.get(target_id) != null);
            if (shared) {
                try std.testing.expect(host.registry.get(previous_id) == previous);
                try std.testing.expectEqual(@as(usize, 1), previous.liveness().attached);
                try std.testing.expect(root.state.cancel_flag.load(.acquire));
                try std.testing.expect(!root.owner.hasThread());
            } else {
                try std.testing.expect(previous.state() == null);
                try std.testing.expect(host.registry.get(previous_id) == null);
            }
            var previous_available = try other.request(host, &other_conn, "session/load", .{ .sessionId = previous_id, .cwd = home.root, .mcpServers = &.{} });
            defer previous_available.deinit();
            try std.testing.expect(previous_available.value.object.get("error") == null);
            try expectAcpRestored(previous_available.value, host.registry.get(previous_id).?, previous_id);
            var target_claimed = try other.request(host, &other_conn, "session/load", .{ .sessionId = target_id, .cwd = home.root, .mcpServers = &.{} });
            defer target_claimed.deinit();
            try expectAcpClaimBusy(target_claimed.value);
            try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        }
    }
}

test "SessionHost ACP claim rejects another plain load and resume until explicit close" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var owner: ResponseCapture = .{ .alloc = alloc };
    defer owner.deinit();
    var other: ResponseCapture = .{ .alloc = alloc };
    defer other.deinit();
    var owner_conn = owner.connection(601, true);
    var other_conn = other.connection(602, true);
    const host = try host_mod.Host.create(alloc, .{ .cfg = config(home.home, &gateway) });
    defer host.destroy();
    host.connected(&owner_conn);
    host.connected(&other_conn);
    var created = try owner.request(host, &owner_conn, "session/new", .{ .cwd = home.root, .mcpServers = &.{} });
    defer created.deinit();
    try std.testing.expect(created.value.object.get("error") == null);
    const id = try alloc.dupe(u8, created.value.object.get("result").?.object.get("sessionId").?.string);
    defer alloc.free(id);
    const original = host.registry.get(id).?;
    inline for (.{ "session/load", "session/resume" }) |method| {
        var rejected = try other.request(host, &other_conn, method, .{ .sessionId = id, .cwd = home.root, .mcpServers = &.{} });
        defer rejected.deinit();
        try expectAcpClaimBusy(rejected.value);
    }
    var same_owner = try owner.request(host, &owner_conn, "session/load", .{ .sessionId = id, .cwd = home.root, .mcpServers = &.{} });
    defer same_owner.deinit();
    try std.testing.expect(same_owner.value.object.get("error") == null);
    var closed = try owner.request(host, &owner_conn, "session/close", .{ .sessionId = id });
    defer closed.deinit();
    try std.testing.expect(closed.value.object.get("error") == null);
    try std.testing.expect(original.state() == null);
    var admitted = try other.request(host, &other_conn, "session/resume", .{ .sessionId = id, .cwd = home.root, .mcpServers = &.{} });
    defer admitted.deinit();
    try std.testing.expect(admitted.value.object.get("error") == null);
    try expectAcpRestored(admitted.value, original, id);
    try std.testing.expect(host.registry.get(id) == original);
}

test "SessionHost ACP disconnect and EOF release every claim including detached session attachments" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    inline for (.{ false, true }) |ordered_eof| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        var gateway = support.FakeGateway.init(alloc, &.{});
        defer gateway.deinit();
        var owner: ResponseCapture = .{ .alloc = alloc };
        defer owner.deinit();
        var other: ResponseCapture = .{ .alloc = alloc };
        defer other.deinit();
        var owner_conn = owner.connection(603, true);
        var other_conn = other.connection(604, true);
        const host = try host_mod.Host.create(alloc, .{ .cfg = config(home.home, &gateway) });
        defer host.destroy();
        host.connected(&owner_conn);
        host.connected(&other_conn);
        var ids: [2][]u8 = undefined;
        var initialized: usize = 0;
        defer for (ids[0..initialized]) |id| alloc.free(id);
        for (&ids) |*id| {
            var created = try owner.request(host, &owner_conn, "session/new", .{ .cwd = home.root, .mcpServers = &.{} });
            defer created.deinit();
            try std.testing.expect(created.value.object.get("error") == null);
            id.* = try alloc.dupe(u8, created.value.object.get("result").?.object.get("sessionId").?.string);
            initialized += 1;
            if (initialized == 1) {
                var detached = try owner.request(host, &owner_conn, "_reirin/session/detach", .{ .session_id = ids[0] });
                defer detached.deinit();
                try std.testing.expect(detached.value.object.get("error") == null);
            }
        }
        for (ids) |id| {
            var rejected = try other.request(host, &other_conn, "session/load", .{ .sessionId = id, .cwd = home.root, .mcpServers = &.{} });
            defer rejected.deinit();
            try expectAcpClaimBusy(rejected.value);
        }
        if (ordered_eof) host.eof(&owner_conn) else host.disconnected(&owner_conn);
        host.disconnected(&owner_conn);
        for (ids) |id| {
            try std.testing.expect(host.registry.get(id) == null);
            var admitted = try other.request(host, &other_conn, "session/load", .{ .sessionId = id, .cwd = home.root, .mcpServers = &.{} });
            defer admitted.deinit();
            try std.testing.expect(admitted.value.object.get("error") == null);
            const restored = host.registry.get(id) orelse return error.MissingRestoredSession;
            try expectAcpRestored(admitted.value, restored, id);
        }
    }
}

test "SessionHost meta attachments never claim and survive release of a plain ACP claim" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var meta: ResponseCapture = .{ .alloc = alloc };
    defer meta.deinit();
    var owner: ResponseCapture = .{ .alloc = alloc };
    defer owner.deinit();
    var other: ResponseCapture = .{ .alloc = alloc };
    defer other.deinit();
    var meta_conn = meta.connection(605, true);
    meta_conn.info.reirin = true;
    var owner_conn = owner.connection(606, true);
    var other_conn = other.connection(607, true);
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    client.host.connected(&meta_conn);
    client.host.connected(&owner_conn);
    client.host.connected(&other_conn);
    const original = client.session();
    var meta_loaded = try meta.request(client.host, &meta_conn, "session/load", .{ .sessionId = client.session_id, .cwd = home.root, .mcpServers = &.{} });
    defer meta_loaded.deinit();
    try std.testing.expect(meta_loaded.value.object.get("error") == null);
    var claimed = try owner.request(client.host, &owner_conn, "session/load", .{ .sessionId = client.session_id, .cwd = home.root, .mcpServers = &.{} });
    defer claimed.deinit();
    try std.testing.expect(claimed.value.object.get("error") == null);
    var rejected = try other.request(client.host, &other_conn, "session/resume", .{ .sessionId = client.session_id, .cwd = home.root, .mcpServers = &.{} });
    defer rejected.deinit();
    try expectAcpClaimBusy(rejected.value);
    var closed = try owner.request(client.host, &owner_conn, "session/close", .{ .sessionId = client.session_id });
    defer closed.deinit();
    try std.testing.expect(closed.value.object.get("error") == null);
    try std.testing.expect(client.session() == original);
    try std.testing.expectEqual(@as(usize, 2), original.liveness().attached);
    var admitted = try other.request(client.host, &other_conn, "session/load", .{ .sessionId = client.session_id, .cwd = home.root, .mcpServers = &.{} });
    defer admitted.deinit();
    try std.testing.expect(admitted.value.object.get("error") == null);
    client.host.disconnected(&meta_conn);
    var still_claimed = try owner.request(client.host, &owner_conn, "session/load", .{ .sessionId = client.session_id, .cwd = home.root, .mcpServers = &.{} });
    defer still_claimed.deinit();
    try expectAcpClaimBusy(still_claimed.value);
    try std.testing.expect(client.session() == original);
}

test "SessionHost rejected ACP admission neither leaks a new claim nor releases an existing owner" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var first: ResponseCapture = .{ .alloc = alloc };
    defer first.deinit();
    var owner: ResponseCapture = .{ .alloc = alloc };
    defer owner.deinit();
    var other: ResponseCapture = .{ .alloc = alloc };
    defer other.deinit();
    var first_conn = first.connection(608, true);
    var owner_conn = owner.connection(609, true);
    var other_conn = other.connection(610, true);
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    client.host.connected(&first_conn);
    client.host.connected(&owner_conn);
    client.host.connected(&other_conn);
    var failed = try first.request(client.host, &first_conn, "session/load", .{ .sessionId = client.session_id, .cwd = home.root, .mcpServers = true });
    defer failed.deinit();
    try std.testing.expect(failed.value.object.get("result") == null);
    try std.testing.expectEqual(@as(i64, -32602), failed.value.object.get("error").?.object.get("code").?.integer);
    var admitted = try owner.request(client.host, &owner_conn, "session/load", .{ .sessionId = client.session_id, .cwd = home.root, .mcpServers = &.{} });
    defer admitted.deinit();
    try std.testing.expect(admitted.value.object.get("error") == null);
    var failed_reload = try owner.request(client.host, &owner_conn, "session/resume", .{ .sessionId = client.session_id, .cwd = home.root, .mcpServers = true });
    defer failed_reload.deinit();
    try std.testing.expectEqual(@as(i64, -32602), failed_reload.value.object.get("error").?.object.get("code").?.integer);
    var rejected = try other.request(client.host, &other_conn, "session/load", .{ .sessionId = client.session_id, .cwd = home.root, .mcpServers = &.{} });
    defer rejected.deinit();
    try expectAcpClaimBusy(rejected.value);
    var closed = try owner.request(client.host, &owner_conn, "session/close", .{ .sessionId = client.session_id });
    defer closed.deinit();
    try std.testing.expect(closed.value.object.get("error") == null);
    var after_close = try other.request(client.host, &other_conn, "session/load", .{ .sessionId = client.session_id, .cwd = home.root, .mcpServers = &.{} });
    defer after_close.deinit();
    try std.testing.expect(after_close.value.object.get("error") == null);
}

test "SessionHost ACP EOF disconnect session close and explicit detach close settle private waiters and release every owned writer once" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const Close = enum { disconnect, eof, session_close, detach_close };
    inline for (.{ Close.disconnect, Close.eof, Close.session_close, Close.detach_close }) |close| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        const previous_consent = otel.settings();
        otel.configure(.{ .enabled = false });
        defer otel.configure(previous_consent);
        const ToolCall = @import("../shared/types.zig").ToolCall;
        const writes = [_]ToolCall{.{ .id = "private-acp-write", .name = "write_file", .arguments_json = "{\"path\":\"private-acp.txt\",\"content\":\"MUST_NOT_BE_WRITTEN\"}" }};
        var gateway = support.FakeGateway.init(alloc, &.{.{ .tool_calls = &writes }});
        defer gateway.deinit();
        var cfg = config(home.home, &gateway);
        cfg.allow_native_tools = true;
        cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider(), .fallback_model_capabilities_fn = routeCapabilities };
        var capture: ResponseCapture = .{ .alloc = alloc, .request_id = 8 };
        defer capture.deinit();
        var connection = capture.connection(501, true);
        const service = try host_mod.Host.create(alloc, .{ .cfg = cfg });
        defer service.destroy();
        service.connected(&connection);
        const session = try service.registry.create(.{ .workspace_root = home.root, .environment = &home.environ, .permission_mode = .ask });
        const session_id = try alloc.dupe(u8, session.id());
        defer alloc.free(session_id);
        try attach(&service.registry, session, &connection);
        try submit(&service.registry, &connection, session_id, "PRIVATE_ACP_PERMISSION_WAIT");
        try capture.permission_requested.waitTimeout(io_mod.getIo(), wait_timeout);
        // Exercise the real outbound table for MCP elicitation alongside the
        // worker's real write-file permission request, not a broker substitute.
        const elicitation_id = (try acp.beginOutboundRequest(&session.runtime, .elicitation, null)).?;
        const idle = try service.registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
        const idle_id = try alloc.dupe(u8, idle.id());
        defer alloc.free(idle_id);
        try attach(&service.registry, idle, &connection);
        const session_dir = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "sessions", session_id });
        defer alloc.free(session_dir);
        var dir = io_mod.VerifiedDir{ .dir = try io_mod.openDirAbsoluteNoFollow(session_dir, .{ .iterate = true }) };
        defer dir.close();
        try std.testing.expectError(error.LockBusy, io_mod.acquireTimedAdvisoryLock(&dir, "session.lock", 0));
        switch (close) {
            .disconnect => service.disconnected(&connection),
            .eof => service.eof(&connection),
            .session_close, .detach_close => {
                var request: std.Io.Writer.Allocating = .init(alloc);
                defer request.deinit();
                if (close == .detach_close) {
                    connection.info.reirin = true;
                    try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = @as(i64, 8), .method = "_reirin/session/detach", .params = .{ .session_id = session_id, .close = true } }, .{}, &request.writer);
                } else {
                    try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = @as(i64, 8), .method = "session/close", .params = .{ .sessionId = session_id } }, .{}, &request.writer);
                }
                service.message(&connection, request.written());
                const response = try capture.wait();
                defer response.deinit();
                try std.testing.expect(response.value.object.get("error") == null);
                try std.testing.expectEqual(@as(usize, 0), response.value.object.get("result").?.object.count());
                // Closing this session must not close the other attachment,
                // even though active_by_connection points at that idle host.
                try std.testing.expect(service.registry.get(idle_id) == idle);
                try std.testing.expectEqual(@as(usize, 1), idle.liveness().attached);
            },
        }
        try std.testing.expectEqual(close != .disconnect, capture.prompt_cancelled.isSet());
        try std.testing.expect(session.state() == null);
        try std.testing.expect(session.runtime.active_prompt == null);
        try std.testing.expect(!session.running.load(.acquire));
        var elicitation = acp.awaitOutboundResponse(&session.runtime, elicitation_id, .elicitation) orelse return error.MissingCancelledElicitation;
        defer elicitation.deinit(alloc);
        try std.testing.expect(elicitation.cancelled);
        try std.testing.expectEqual(@as(usize, 0), session.runtime.pending_outbound.count());
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        var released_lock = try io_mod.acquireTimedAdvisoryLock(&dir, "session.lock", 0);
        released_lock.release();
        connection.info.reirin = false;
        service.disconnected(&connection);
        service.disconnected(&connection);
        try std.testing.expect(idle.state() == null);
        try std.testing.expect(service.registry.get(session_id) == null);
        try std.testing.expect(service.registry.get(idle_id) == null);
        try std.testing.expectEqual(@as(usize, 0), service.keepAlive().sessions_open);
    }
}

test "SessionHost raw ACP loss preserves held retry recovery while EOF and explicit cancel retire it" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const Stop = enum { raw, eof, cancel_then_loss };
    const RetryGate = struct {
        chunks: usize = 0,
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,

        fn chunk(raw: *anyopaque, _: stream_provider.ModelRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.chunks += 1;
            if (self.chunks != 2) return;
            self.entered.set(io_mod.getIo());
            try self.release.waitTimeout(io_mod.getIo(), wait_timeout);
        }
    };
    const ReleaseOnCancel = struct {
        runtime: *acp.ServerState,
        id: u64,
        gate: *RetryGate,
        cancelled: bool = false,

        fn run(self: *@This()) void {
            defer self.gate.release.set(io_mod.getIo());
            var response = acp.awaitOutboundResponse(self.runtime, self.id, .elicitation) orelse return;
            defer response.deinit(self.runtime.alloc);
            self.cancelled = response.cancelled;
        }
    };
    for ([_]Stop{ .raw, .eof, .cancel_then_loss }) |stop| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        try home.environ.put("PWD", home.root);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        const previous_consent = otel.settings();
        otel.configure(.{ .enabled = false });
        defer otel.configure(previous_consent);
        var gateway = support.FakeGateway.init(alloc, &.{
            .{ .chunks = &.{"ACCEPTED_PARTIAL_BEFORE_TRANSPORT_LOSS"}, .stream_error_after_chunks = error.ReadFailed },
            .{ .chunks = &.{"UNCOMMITTED_RETRY_CHUNK"}, .content = "UNCOMMITTED_RETRY_ANSWER" },
            .{ .content = "RECOVERED_FINAL_ANSWER" },
        });
        defer gateway.deinit();
        var gate: RetryGate = .{};
        gateway.on_content_chunk_ctx = &gate;
        gateway.on_content_chunk = RetryGate.chunk;
        var capture: ResponseCapture = .{ .alloc = alloc };
        defer capture.deinit();
        var connection = capture.connection(601, true);
        const service = try host_mod.Host.create(alloc, .{ .cfg = config(home.home, &gateway) });
        defer service.destroy();
        defer gate.release.set(io_mod.getIo());
        service.connected(&connection);
        const session = try service.registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
        const id = try alloc.dupe(u8, session.id());
        defer alloc.free(id);
        try attach(&service.registry, session, &connection);
        try submit(&service.registry, &connection, id, "Preserve this exact held ACP request.");
        try gate.entered.waitTimeout(io_mod.getIo(), wait_timeout);
        var store = try @import("../session/session_store.zig").Store.initReadOnlyFromHome(alloc, home.home, home.root);
        defer store.deinit(alloc);
        var before = try store.loadReadOnly(alloc, id);
        defer before.deinit(alloc);
        const checkpoint = before.recovery_checkpoint orelse return error.MissingHeldCheckpoint;
        try std.testing.expectEqualStrings("ACCEPTED_PARTIAL_BEFORE_TRANSPORT_LOSS", checkpoint.assistant_source);
        try std.testing.expectEqual(@as(usize, 1), checkpoint.consumed_provider_attempts);
        try std.testing.expect(!checkpoint.outstanding_reservation);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        const checkpoint_bytes = try std.json.Stringify.valueAlloc(alloc, checkpoint, .{});
        defer alloc.free(checkpoint_bytes);
        // A real outbound waiter releases the held provider only after the
        // owning connection's cancellation is selected. No sleep races teardown.
        var release: ReleaseOnCancel = .{ .runtime = &session.runtime, .id = (try acp.beginOutboundRequest(&session.runtime, .elicitation, .{ .connection_id = connection.id, .writer = session.backgrounds.foreground().?.response_writer.? })).?, .gate = &gate };
        const waiter = try io_mod.spawnThread(.{}, ReleaseOnCancel.run, .{&release});
        defer {
            if (!gate.release.isSet()) acp.handleCancel(&session.runtime, false);
            waiter.join();
        }
        if (stop == .cancel_then_loss) {
            var cancel: std.Io.Writer.Allocating = .init(alloc);
            defer cancel.deinit();
            try std.json.Stringify.value(.{ .jsonrpc = "2.0", .method = "session/cancel", .params = .{ .sessionId = id } }, .{}, &cancel.writer);
            service.message(&connection, cancel.written());
        }
        if (stop == .eof) service.eof(&connection) else service.disconnected(&connection);
        // The waiter returned before the joined provider could finish.
        try std.testing.expect(release.cancelled);
        try std.testing.expect(session.state() == null);
        try std.testing.expectEqual(stop == .eof, capture.prompt_cancelled.isSet());
        var stopped = try store.loadReadOnly(alloc, id);
        defer stopped.deinit(alloc);
        if (stop == .raw) {
            const retained = stopped.recovery_checkpoint orelse return error.LostRawDisconnectRecovery;
            const retained_bytes = try std.json.Stringify.valueAlloc(alloc, retained, .{});
            defer alloc.free(retained_bytes);
            try std.testing.expectEqualStrings(checkpoint_bytes, retained_bytes);
            try std.testing.expectEqual(@as(usize, 0), stopped.history.len);
        } else {
            try std.testing.expect(stopped.recovery_checkpoint == null);
            try std.testing.expectEqual(@as(usize, 1), stopped.history.len);
        }
        var restored_capture: ResponseCapture = .{ .alloc = alloc, .request_id = 20 };
        defer restored_capture.deinit();
        var restored_connection = restored_capture.connection(602, true);
        service.connected(&restored_connection);
        var loaded = try restored_capture.request(service, &restored_connection, "session/load", .{ .sessionId = id, .cwd = home.root, .mcpServers = &.{} });
        defer loaded.deinit();
        try std.testing.expect(loaded.value.object.get("error") == null);
        const restored = service.registry.get(id) orelse return error.MissingRestoredAcpSession;
        try std.testing.expectEqual(stop == .raw, restored.state().?.writable.?.state.recovery_checkpoint != null);
        if (stop == .raw) {
            var continued = try restored_capture.request(service, &restored_connection, "session/prompt", .{ .sessionId = id, .prompt = &.{}, ._meta = .{ .reirin = .{ .continueRecovery = true } } });
            defer continued.deinit();
            try std.testing.expect(continued.value.object.get("error") == null);
            try std.testing.expectEqualStrings("end_turn", continued.value.object.get("result").?.object.get("stopReason").?.string);
            try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
        }
        service.eof(&restored_connection);
        var finished = try store.loadReadOnly(alloc, id);
        defer finished.deinit(alloc);
        try std.testing.expect(finished.recovery_checkpoint == null);
        try std.testing.expectEqual(@as(usize, 1), finished.history.len);
        if (stop == .raw) try std.testing.expectEqualStrings("RECOVERED_FINAL_ANSWER", finished.history[0].assistant.assistant);
    }
}

test "SessionHost ACP disconnect cancels only its prompt while shared background approval survives every disconnect" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    const ToolCall = @import("../shared/types.zig").ToolCall;
    const background_write = [_]ToolCall{.{ .id = "shared-background-write", .name = "write_file", .arguments_json = "{\"path\":\"shared-background.txt\",\"content\":\"SHARED_BACKGROUND_SURVIVED\"}" }};
    var background = support.FakeGateway.init(alloc, &.{ .{ .tool_calls = &background_write }, .{ .content = "SHARED_BACKGROUND_COMPLETED" } });
    defer background.deinit();
    const private_write = [_]ToolCall{.{ .id = "shared-acp-write", .name = "write_file", .arguments_json = "{\"path\":\"shared-acp.txt\",\"content\":\"MUST_NOT_BE_WRITTEN\"}" }};
    var private = support.FakeGateway.init(alloc, &.{.{ .tool_calls = &private_write }});
    defer private.deinit();
    const routes = [_]GatewayRoutes.Route{.{ .needle = "SHARED_ACP_PROMPT", .gateway = &private }};
    var routing: GatewayRoutes = .{ .fallback = &background, .routes = &routes };
    var cfg = config(home.home, &background);
    cfg.allow_native_tools = true;
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider(), .fallback_model_capabilities_fn = routeCapabilities };
    var capture: ResponseCapture = .{ .alloc = alloc };
    defer capture.deinit();
    var connection = capture.connection(502, true);
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    var permission_mode = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/permissions ask" });
    defer permission_mode.deinit();
    const background_id = (try client.submitText("SHARED_BACKGROUND_PROMPT", "prompt")).?;
    defer alloc.free(background_id);
    var opened = try client.wait(.{ .event_type = "interaction_opened" });
    defer opened.deinit();
    const interaction_id = opened.params().object.get("interaction").?.object.get("interaction_id").?.string;
    const background_root = client.session().backgrounds.foreground().?;
    var moved = try client.call("_reirin/turn/background", .{ .session_id = client.session_id });
    defer moved.deinit();
    client.host.connected(&connection);
    try attach(&client.host.registry, client.session(), &connection);
    try submit(&client.host.registry, &connection, client.session_id, "SHARED_ACP_PROMPT");
    try capture.permission_requested.waitTimeout(io_mod.getIo(), wait_timeout);
    const private_root = client.session().backgrounds.foreground().?;
    client.host.disconnected(&connection);
    try std.testing.expect(private_root.state.cancel_flag.load(.acquire));
    try std.testing.expect(!private_root.owner.hasThread());
    try std.testing.expect(!background_root.state.cancel_flag.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), client.session().interactions.pendingCount());
    try std.testing.expectEqual(@as(usize, 1), client.session().liveness().attached);
    try std.testing.expectEqual(@as(usize, 1), client.session().liveness().background);
    client.host.disconnected(&client.connection);
    try std.testing.expectEqual(@as(usize, 0), client.session().liveness().attached);
    try std.testing.expectEqual(@as(usize, 1), client.host.keepAlive().pending_interactions);
    try std.testing.expect(!background_root.state.cancel_flag.load(.acquire));
    client.host.connected(&client.connection);
    var retained = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer retained.deinit();
    const interactions = retained.result().object.get("snapshot").?.object.get("interactions").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), interactions.len);
    try std.testing.expect(fieldEquals(interactions[0], "interaction_id", interaction_id));
    var handoff = try client.call("_reirin/session/detach", .{ .session_id = client.session_id, .resume_handoff = true, .close = true });
    defer handoff.deinit();
    try std.testing.expectEqual(@as(usize, 0), client.session().liveness().attached);
    try std.testing.expectEqual(@as(usize, 1), client.session().liveness().background);
    try std.testing.expectEqual(@as(usize, 1), client.session().interactions.pendingCount());
    try std.testing.expect(!background_root.state.cancel_flag.load(.acquire));
    var reattached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer reattached.deinit();
    var approved = try client.call("_reirin/interaction/respond", .{ .session_id = client.session_id, .interaction_id = interaction_id, .value = .{ .choice_id = "once" } });
    defer approved.deinit();
    var completed = try client.wait(.{ .event_type = "turn_finished", .turn_id = background_id, .outcome = "completed" });
    defer completed.deinit();
    const written_path = try std.fs.path.join(alloc, &.{ home.root, "shared-background.txt" });
    defer alloc.free(written_path);
    const written = try test_env.readAbsoluteFile(alloc, written_path, 1024);
    defer alloc.free(written);
    try std.testing.expectEqualStrings("SHARED_BACKGROUND_SURVIVED", written);
    try std.testing.expectEqual(@as(usize, 1), private.request_bodies.items.len);
}

test "SessionHost ACP close and disconnect ignore stale prompt ownership and preserve meta foreground lifetime" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    var gateway = support.FakeGateway.init(alloc, &.{ .{ .content = "ACP_BEFORE_META" }, .{ .chunks = &.{"META_FOREGROUND_SURVIVED"}, .content = "META_FOREGROUND_SURVIVED" } });
    defer gateway.deinit();
    var held: HeldProvider = .{};
    var capture: ResponseCapture = .{ .alloc = alloc };
    defer capture.deinit();
    var connection = capture.connection(503, true);
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    // Metadata, not client_kind alone, selects shared native lifetime.
    client.connection.info.kind = .acp;
    client.host.connected(&connection);
    try attach(&client.host.registry, client.session(), &connection);
    try submit(&client.host.registry, &connection, client.session_id, "ACP_BEFORE_META_PROMPT");
    try capture.completedTurn(client.session());
    // The old prompt_connection still names this ACP client. The current
    // ActivePrompt, not that stale response-routing field, owns cancellation.
    alloc.free(capture.response.?);
    capture.response = null;
    capture.received = .unset;
    capture.request_id = 8;
    held.install(&gateway);
    const turn_id = (try client.submitText("META_FOREGROUND_PROMPT", "prompt")).?;
    defer alloc.free(turn_id);
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var request: std.Io.Writer.Allocating = .init(alloc);
    defer request.deinit();
    try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = @as(i64, 8), .method = "session/close", .params = .{ .sessionId = client.session_id } }, .{}, &request.writer);
    client.host.message(&connection, request.written());
    const closed = try capture.wait();
    defer closed.deinit();
    try std.testing.expect(closed.value.object.get("error") == null);
    try std.testing.expect(!held.cancel_flag.?.load(.acquire));
    try attach(&client.host.registry, client.session(), &connection);
    client.host.disconnected(&connection);
    try std.testing.expect(!held.cancel_flag.?.load(.acquire));
    client.host.disconnected(&client.connection);
    try std.testing.expect(!held.cancel_flag.?.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), client.session().liveness().attached);
    try std.testing.expectEqual(@as(usize, 1), client.host.keepAlive().running_turns);
    connection.info.reirin = true;
    client.host.connected(&connection);
    try attach(&client.host.registry, client.session(), &connection);
    var meta_closed = try capture.request(client.host, &connection, "_reirin/session/detach", .{ .session_id = client.session_id, .close = true });
    defer meta_closed.deinit();
    try std.testing.expect(meta_closed.value.object.get("error") == null);
    try std.testing.expect(!held.cancel_flag.?.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), client.session().liveness().attached);
    try std.testing.expectEqual(@as(usize, 1), client.host.keepAlive().running_turns);
    client.host.connected(&client.connection);
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer attached.deinit();
    held.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn_id, .outcome = "completed" });
    defer finished.deinit();
}

/// Dispatch only: every response, request recording and stream event still
/// comes from the established FakeGateway and real Chat Completions serializer.
const GatewayRoutes = struct {
    const Route = struct { needle: []const u8, gateway: *support.FakeGateway, child_only: bool = false };
    fallback: *support.FakeGateway,
    routes: []const Route,
    parent_session_id: ?[]const u8 = null,

    fn provider(self: *GatewayRoutes) stream_provider.Provider {
        var result = self.fallback.provider();
        result.context = self;
        result.stream_fn = forward;
        return result;
    }

    fn forward(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) !stream_provider.Result {
        const self: *GatewayRoutes = @ptrCast(@alignCast(raw.?));
        var gateway = self.fallback;
        for (self.routes) |route| {
            if (route.child_only and self.parent_session_id != null and request.session_id != null and std.mem.eql(u8, self.parent_session_id.?, request.session_id.?)) continue;
            var found = false;
            for (request.messages) |message| {
                if (message.content) |text| if (std.mem.find(u8, text, route.needle) != null) {
                    found = true;
                    break;
                };
            }
            if (found) {
                gateway = route.gateway;
                break;
            }
        }
        const selected = gateway.provider();
        return selected.stream_fn(selected.context, alloc, request);
    }
};

fn routeCapabilities(_: []const u8) @import("../config/model_capabilities.zig").Capabilities {
    return .{ .supports_tool_use = true, .context_window = 200_000 };
}

fn expectAuthoritativeStatusSequence(client: *RouteClient, turn_id: []const u8, through: usize, terminal_expected: bool) !void {
    client.mutex.lockUncancelable(io_mod.getIo());
    defer client.mutex.unlock(io_mod.getIo());
    try std.testing.expect(through < client.lines.items.len);
    var previous_seq: i64 = 0;
    var started = false;
    var finished = false;
    var starts: usize = 0;
    var finishes: usize = 0;
    var active_statuses: usize = 0;
    var settled_statuses: usize = 0;
    for (client.lines.items[0 .. through + 1]) |line| {
        const message = try std.json.parseFromSlice(std.json.Value, client.alloc, line, .{});
        defer message.deinit();
        if (!fieldEquals(message.value, "method", "_reirin/session/event")) continue;
        const params = message.value.object.get("params").?;
        if (!fieldEquals(params, "session_id", client.session_id)) continue;
        const seq = params.object.get("seq").?.integer;
        try std.testing.expect(seq > previous_seq);
        previous_seq = seq;
        if (fieldEquals(params, "turn_id", turn_id)) {
            if (fieldEquals(params, "type", "turn_started")) {
                starts += 1;
                try std.testing.expect(!started and !finished);
                started = true;
            } else if (fieldEquals(params, "type", "turn_finished")) {
                finishes += 1;
                try std.testing.expect(started and !finished);
                finished = true;
            }
        }
        if (started and fieldEquals(params, "type", "status")) {
            const status = params.object.get("status").?;
            if (!finished) {
                active_statuses += 1;
                try std.testing.expect(!fieldEquals(status, "phase", "idle"));
            } else if (fieldEquals(status, "phase", "idle")) settled_statuses += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), starts);
    try std.testing.expectEqual(@as(usize, if (terminal_expected) 1 else 0), finishes);
    try std.testing.expect(active_statuses > 0);
    if (terminal_expected) try std.testing.expect(settled_statuses > 0);
}

test "SessionHost public foreground complete cancel and failure publish authoritative finish before idle with increasing sequence" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const Outcome = enum { completed, cancelled, failed };
    for ([_]Outcome{ .completed, .cancelled, .failed }) |outcome| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        const completions = [_]support.FakeCompletion{.{
            .chunks = &.{"VISIBLE_PROVIDER_STEP"},
            .content = "FINAL_PROVIDER_ANSWER",
            .stream_error_after_chunks = if (outcome == .failed) error.OutOfMemory else null,
        }};
        var gateway = support.FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var held: HeldProvider = .{};
        held.install(&gateway);
        const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
        defer client.destroy();
        defer held.release.set(io_mod.getIo());
        const turn_id = (try client.submitText("AUTHORITATIVE_STATUS_REQUEST", "prompt")).?;
        defer alloc.free(turn_id);
        try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
        var started = try client.wait(.{ .event_type = "turn_started", .turn_id = turn_id });
        defer started.deinit();
        try client.session().publishStatus();
        var running = try client.wait(.{ .event_type = "status", .after = started.index + 1 });
        defer running.deinit();
        try expectAuthoritativeStatusSequence(client, turn_id, running.index, false);
        if (outcome == .cancelled) {
            var cancelled = try client.call("_reirin/turn/cancel", .{ .session_id = client.session_id, .turn_id = turn_id });
            defer cancelled.deinit();
        }
        held.release.set(io_mod.getIo());
        var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn_id, .outcome = @tagName(outcome) });
        defer finished.deinit();
        var idle = try client.wait(.{ .event_type = "status", .after = finished.index + 1 });
        defer idle.deinit();
        try std.testing.expect(fieldEquals(idle.params().object.get("status").?, "phase", "idle"));
        try expectAuthoritativeStatusSequence(client, turn_id, idle.index, true);
        var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
        defer attached.deinit();
        const snapshot = attached.result().object.get("snapshot").?;
        try std.testing.expect(!snapshot.object.get("session").?.object.get("running").?.bool);
        try std.testing.expect(fieldEquals(snapshot.object.get("status").?, "phase", "idle"));
    }
}

test "SessionHost restores a terminally failed prompt into an empty draft only, like main's composer" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |typed_meanwhile| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        const completions = [_]support.FakeCompletion{.{
            .chunks = &.{"PARTIAL_BEFORE_REJECTION"},
            .content = "PARTIAL_BEFORE_REJECTION",
            .finish_reason = .provider_error,
            .provider_failure_cause = .non_retryable,
            .provider_failure_detail = "invalid_prompt: request rejected",
        }};
        var gateway = support.FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var held: HeldProvider = .{};
        held.install(&gateway);
        const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
        defer client.destroy();
        defer held.release.set(io_mod.getIo());
        const turn_id = (try client.submitText("FAILED_PROMPT_TO_RESTORE", "prompt")).?;
        defer alloc.free(turn_id);
        try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
        if (typed_meanwhile) {
            var typed = try client.call("_reirin/draft/update", .{ .session_id = client.session_id, .base_revision = client.draft_revision, .text = "NEWER_TYPING", .attachments = &.{}, .skills = &.{} });
            typed.deinit();
        }
        held.release.set(io_mod.getIo());
        var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn_id, .outcome = "failed" });
        defer finished.deinit();
        const session = client.session();
        // Drain the handoff the root left for the maintenance tick.
        while (true) {
            session.mutex.lockUncancelable(io_mod.getIo());
            const pending = session.failed_prompt != null;
            session.mutex.unlock(io_mod.getIo());
            if (!pending) break;
            try session.pollCommands();
        }
        var draft = try session.drafts.?.snapshot(alloc);
        defer draft.deinit();
        if (typed_meanwhile) {
            try std.testing.expectEqualStrings("NEWER_TYPING", draft.draft.text);
            continue;
        }
        try std.testing.expectEqualStrings("FAILED_PROMPT_TO_RESTORE", draft.draft.text);
        // Attached clients learn it from a host-originated draft event.
        var after: usize = 0;
        while (true) {
            var event = try client.wait(.{ .event_type = "draft", .after = after });
            defer event.deinit();
            after = event.index + 1;
            const params = event.params().object;
            // Skip the client's own pre-submit update and the submit clear.
            if (params.get("origin_connection_id").?.integer != 0) continue;
            if (!fieldEquals(params.get("draft").?, "text", "FAILED_PROMPT_TO_RESTORE")) continue;
            break;
        }
    }
}

test "SessionHost pause_recovery parks only a foreground turn waiting for connectivity" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"PARTIAL"}, .content = "FINAL" }});
    defer gateway.deinit();
    var hold: HeldProvider = .{};
    hold.install(&gateway);
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    defer hold.release.set(io_mod.getIo());
    const turn_id = (try client.submitText("PAUSE_RECOVERY_REQUEST", "prompt")).?;
    defer alloc.free(turn_id);
    try hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var idle_wait = try client.call("_reirin/turn/pause_recovery", .{ .session_id = client.session_id });
    defer idle_wait.deinit();
    try std.testing.expect(!idle_wait.result().object.get("paused").?.bool);
    const root = client.session().backgrounds.foreground().?;
    try std.testing.expect(!root.owner.worker.worker_recovery_pause_requested.load(.acquire));
    // The agent publishes its connectivity wait through the root's output.
    root.owner.worker.observeRecoveryEvent(.{ .route_recovery_status = .{ .kind = .auto_retry, .cause = .connectivity_lost, .action = .waiting_for_connectivity } });
    var paused = try client.call("_reirin/turn/pause_recovery", .{ .session_id = client.session_id });
    defer paused.deinit();
    try std.testing.expect(paused.result().object.get("paused").?.bool);
    try std.testing.expect(root.owner.worker.worker_recovery_pause_requested.load(.acquire));
    // A pause is not a cancellation of the root's session state.
    try std.testing.expect(!root.state.cancel_flag.load(.acquire));
}

test "SessionHost background completion retains real foreground running status until its own authoritative finish" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var detached = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"DETACHED_PARTIAL"}, .content = "DETACHED_FINAL" }});
    defer detached.deinit();
    var foreground = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"FOREGROUND_PARTIAL"}, .content = "FOREGROUND_FINAL" }});
    defer foreground.deinit();
    var detached_hold: HeldProvider = .{};
    detached_hold.install(&detached);
    var foreground_hold: HeldProvider = .{};
    foreground_hold.install(&foreground);
    const routes = [_]GatewayRoutes.Route{.{ .needle = "RETAIN_ACTIVE_FOREGROUND", .gateway = &foreground }};
    var routing: GatewayRoutes = .{ .fallback = &detached, .routes = &routes };
    var cfg = config(home.home, &detached);
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider() };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer foreground_hold.release.set(io_mod.getIo());
    defer detached_hold.release.set(io_mod.getIo());
    const detached_id = (try client.submitText("DETACHED_STATUS_REQUEST", "prompt")).?;
    defer alloc.free(detached_id);
    try detached_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var moved = try client.call("_reirin/turn/background", .{ .session_id = client.session_id });
    defer moved.deinit();
    const foreground_id = (try client.submitText("RETAIN_ACTIVE_FOREGROUND", "prompt")).?;
    defer alloc.free(foreground_id);
    try foreground_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var foreground_started = try client.wait(.{ .event_type = "turn_started", .turn_id = foreground_id });
    defer foreground_started.deinit();
    detached_hold.release.set(io_mod.getIo());
    var background_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = detached_id, .outcome = "completed" });
    defer background_finished.deinit();
    var still_running = try client.wait(.{ .event_type = "status", .after = background_finished.index + 1 });
    defer still_running.deinit();
    try std.testing.expect(!fieldEquals(still_running.params().object.get("status").?, "phase", "idle"));
    try expectAuthoritativeStatusSequence(client, foreground_id, still_running.index, false);
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer attached.deinit();
    const snapshot = attached.result().object.get("snapshot").?;
    try std.testing.expect(snapshot.object.get("session").?.object.get("running").?.bool);
    try std.testing.expect(!fieldEquals(snapshot.object.get("status").?, "phase", "idle"));
    try std.testing.expectEqual(@as(usize, 1), client.session().backgrounds.liveness().foreground);
    foreground_hold.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = foreground_id, .outcome = "completed" });
    defer finished.deinit();
    var idle = try client.wait(.{ .event_type = "status", .after = finished.index + 1 });
    defer idle.deinit();
    try std.testing.expect(fieldEquals(idle.params().object.get("status").?, "phase", "idle"));
    try expectAuthoritativeStatusSequence(client, foreground_id, idle.index, true);
}

fn submitSelectedRichSteering(client: *RouteClient, text: []const u8) ![]u8 {
    var updated = try client.call("_reirin/draft/update", .{ .session_id = client.session_id, .base_revision = client.draft_revision, .text = text, .attachments = &.{}, .skills = &.{"release"} });
    defer updated.deinit();
    client.draft_revision = @intCast(updated.result().object.get("revision").?.integer);
    var submitted = try client.call("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = client.draft_revision, .mode = "steer" });
    defer submitted.deinit();
    client.draft_revision += 1;
    return client.alloc.dupe(u8, submitted.result().object.get("turn_id").?.string);
}

fn expectOneRestoredDraftBroadcast(client: *RouteClient, revision: i64, text: []const u8) !void {
    client.mutex.lockUncancelable(io_mod.getIo());
    defer client.mutex.unlock(io_mod.getIo());
    var matches: usize = 0;
    var previous_seq: i64 = 0;
    for (client.lines.items) |line| {
        const message = try std.json.parseFromSlice(std.json.Value, client.alloc, line, .{});
        defer message.deinit();
        if (!(RouteMatch{}).matches(message.value)) continue;
        const params = message.value.object.get("params").?;
        if (!fieldEquals(params, "session_id", client.session_id)) continue;
        const seq = params.object.get("seq").?.integer;
        try std.testing.expect(seq > previous_seq);
        previous_seq = seq;
        if (!fieldEquals(params, "type", "draft")) continue;
        const draft = params.object.get("draft").?;
        if (draft.object.get("revision").?.integer != revision) continue;
        matches += 1;
        try std.testing.expect(fieldEquals(draft, "text", text));
        const skills = draft.object.get("skills").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), skills.len);
        try std.testing.expectEqualStrings("release", skills[0].string);
    }
    try std.testing.expectEqual(@as(usize, 1), matches);
}

test "SessionHost rich continuation checkpoint keeps one running lifecycle until its final authoritative finish" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var first = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"FIRST_RICH_SEGMENT"}, .content = "FIRST_RICH_SEGMENT" }});
    defer first.deinit();
    const plain_text = "PLAIN_FIFO_REQUEST <skill_content name=\"release\" location=\"fake\">not selected</skill_content>";
    var plain = support.FakeGateway.init(alloc, &.{.{ .content = "PLAIN_FIFO_ANSWER" }});
    defer plain.deinit();
    var current = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"CURRENT_RICH_SEGMENT"}, .content = "CURRENT_RICH_SEGMENT" }});
    defer current.deinit();
    var first_hold: HeldProvider = .{};
    first_hold.install(&first);
    var current_hold: HeldProvider = .{};
    current_hold.install(&current);
    const routes = [_]GatewayRoutes.Route{
        .{ .needle = "CURRENT_RICH_REQUEST", .gateway = &current },
        .{ .needle = "PLAIN_FIFO_REQUEST", .gateway = &plain },
    };
    var routing: GatewayRoutes = .{ .fallback = &first, .routes = &routes };
    var cfg = config(home.home, &first);
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider() };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer first_hold.release.set(io_mod.getIo());
    defer current_hold.release.set(io_mod.getIo());
    var created = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/skills create release" });
    defer created.deinit();
    const root_id = (try client.submitText("FIRST_RICH_REQUEST", "prompt")).?;
    defer alloc.free(root_id);
    try first_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    const plain_id = (try client.submitText(plain_text, "steer")).?;
    defer alloc.free(plain_id);
    try std.testing.expectEqualStrings(root_id, plain_id);
    const continuation_id = try submitSelectedRichSteering(client, "CURRENT_RICH_REQUEST $release");
    defer alloc.free(continuation_id);
    try std.testing.expectEqualStrings(root_id, continuation_id);
    first_hold.release.set(io_mod.getIo());
    try current_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var active = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer active.deinit();
    const snapshot = active.result().object.get("snapshot").?;
    try std.testing.expect(snapshot.object.get("session").?.object.get("running").?.bool);
    try std.testing.expect(!fieldEquals(snapshot.object.get("status").?, "phase", "idle"));
    try expectAuthoritativeStatusSequence(client, root_id, active.index, false);
    const expected_users = [_][]const u8{ "FIRST_RICH_REQUEST", plain_text, "CURRENT_RICH_REQUEST $release" };
    var live_users: usize = 0;
    for (snapshot.object.get("blocks").?.array.items) |block| {
        if (!fieldEquals(block, "kind", "user")) continue;
        try std.testing.expect(live_users < expected_users.len);
        try std.testing.expect(fieldEquals(block, "text", expected_users[live_users]));
        const names = block.object.get("skills").?.array.items;
        try std.testing.expectEqual(@as(usize, if (live_users == 2) 1 else 0), names.len);
        if (live_users == 2) try std.testing.expectEqualStrings("release", names[0].string);
        live_users += 1;
    }
    try std.testing.expectEqual(expected_users.len, live_users);
    var checkpointed = try client.session().state().?.store.?.loadReadOnly(alloc, client.session_id);
    defer checkpointed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), checkpointed.history.len);
    try std.testing.expectEqualStrings(expected_users[0], checkpointed.history[0].assistant.user.text);
    try std.testing.expectEqualStrings(expected_users[1], checkpointed.history[1].assistant.user.text);
    try std.testing.expectEqualStrings("PLAIN_FIFO_ANSWER", checkpointed.history[1].assistant.assistant);
    try std.testing.expectEqual(@as(usize, 0), checkpointed.history[1].assistant.user.skills.len);
    try std.testing.expect(checkpointed.history[1].assistant.user.continuation);
    const pending = checkpointed.recovery_checkpoint orelse return error.MissingRichContinuationCheckpoint;
    try std.testing.expectEqualStrings("CURRENT_RICH_REQUEST $release", pending.user.text);
    try std.testing.expectEqual(@as(usize, 1), pending.skill_bindings.len);
    try std.testing.expectEqualStrings("release", pending.skill_bindings[0].name);
    try std.testing.expect(!std.mem.eql(u8, checkpointed.history[1].assistant.user.presentation_id.?, pending.user.presentation_id.?));
    try support.expectBodyNotContains(&first, 0, "PLAIN_FIFO_REQUEST");
    try support.expectBodyNotContains(&first, 0, "CURRENT_RICH_REQUEST");
    try support.expectBodyContains(&plain, 0, "PLAIN_FIFO_REQUEST");
    try support.expectBodyNotContains(&plain, 0, "CURRENT_RICH_REQUEST");
    try support.expectBodyContains(&current, 0, "PLAIN_FIFO_ANSWER");
    current_hold.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = root_id, .outcome = "completed" });
    defer finished.deinit();
    var idle = try client.wait(.{ .event_type = "status", .after = finished.index + 1 });
    defer idle.deinit();
    try expectAuthoritativeStatusSequence(client, root_id, idle.index, true);
    try std.testing.expectEqual(@as(usize, 1), first.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), plain.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), current.request_bodies.items.len);
    var durable = try client.session().state().?.store.?.loadReadOnly(alloc, client.session_id);
    defer durable.deinit(alloc);
    try std.testing.expectEqual(expected_users.len, durable.history.len);
    for (durable.history, 0..) |turn, index| {
        const user = turn.assistant.user;
        try std.testing.expectEqualStrings(expected_users[index], user.text);
        try std.testing.expectEqual(@as(usize, if (index == 2) 1 else 0), user.skills.len);
        if (index == 2) try std.testing.expectEqualStrings("release", user.skills[0]);
        try std.testing.expectEqual(index != 0, user.continuation);
        for (durable.history[0..index]) |prior| try std.testing.expect(!std.mem.eql(u8, prior.assistant.user.presentation_id.?, user.presentation_id.?));
    }
}

test "SessionHost multiwindow cancel restores only next queued rich prefix before newer shared text once" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var first = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"FIRST_COMMITTED_ANSWER"}, .content = "FIRST_COMMITTED_ANSWER" }});
    defer first.deinit();
    var current = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"CURRENT_VISIBLE_ANSWER"}, .content = "CURRENT_VISIBLE_ANSWER" }});
    defer current.deinit();
    var first_hold: HeldProvider = .{};
    first_hold.install(&first);
    var current_hold: HeldProvider = .{};
    current_hold.install(&current);
    const routes = [_]GatewayRoutes.Route{.{ .needle = "CURRENT_RICH_REQUEST", .gateway = &current }};
    var routing: GatewayRoutes = .{ .fallback = &first, .routes = &routes };
    var cfg = config(home.home, &first);
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider() };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer first_hold.release.set(io_mod.getIo());
    defer current_hold.release.set(io_mod.getIo());
    var created = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/skills create release" });
    defer created.deinit();
    const root_id = (try client.submitText("FIRST_RICH_REQUEST", "prompt")).?;
    defer alloc.free(root_id);
    try first_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    const current_id = try submitSelectedRichSteering(client, "CURRENT_RICH_REQUEST $release");
    defer alloc.free(current_id);
    try std.testing.expectEqualStrings(root_id, current_id);
    first_hold.release.set(io_mod.getIo());
    try current_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var other: RouteClient = .{ .alloc = alloc, .host = client.host, .connection = undefined, .session_id = client.session_id };
    other.connection = .{ .id = 402, .info = .{ .kind = .desktop, .reirin = true, .locale = "en" }, .ctx = &other, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    client.host.connected(&other.connection);
    defer other.clearLines();
    defer client.host.disconnected(&other.connection);
    var attached = try other.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer attached.deinit();
    const next_id = try submitSelectedRichSteering(client, "queued $release");
    defer alloc.free(next_id);
    try std.testing.expectEqualStrings(root_id, next_id);
    var newer = try other.call("_reirin/draft/update", .{ .session_id = client.session_id, .base_revision = client.draft_revision, .text = "new", .attachments = &.{}, .skills = &.{} });
    defer newer.deinit();
    const expected_revision = newer.result().object.get("revision").?.integer + 1;
    const expected_text = "queued $release\n\nnew";
    var cancelled = try client.call("_reirin/turn/cancel", .{ .session_id = client.session_id, .turn_id = root_id });
    defer cancelled.deinit();
    const restored = cancelled.result().object.get("restored_draft").?;
    try std.testing.expectEqual(expected_revision, restored.object.get("revision").?.integer);
    try std.testing.expect(fieldEquals(restored, "text", expected_text));
    try std.testing.expectEqual(@as(usize, 1), restored.object.get("skills").?.array.items.len);
    try std.testing.expectEqualStrings("release", restored.object.get("skills").?.array.items[0].string);
    try expectOneRestoredDraftBroadcast(client, expected_revision, expected_text);
    try expectOneRestoredDraftBroadcast(&other, expected_revision, expected_text);
    var repeated = try client.call("_reirin/turn/cancel", .{ .session_id = client.session_id, .turn_id = root_id });
    defer repeated.deinit();
    try expectOneRestoredDraftBroadcast(client, expected_revision, expected_text);
    try expectOneRestoredDraftBroadcast(&other, expected_revision, expected_text);
    var retained = try client.session().drafts.?.snapshot(alloc);
    defer retained.deinit();
    try std.testing.expectEqual(@as(u64, @intCast(expected_revision)), retained.draft.revision);
    try std.testing.expectEqualStrings(expected_text, retained.draft.text);
    var active = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer active.deinit();
    try expectAuthoritativeStatusSequence(client, root_id, active.index, false);
    current_hold.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = root_id, .outcome = "cancelled" });
    defer finished.deinit();
    var idle = try client.wait(.{ .event_type = "status", .after = finished.index + 1 });
    defer idle.deinit();
    try expectAuthoritativeStatusSequence(client, root_id, idle.index, true);
    try std.testing.expectEqual(@as(usize, 1), first.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), current.request_bodies.items.len);
    const state = client.session().state().?;
    const dir = try @import("../session/session_store.zig").sessionDirPath(alloc, state.store.?.sessions_dir, client.session_id);
    defer alloc.free(dir);
    var reopened = try @import("drafts.zig").Store.open(alloc, dir);
    defer reopened.deinit();
    var durable = try reopened.snapshot(alloc);
    defer durable.deinit();
    try std.testing.expectEqual(@as(u64, @intCast(expected_revision)), durable.draft.revision);
    try std.testing.expectEqualStrings(expected_text, durable.draft.text);
    try std.testing.expectEqualStrings("release", durable.draft.skills[0]);
}

const CancellationTransaction = struct {
    const Mode = enum { idle_follow_up, plain, rich };
    const Fault = enum { none, before_rename, after_rename };
    const Result = struct { allocations: usize, induced: bool, committed: bool };
    const Frames = struct { successes: usize = 0, errors: usize = 0, drafts: usize = 0, warnings: usize = 0, removals: usize = 0 };

    fn syncFile(raw: ?*anyopaque, file: std.Io.File) !void {
        const fault: *Fault = @ptrCast(@alignCast(raw.?));
        if (fault.* == .before_rename) return error.TestBeforePublish;
        try io_mod.syncFile(file);
    }

    fn syncDir(raw: ?*anyopaque, dir: std.Io.Dir) !void {
        const fault: *Fault = @ptrCast(@alignCast(raw.?));
        if (fault.* == .after_rename) return error.TestAfterPublish;
        try io_mod.syncVerifiedDir(dir);
    }

    fn queueState(alloc: Allocator, host: *session_host.SessionHost, mode: Mode) ![]u8 {
        if (mode == .idle_follow_up) return std.json.Stringify.valueAlloc(alloc, host.backgrounds.follow_ups.items, .{});
        const root = host.backgrounds.foreground().?;
        if (mode == .rich) return std.json.Stringify.valueAlloc(alloc, .{ .draft = root.rich_steering.items[0].draft.draft, .presentation_id = root.rich_steering.items[0].presentation_id }, .{});
        const entries = try root.state.steering.snapshotForRestore(alloc);
        defer {
            for (entries) |*entry| entry.deinit(alloc);
            alloc.free(entries);
        }
        const views = try alloc.alloc(struct { turn: @import("../shared/types.zig").UserTurn, admission_sequence: u64, original: ?@import("drafts.zig").Draft }, entries.len);
        defer alloc.free(views);
        for (entries, views) |entry, *view| view.* = .{ .turn = entry.turn, .admission_sequence = entry.admission_sequence, .original = if (entry.original) |original| original.draft else null };
        return std.json.Stringify.valueAlloc(alloc, views, .{});
    }

    fn frames(client: *RouteClient, from: usize, response_id: i64, revision: u64, text: []const u8, queued_id: []const u8) !Frames {
        client.mutex.lockUncancelable(io_mod.getIo());
        defer client.mutex.unlock(io_mod.getIo());
        var result: Frames = .{};
        var prior_seq: i64 = 0;
        for (client.lines.items[from..]) |line| {
            const message = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
            defer message.deinit();
            if ((RouteMatch{ .response_id = response_id }).matches(message.value)) {
                if (message.value.object.get("result")) |value| {
                    result.successes += 1;
                    const restored = value.object.get("restored_draft").?;
                    try std.testing.expectEqual(revision, @as(u64, @intCast(restored.object.get("revision").?.integer)));
                    try std.testing.expect(fieldEquals(restored, "text", text));
                } else result.errors += 1;
                continue;
            }
            if (!(RouteMatch{}).matches(message.value)) continue;
            const event = message.value.object.get("params").?;
            if (!fieldEquals(event, "session_id", client.session_id)) continue;
            const seq = event.object.get("seq").?.integer;
            try std.testing.expect(seq > prior_seq);
            prior_seq = seq;
            if (fieldEquals(event, "type", "draft")) {
                result.drafts += 1;
                const draft = event.object.get("draft").?;
                try std.testing.expectEqual(revision, @as(u64, @intCast(draft.object.get("revision").?.integer)));
                try std.testing.expect(fieldEquals(draft, "text", text));
            } else if (fieldEquals(event, "type", "notice") and fieldEquals(event, "level", "warning")) {
                result.warnings += 1;
                try std.testing.expect(fieldEquals(event, "code", "internal_error"));
            } else if (fieldEquals(event, "type", "block_removed")) {
                result.removals += 1;
                try std.testing.expect(fieldEquals(event, "block_id", queued_id));
            }
        }
        return result;
    }

    fn run(fail_index: ?usize, mode: Mode, injected: Fault) !Result {
        const alloc = std.testing.allocator;
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        var failing = std.testing.FailingAllocator.init(alloc, .{ .resize_fail_index = 0 });
        const owned = failing.allocator();
        var gateway = support.FakeGateway.init(owned, &.{});
        defer gateway.deinit();
        var cfg = config(home.home, &gateway);
        cfg.cooperative = true;
        const client = try RouteClient.create(owned, cfg, home.home, home.root);
        defer client.destroy();
        defer failing.fail_index = std.math.maxInt(usize);
        var observer: RouteClient = .{ .alloc = owned, .host = client.host, .connection = undefined, .session_id = client.session_id };
        observer.connection = .{ .id = 402, .info = .{ .kind = .desktop, .reirin = true, .locale = "en" }, .ctx = &observer, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
        client.host.connected(&observer.connection);
        defer observer.clearLines();
        defer client.host.disconnected(&observer.connection);
        var attached = try observer.call("_reirin/session/attach", .{ .session_id = client.session_id });
        defer attached.deinit();
        if (mode == .rich) {
            var skill = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/skills create release" });
            defer skill.deinit();
        }
        if (mode != .idle_follow_up) {
            const root_id = (try client.submitText("active cancellation root", "prompt")).?;
            owned.free(root_id);
        }
        const prefix = if (mode == .rich) "queued $release" else "queued prefix";
        const queued: ?[]u8 = if (mode == .rich) try submitSelectedRichSteering(client, prefix) else try client.submitText(prefix, if (mode == .plain) "steer" else "follow_up");
        if (queued) |id| owned.free(id);
        const host = client.session();
        const card_id = try host.draftPresentationId(alloc, client.draft_revision - 1);
        defer alloc.free(card_id);
        var newer = try observer.call("_reirin/draft/update", .{ .session_id = client.session_id, .base_revision = client.draft_revision, .text = "new", .attachments = &.{}, .skills = &.{} });
        defer newer.deinit();
        const revision: u64 = @intCast(newer.result().object.get("revision").?.integer);
        const restored_text = if (mode == .rich) "queued $release\n\nnew" else "queued prefix\n\nnew";
        const before_seq = host.events.last_seq;
        const before_replay = try std.json.Stringify.valueAlloc(alloc, host.events.replay(0), .{});
        defer alloc.free(before_replay);
        const before_cards = try std.json.Stringify.valueAlloc(alloc, host.transcript.blocks.items, .{});
        defer alloc.free(before_cards);
        const before_queue = try queueState(alloc, host, mode);
        defer alloc.free(before_queue);
        const card_count = host.transcript.blocks.items.len;
        const root = host.backgrounds.foreground();
        const before_disk = try host.drafts.?.dir.?.dir.readFileAlloc(io_mod.getIo(), "draft.json", alloc, .unlimited);
        defer alloc.free(before_disk);
        const requester_from = client.lines.items.len;
        const observer_from = observer.lines.items.len;
        var fault = injected;
        host.drafts.?.durable_ops = .{ .ctx = &fault, .sync_file = syncFile, .sync_dir = syncDir };
        defer host.drafts.?.durable_ops = .{};
        const request_id: i64 = 777777;
        const request = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = request_id, .method = "_reirin/turn/cancel", .params = .{ .session_id = client.session_id } }, .{});
        defer alloc.free(request);
        const first_allocation = failing.alloc_index;
        failing.has_induced_failure = false;
        if (fail_index) |index| failing.fail_index = try std.math.add(usize, first_allocation, index);
        client.host.message(&client.connection, request);
        const allocations = failing.alloc_index - first_allocation;
        const induced = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        const committed = host.drafts.?.current.draft.revision == revision + 1;
        const requester = try frames(client, requester_from, request_id, revision + 1, restored_text, card_id);
        const observed = try frames(&observer, observer_from, request_id, revision + 1, restored_text, card_id);
        if (!committed) {
            try std.testing.expectEqual(@as(usize, 0), requester.successes);
            try std.testing.expectEqual(@as(usize, 0), requester.drafts + requester.warnings + requester.removals);
            try std.testing.expectEqual(@as(usize, 0), observed.drafts + observed.warnings + observed.removals);
            try std.testing.expectEqual(before_seq, host.events.last_seq);
            try std.testing.expectEqual(revision, host.drafts.?.current.draft.revision);
            try std.testing.expectEqualStrings("new", host.drafts.?.current.draft.text);
            try std.testing.expect(!host.drafts.?.indeterminate);
            const after_replay = try std.json.Stringify.valueAlloc(alloc, host.events.replay(0), .{});
            defer alloc.free(after_replay);
            try std.testing.expectEqualStrings(before_replay, after_replay);
            const after_cards = try std.json.Stringify.valueAlloc(alloc, host.transcript.blocks.items, .{});
            defer alloc.free(after_cards);
            try std.testing.expectEqualStrings(before_cards, after_cards);
            const after_queue = try queueState(alloc, host, mode);
            defer alloc.free(after_queue);
            try std.testing.expectEqualStrings(before_queue, after_queue);
            const after_disk = try host.drafts.?.dir.?.dir.readFileAlloc(io_mod.getIo(), "draft.json", alloc, .unlimited);
            defer alloc.free(after_disk);
            try std.testing.expectEqualStrings(before_disk, after_disk);
            if (root) |value| {
                try std.testing.expect(!value.state.cancel_flag.load(.acquire));
                try std.testing.expect(!value.owner.worker.isCancelRequested());
            }
            if (injected == .before_rename) try std.testing.expectEqual(@as(usize, 1), requester.errors);
        } else {
            try std.testing.expect(injected != .before_rename);
            try std.testing.expectEqual(@as(usize, 1), requester.successes);
            try std.testing.expectEqual(@as(usize, 0), requester.errors);
            try std.testing.expectEqual(@as(usize, 1), requester.drafts);
            try std.testing.expectEqual(@as(usize, 1), observed.drafts);
            try std.testing.expectEqual(@as(usize, 1), requester.removals);
            try std.testing.expectEqual(@as(usize, 1), observed.removals);
            try std.testing.expectEqualStrings(restored_text, host.drafts.?.current.draft.text);
            try std.testing.expectEqual(@as(usize, if (mode == .rich) 1 else 0), host.drafts.?.current.draft.skills.len);
            try std.testing.expectEqual(card_count - 1, host.transcript.blocks.items.len);
            try std.testing.expectEqual(@as(usize, 0), host.backgrounds.follow_ups.items.len);
            try std.testing.expectEqual(@as(usize, 0), host.queued_drafts.items.len);
            if (root) |value| {
                try std.testing.expect(value.state.cancel_flag.load(.acquire));
                try std.testing.expectEqual(@as(usize, 0), value.rich_steering.items.len);
                const pending = try value.state.steering.snapshotForRestore(alloc);
                defer {
                    for (pending) |*entry| entry.deinit(alloc);
                    alloc.free(pending);
                }
                try std.testing.expectEqual(@as(usize, 0), pending.len);
            }
            const uncertain = injected == .after_rename;
            try std.testing.expectEqual(uncertain, host.drafts.?.indeterminate);
            try std.testing.expectEqual(@as(usize, if (uncertain) 1 else 0), requester.warnings);
            try std.testing.expectEqual(@as(usize, if (uncertain) 1 else 0), observed.warnings);
            const disk = try host.drafts.?.dir.?.dir.readFileAlloc(io_mod.getIo(), "draft.json", alloc, .unlimited);
            defer alloc.free(disk);
            const saved = try std.json.parseFromSlice(@import("drafts.zig").Draft, alloc, disk, .{});
            defer saved.deinit();
            try std.testing.expectEqual(revision + 1, saved.value.revision);
            try std.testing.expectEqualStrings(restored_text, saved.value.text);
            if (uncertain) {
                try std.testing.expectError(error.DurableReplacePostRenameFailed, host.drafts.?.snapshot(alloc));
                try std.testing.expectError(error.DurableReplacePostRenameFailed, host.drafts.?.update(revision + 1, "must not replace", &.{}, &.{}, null, null));
                const settled_seq = host.events.last_seq;
                const repeated = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = request_id + 1, .method = "_reirin/turn/cancel", .params = .{ .session_id = client.session_id } }, .{});
                defer alloc.free(repeated);
                client.host.message(&client.connection, repeated);
                try std.testing.expectEqual(settled_seq, host.events.last_seq);
                try std.testing.expectEqual(revision + 1, host.drafts.?.current.draft.revision);
                try std.testing.expectEqualStrings(restored_text, host.drafts.?.current.draft.text);
                const active = host.state().?;
                const session_dir = try @import("../session/session_store.zig").sessionDirPath(alloc, active.store.?.sessions_dir, client.session_id);
                defer alloc.free(session_dir);
                var reopened = try @import("drafts.zig").Store.open(alloc, session_dir);
                defer reopened.deinit();
                var recovered = try reopened.snapshot(alloc);
                defer recovered.deinit();
                try std.testing.expectEqual(revision + 1, recovered.draft.revision);
                try std.testing.expectEqualStrings(restored_text, recovered.draft.text);
                try std.testing.expectEqual(@as(usize, if (mode == .rich) 1 else 0), recovered.draft.skills.len);
            }
        }
        try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
        return .{ .allocations = allocations, .induced = induced, .committed = committed };
    }
};

test "SessionHost public cancellation OOM preserves all accepted state or commits one merged revision and both broadcasts" {
    try test_tier.requireSlow();
    inline for (.{ CancellationTransaction.Mode.idle_follow_up, .plain, .rich }) |mode| {
        const baseline = try CancellationTransaction.run(null, mode, .none);
        try std.testing.expect(baseline.committed);
        try std.testing.expect(baseline.allocations > 0);
        var rejected: usize = 0;
        for (0..baseline.allocations) |index| {
            const result = try CancellationTransaction.run(index, mode, .none);
            try std.testing.expect(result.induced);
            if (!result.committed) rejected += 1;
        }
        try std.testing.expect(rejected > 0);
    }
}

test "SessionHost public queued cancellation distinguishes prepublish failure from postrename success warning and poison" {
    try test_tier.requireSlow();
    inline for (.{ CancellationTransaction.Mode.idle_follow_up, .plain, .rich }) |mode| {
        const rejected = try CancellationTransaction.run(null, mode, .before_rename);
        try std.testing.expect(!rejected.committed);
        const uncertain = try CancellationTransaction.run(null, mode, .after_rename);
        try std.testing.expect(uncertain.committed);
    }
}

test "SessionHost Host.message backgrounds a root from pre-turn history and cancels only that background" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    var seed = support.FakeGateway.init(alloc, &.{.{ .content = "ROUTE_SEED_ANSWER" }});
    defer seed.deinit();
    var detached = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"DETACHED_PARTIAL_SHOWN_NOT_SENT"}, .content = "DETACHED_FINAL_MUST_STAY_HIDDEN" }});
    defer detached.deinit();
    var foreground = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"NEW_FOREGROUND_ANSWER"}, .content = "NEW_FOREGROUND_ANSWER" }});
    defer foreground.deinit();
    var detached_hold: HeldProvider = .{};
    detached_hold.install(&detached);
    var foreground_hold: HeldProvider = .{};
    foreground_hold.install(&foreground);
    const routes = [_]GatewayRoutes.Route{
        .{ .needle = "NEW_FOREGROUND_REQUEST", .gateway = &foreground },
        .{ .needle = "DETACHED_PRIVATE_REQUEST", .gateway = &detached },
    };
    var routing: GatewayRoutes = .{ .fallback = &seed, .routes = &routes };
    var cfg = config(home.home, &seed);
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider() };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer detached_hold.release.set(io_mod.getIo());
    defer foreground_hold.release.set(io_mod.getIo());
    const seed_id = (try client.submitText("ROUTE_SEED_REQUEST", "prompt")).?;
    defer alloc.free(seed_id);
    var seed_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = seed_id, .outcome = "completed" });
    defer seed_finished.deinit();
    const detached_id = (try client.submitText("DETACHED_PRIVATE_REQUEST", "prompt")).?;
    defer alloc.free(detached_id);
    try detached_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var detached_started = try client.wait(.{ .event_type = "turn_started", .turn_id = detached_id });
    defer detached_started.deinit();
    var backgrounded = try client.call("_reirin/turn/background", .{ .session_id = client.session_id });
    defer backgrounded.deinit();
    try std.testing.expectEqualStrings(detached_id, backgrounded.result().object.get("turn_id").?.string);
    var running_background = try client.wait(.{ .event_type = "background", .member = .{ .collection = "background", .key = "turn_id", .id = detached_id, .state = "running" } });
    defer running_background.deinit();
    const foreground_id = (try client.submitText("NEW_FOREGROUND_REQUEST", "prompt")).?;
    defer alloc.free(foreground_id);
    try foreground_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var foreground_started = try client.wait(.{ .event_type = "turn_started", .turn_id = foreground_id });
    defer foreground_started.deinit();
    try std.testing.expectEqualStrings("foreground", foreground_started.params().object.get("root").?.string);
    try support.expectBodyContains(&foreground, 0, "ROUTE_SEED_REQUEST");
    try support.expectBodyContains(&foreground, 0, "ROUTE_SEED_ANSWER");
    const context_turn = try std.fmt.allocPrint(alloc, "Turn {s}: ", .{detached_id[1..]});
    defer alloc.free(context_turn);
    try support.expectBodyContains(&foreground, 0, context_turn);
    try support.expectBodyContains(&foreground, 0, "Their partial assistant output, tool output and steering are not part of this turn's conversation history.");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, foreground.request_bodies.items[0], "DETACHED_PRIVATE_REQUEST"));
    try support.expectBodyNotContains(&foreground, 0, "DETACHED_PARTIAL_SHOWN_NOT_SENT");
    try std.testing.expect(!detached_hold.cancel_flag.?.load(.acquire));
    try std.testing.expect(!foreground_hold.cancel_flag.?.load(.acquire));
    try client.cancelTarget("_reirin/turn/cancel_background", detached_id);
    try std.testing.expect(detached_hold.cancel_flag.?.load(.acquire));
    try std.testing.expect(!foreground_hold.cancel_flag.?.load(.acquire));
    detached_hold.release.set(io_mod.getIo());
    var cancelled = try client.wait(.{ .event_type = "turn_finished", .turn_id = detached_id, .outcome = "cancelled" });
    defer cancelled.deinit();
    var finished_background = try client.wait(.{ .event_type = "background", .member = .{ .collection = "background", .key = "turn_id", .id = detached_id, .state = "cancelled" } });
    defer finished_background.deinit();
    try std.testing.expect(!foreground_hold.cancel_flag.?.load(.acquire));
    foreground_hold.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = foreground_id, .outcome = "completed" });
    defer finished.deinit();
    // Like main, the reply the root showed before detach stays where it was;
    // its later output never reaches the foreground.
    try expectTranscript(client.session(), &.{ "ROUTE_SEED_ANSWER", "DETACHED_PARTIAL_SHOWN_NOT_SENT", "NEW_FOREGROUND_ANSWER" }, "MUST_STAY_HIDDEN");
}

test "SessionHost idle background completion admits one host continuation without consuming the draft" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var detached = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"PRIVATE_BACKGROUND_RESULT"}, .content = "PRIVATE_BACKGROUND_RESULT" }});
    defer detached.deinit();
    var foreground = support.FakeGateway.init(alloc, &.{.{ .content = "FOREGROUND_RESULT" }});
    defer foreground.deinit();
    var report = support.FakeGateway.init(alloc, &.{.{ .content = "AUTOMATIC_BACKGROUND_REPORT" }});
    defer report.deinit();
    var hold: HeldProvider = .{};
    hold.install(&detached);
    const routes = [_]GatewayRoutes.Route{
        .{ .needle = "Report the completed background turns and subagent results to the user.", .gateway = &report },
        .{ .needle = "FOREGROUND_REQUEST", .gateway = &foreground },
    };
    var routing: GatewayRoutes = .{ .fallback = &detached, .routes = &routes };
    var cfg = config(home.home, &detached);
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider() };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer hold.release.set(io_mod.getIo());
    const detached_id = (try client.submitText("BACKGROUND_REQUEST", "prompt")).?;
    defer alloc.free(detached_id);
    try hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var backgrounded = try client.call("_reirin/turn/background", .{ .session_id = client.session_id });
    defer backgrounded.deinit();
    const foreground_id = (try client.submitText("FOREGROUND_REQUEST", "prompt")).?;
    defer alloc.free(foreground_id);
    var foreground_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = foreground_id, .outcome = "completed" });
    defer foreground_finished.deinit();
    hold.release.set(io_mod.getIo());
    var background_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = detached_id, .outcome = "completed" });
    defer background_finished.deinit();
    var report_started = try client.wait(.{ .event_type = "turn_started", .after = background_finished.index + 1 });
    defer report_started.deinit();
    const report_id = report_started.params().object.get("turn_id").?.string;
    var report_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = report_id, .outcome = "completed" });
    defer report_finished.deinit();
    try std.testing.expectEqual(@as(usize, 1), report.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report.request_bodies.items[0], "PRIVATE_BACKGROUND_RESULT"));
    var draft = try client.session().drafts.?.snapshot(alloc);
    defer draft.deinit();
    try std.testing.expectEqual(client.draft_revision, draft.draft.revision);
    try std.testing.expectEqualStrings("", draft.draft.text);
    var loaded = try client.session().state().?.store.?.loadReadOnly(alloc, client.session_id);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.history[loaded.history.len - 1].assistant.user.host_continuation);
    client.host.poll();
    client.host.poll();
    try std.testing.expectEqual(@as(usize, 1), report.request_bodies.items.len);
}

test "SessionHost atomic background submission receives a pending result before an idle report" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var first = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"FIRST_BACKGROUND_RESULT"}, .content = "FIRST_BACKGROUND_RESULT" }});
    defer first.deinit();
    var second = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"SECOND_BACKGROUND_RESULT"}, .content = "SECOND_BACKGROUND_RESULT" }});
    defer second.deinit();
    var recipient = support.FakeGateway.init(alloc, &.{.{ .content = "RECIPIENT_CONSUMED_FIRST" }});
    defer recipient.deinit();
    var report = support.FakeGateway.init(alloc, &.{.{ .content = "REPORTED_SECOND_RESULT" }});
    defer report.deinit();
    var first_hold: HeldProvider = .{};
    first_hold.install(&first);
    var second_hold: HeldProvider = .{};
    second_hold.install(&second);
    const routes = [_]GatewayRoutes.Route{
        .{ .needle = "Report the completed background turns and subagent results to the user.", .gateway = &report },
        .{ .needle = "NEXT_RECIPIENT_REQUEST", .gateway = &recipient },
        .{ .needle = "SECOND_HELD_REQUEST", .gateway = &second },
    };
    var routing: GatewayRoutes = .{ .fallback = &first, .routes = &routes };
    var cfg = config(home.home, &first);
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider() };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer first_hold.release.set(io_mod.getIo());
    defer second_hold.release.set(io_mod.getIo());
    const first_id = (try client.submitText("FIRST_HELD_REQUEST", "prompt")).?;
    defer alloc.free(first_id);
    try first_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    const second_id = (try client.submitText("SECOND_HELD_REQUEST", "background")).?;
    defer alloc.free(second_id);
    try second_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    first_hold.release.set(io_mod.getIo());
    var first_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = first_id, .outcome = "completed" });
    defer first_finished.deinit();
    try std.testing.expect(try client.session().backgrounds.hasPendingReports());
    try std.testing.expectEqual(@as(usize, 0), report.request_bodies.items.len);
    const recipient_id = (try client.submitText("NEXT_RECIPIENT_REQUEST", "background")).?;
    defer alloc.free(recipient_id);
    var recipient_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = recipient_id, .outcome = "completed" });
    defer recipient_finished.deinit();
    try std.testing.expectEqual(@as(usize, 0), report.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), recipient.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recipient.request_bodies.items[0], "FIRST_BACKGROUND_RESULT"));
    try support.expectBodyContains(&recipient, 0, "SECOND_HELD_REQUEST");
    try std.testing.expect(!second_hold.cancel_flag.?.load(.acquire));
    {
        const runtime = &client.session().backgrounds;
        runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer runtime.coordinator.mutex.unlock(io_mod.getIo());
        var records = try runtime.store.?.list(alloc);
        defer records.deinit();
        try std.testing.expectEqual(@as(usize, 2), records.turns.len);
        for (records.turns) |record| {
            if (!std.mem.eql(u8, record.request, "FIRST_HELD_REQUEST")) continue;
            try std.testing.expectEqual(try std.fmt.parseInt(u64, recipient_id[1..], 10), record.attachment.?.recipient_turn_id);
            try std.testing.expect(record.attachment.?.delivered);
        }
    }
    second_hold.release.set(io_mod.getIo());
    var second_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = second_id, .outcome = "completed" });
    defer second_finished.deinit();
    var report_started = try client.wait(.{ .event_type = "turn_started", .after = second_finished.index + 1 });
    defer report_started.deinit();
    var report_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = report_started.params().object.get("turn_id").?.string, .outcome = "completed" });
    defer report_finished.deinit();
    try std.testing.expectEqual(@as(usize, 1), report.request_bodies.items.len);
    try support.expectBodyContains(&report, 0, "SECOND_BACKGROUND_RESULT");
    var loaded = try client.session().state().?.store.?.loadReadOnly(alloc, client.session_id);
    defer loaded.deinit(alloc);
    const saved = try std.json.Stringify.valueAlloc(alloc, loaded.history, .{});
    defer alloc.free(saved);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, saved, "FIRST_BACKGROUND_RESULT"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, saved, "SECOND_BACKGROUND_RESULT"));
}

test "SessionHost admission and retraction write canonical receipts once to the captured requester telemetry sink" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const requester_path = try std.fs.path.join(alloc, &.{ home.home, "requester-telemetry.jsonl" });
    defer alloc.free(requester_path);
    const ambient_path = try std.fs.path.join(alloc, &.{ home.home, "ambient-telemetry.jsonl" });
    defer alloc.free(ambient_path);
    const consent = otel.overrideConsentForTest(.{ .enabled = false });
    defer consent.restore();
    const debug = otel.overrideDebugForTest(.{ .log_level = .debug, .log_scopes = "worker", .telemetry_log = ambient_path });
    defer debug.restore();
    var previous_path_buffer: [otel.max_path_bytes]u8 = undefined;
    const previous_path = otel.logPathOverride(&previous_path_buffer);
    otel.setLogPath("");
    defer otel.setLogPath(previous_path);
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"held telemetry answer"}, .content = "held telemetry answer" }});
    defer gateway.deinit();
    var held: HeldProvider = .{};
    held.install(&gateway);
    const client = try RouteClient.createWithLogPath(alloc, config(home.home, &gateway), home.home, home.root, requester_path);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    const root_text = "ENQUEUE_ROOT 界\n" ** 32;
    const steering_text = "ENQUEUE_STEERING 界\n" ** 8;
    const follow_up_text = "ENQUEUE_FOLLOW_UP 界";
    const root_id = (try client.submitText(root_text, "prompt")).?;
    defer alloc.free(root_id);
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    const steering_id = (try client.submitText(steering_text, "steer")).?;
    defer alloc.free(steering_id);
    try std.testing.expectEqualStrings(root_id, steering_id);
    try std.testing.expect((try client.submitText(follow_up_text, "follow_up")) == null);
    const root_turn_id = client.session().backgrounds.foreground().?.owner.id;
    var retracted = try client.call("_reirin/turn/retract", .{ .session_id = client.session_id });
    defer retracted.deinit();
    try std.testing.expect(fieldEquals(retracted.result().object.get("restored_draft").?, "text", follow_up_text));
    try std.testing.expect(!held.cancel_flag.?.load(.acquire));
    var cancelled = try client.call("_reirin/turn/cancel", .{ .session_id = client.session_id });
    defer cancelled.deinit();
    held.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = root_id, .outcome = "cancelled" });
    defer finished.deinit();
    var empty = try client.call("_reirin/turn/retract", .{ .session_id = client.session_id });
    defer empty.deinit();
    try std.testing.expect(empty.result().object.get("restored_draft").? == .null);
    otel.log(.debug, "worker", .{}, "ambient admission thread", .{});
    const bytes = try test_env.readAbsoluteFile(alloc, requester_path, 1024 * 1024);
    defer alloc.free(bytes);
    const sizes = [_]usize{ root_text.len, steering_text.len, follow_up_text.len };
    const depths = [_]usize{ 1, 1, 2 };
    var receipts: usize = 0;
    var events: usize = 0;
    var retractions: usize = 0;
    var consumptions: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const record = parsed.value.object;
        if (!fieldEquals(parsed.value, "scope", "worker")) continue;
        if (fieldEquals(parsed.value, "event", "prompt_enqueue")) events += 1;
        if (fieldEquals(parsed.value, "event", "prompt_steering_consumed")) consumptions += 1;
        const body = record.get("body").?.string;
        if (fieldEquals(parsed.value, "event", "prompt_steering_retracted")) {
            retractions += 1;
            try std.testing.expectEqualStrings("remaining=1", body);
            try std.testing.expect(fieldEquals(parsed.value, "level", "info"));
            const attrs = record.get("attrs").?;
            try std.testing.expect(fieldEquals(attrs, "session.id", client.session_id));
            try std.testing.expectEqual(@as(i64, @intCast(root_turn_id)), attrs.object.get("reirin.turn_id").?.integer);
        }
        if (!std.mem.startsWith(u8, body, "queued prompt bytes=")) continue;
        try std.testing.expect(receipts < sizes.len);
        const expected = try std.fmt.allocPrint(alloc, "queued prompt bytes={d} queue_depth={d} fast_mode=false effort=auto", .{ sizes[receipts], depths[receipts] });
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, body);
        try std.testing.expect(fieldEquals(parsed.value, "level", "debug"));
        try std.testing.expect(fieldEquals(record.get("attrs").?, "session.id", client.session_id));
        receipts += 1;
    }
    try std.testing.expectEqual(sizes.len, receipts);
    try std.testing.expectEqual(sizes.len, events);
    try std.testing.expectEqual(@as(usize, 1), retractions);
    try std.testing.expectEqual(@as(usize, 0), consumptions);
    const ambient = try test_env.readAbsoluteFile(alloc, ambient_path, 1024 * 1024);
    defer alloc.free(ambient);
    try std.testing.expect(std.mem.find(u8, ambient, "ambient admission thread") != null);
    try std.testing.expect(std.mem.find(u8, ambient, "queued prompt bytes=") == null);
    try std.testing.expect(std.mem.find(u8, ambient, "prompt_steering_retracted") == null);
    try std.testing.expect(std.mem.find(u8, ambient, "prompt_steering_consumed") == null);
}

test "SessionHost consumed steering receipts count plain batches and rich promotions only in the requester sink" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |rich| {
        for ([_]bool{ false, true }) |follow_up| {
            var home: test_env.LeaseHome = undefined;
            try home.install(alloc);
            defer home.deinit(alloc);
            const sync_guard = io_mod.suppressDurableSyncForTest();
            defer sync_guard.restore();
            try test_env.writeTempFile(&home.tmp, "workspace/consumption-probe.txt", "CONSUMPTION_PROBE_CONTENT\n");
            const requester_path = try std.fs.path.join(alloc, &.{ home.home, "requester-consumption.jsonl" });
            defer alloc.free(requester_path);
            const ambient_path = try std.fs.path.join(alloc, &.{ home.home, "ambient-consumption.jsonl" });
            defer alloc.free(ambient_path);
            const consent = otel.overrideConsentForTest(.{ .enabled = false });
            defer consent.restore();
            const debug = otel.overrideDebugForTest(.{ .log_level = .info, .log_scopes = "worker,session,tool", .telemetry_log = ambient_path });
            defer debug.restore();
            var previous_path_buffer: [otel.max_path_bytes]u8 = undefined;
            const previous_path = otel.logPathOverride(&previous_path_buffer);
            otel.setLogPath("");
            defer otel.setLogPath(previous_path);
            var gateway = support.FakeGateway.init(alloc, &.{
                .{
                    .chunks = &.{"HELD_CONSUMPTION_ANSWER"},
                    .content = "HELD_CONSUMPTION_ANSWER",
                    .streamed_tool_starts = &.{.{ .id = "consumption-read", .name = "read_file", .arguments_json = "{\"path\":\"consumption-probe.txt\"}" }},
                    .tool_calls = &.{.{ .id = "consumption-read", .name = "read_file", .arguments_json = "{\"path\":\"consumption-probe.txt\"}" }},
                },
                // A second tool round forces the request overlay holding the
                // drained steering to reset before persistence and finish.
                .{ .tool_calls = &.{.{ .id = "consumption-reread", .name = "read_file", .arguments_json = "{\"path\":\"consumption-probe.txt\"}" }} },
                .{ .content = "CONSUMPTION_SECOND_ANSWER" },
                .{ .content = "CONSUMPTION_FINAL_ANSWER" },
                .{ .content = "CONSUMPTION_RICH_FINAL_ANSWER" },
            });
            defer gateway.deinit();
            var held: HeldProvider = .{};
            held.install(&gateway);
            var cfg = config(home.home, &gateway);
            cfg.allow_native_tools = true;
            cfg.default_agent_step_limit = 8;
            cfg.max_read_file_bytes = 4096;
            cfg.max_read_file_lines = 100;
            cfg.max_read_file_line_len = 1024;
            cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider(), .fallback_model_capabilities_fn = routeCapabilities };
            const client = try RouteClient.createWithLogPath(alloc, cfg, home.home, home.root, requester_path);
            defer client.destroy();
            defer held.release.set(io_mod.getIo());
            if (rich) {
                var skill = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/skills create release" });
                defer skill.deinit();
            }
            var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
            defer attached.deinit();
            const client_store = @import("../../client/store.zig");
            var projection = client_store.SessionStore.init(alloc);
            defer projection.deinit();
            try projection.apply_snapshot(attached.result().object.get("snapshot").?);
            errdefer {
                client.mutex.lockUncancelable(io_mod.getIo());
                defer client.mutex.unlock(io_mod.getIo());
                std.debug.print("Hosted steering route failed (rich={} follow_up={}):\n", .{ rich, follow_up });
                for (client.lines.items[attached.index + 1 ..]) |line| std.debug.print("{s}\n", .{line});
                const failure_log: ?[]u8 = test_env.readAbsoluteFile(alloc, requester_path, 1024 * 1024) catch null;
                if (failure_log) |log| {
                    defer alloc.free(log);
                    std.debug.print("Requester steering telemetry:\n{s}\n", .{log});
                }
            }
            const root_id = (try client.submitText("CONSUMPTION_ROOT", "prompt")).?;
            defer alloc.free(root_id);
            try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
            const root_turn_id = client.session().backgrounds.foreground().?.owner.id;
            const mode = if (follow_up) "follow_up" else "steer";
            const first_id = try client.submitText("CONSUMPTION_PLAIN_PREFIX", mode);
            defer if (first_id) |id| alloc.free(id);
            const first_card_id = try client.session().draftPresentationId(alloc, client.draft_revision - 1);
            defer alloc.free(first_card_id);
            if (follow_up) {
                try std.testing.expect(first_id == null);
            } else {
                try std.testing.expectEqualStrings(root_id, first_id.?);
            }
            if (rich) {
                var updated = try client.call("_reirin/draft/update", .{ .session_id = client.session_id, .base_revision = client.draft_revision, .text = "CONSUMPTION_RICH $release", .attachments = &.{}, .skills = &.{"release"} });
                defer updated.deinit();
                client.draft_revision = @intCast(updated.result().object.get("revision").?.integer);
                var submitted = try client.call("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = client.draft_revision, .mode = mode });
                defer submitted.deinit();
                client.draft_revision += 1;
            } else {
                const second_id = try client.submitText("CONSUMPTION_SECOND_PLAIN", mode);
                defer if (second_id) |id| alloc.free(id);
                if (follow_up) {
                    try std.testing.expect(second_id == null);
                } else {
                    try std.testing.expectEqualStrings(root_id, second_id.?);
                }
            }
            const second_card_id = try client.session().draftPresentationId(alloc, client.draft_revision - 1);
            defer alloc.free(second_card_id);
            const queued_bytes = try test_env.readAbsoluteFile(alloc, requester_path, 1024 * 1024);
            defer alloc.free(queued_bytes);
            try std.testing.expect(std.mem.find(u8, queued_bytes, "prompt_steering_consumed") == null);
            try std.testing.expect(!held.cancel_flag.?.load(.acquire));
            held.release.set(io_mod.getIo());
            var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = root_id });
            defer finished.deinit();
            {
                client.mutex.lockUncancelable(io_mod.getIo());
                defer client.mutex.unlock(io_mod.getIo());
                for (client.lines.items[attached.index + 1 .. finished.index + 1]) |line| {
                    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
                    defer parsed.deinit();
                    if (!(RouteMatch{}).matches(parsed.value)) continue;
                    const event = parsed.value.object.get("params").?;
                    if (!fieldEquals(event, "session_id", client.session_id)) continue;
                    const applied = projection.apply_event(event) catch |err| {
                        std.debug.print("Rejected hosted steering event (rich={} follow_up={}): {s}\n", .{ rich, follow_up, line });
                        return err;
                    };
                    try std.testing.expectEqual(client_store.ApplyOutcome.applied, applied);
                }
            }
            try std.testing.expect(fieldEquals(finished.params(), "outcome", "completed"));
            try support.expectBodyContains(&gateway, 1, "CONSUMPTION_PROBE_CONTENT");
            try support.expectBodyContains(&gateway, 2, "consumption-reread");
            try support.expectBodyContains(&gateway, 2, "CONSUMPTION_PROBE_CONTENT");
            for ([_][]const u8{ first_card_id, second_card_id }) |identity| {
                var cards: usize = 0;
                for (projection.snapshot.?.object.get("blocks").?.array.items) |block| {
                    if (!fieldEquals(block, "block_id", identity)) continue;
                    cards += 1;
                    try std.testing.expect(fieldEquals(block, "kind", "user"));
                    try std.testing.expect(block.object.get("queued").? == .null);
                }
                try std.testing.expectEqual(@as(usize, 1), cards);
                try expectQueuedUserState(client.session(), identity, null, root_id, !rich and !follow_up);
            }
            var loaded = try client.session().state().?.store.?.loadReadOnly(alloc, client.session_id);
            defer loaded.deinit(alloc);
            var persisted_reads: usize = 0;
            for (loaded.history) |turn| {
                const execution = switch (turn) {
                    .assistant => |entry| entry.execution,
                    .interrupted => |entry| entry.execution,
                    else => continue,
                };
                for (execution.tool_steps) |step| {
                    for (step.tool_results) |result| {
                        if (!std.mem.eql(u8, result.tool_call_id, "consumption-read") and
                            !std.mem.eql(u8, result.tool_call_id, "consumption-reread")) continue;
                        try std.testing.expect(result.status == .success);
                        persisted_reads += 1;
                    }
                }
            }
            try std.testing.expectEqual(@as(usize, 2), persisted_reads);
            const bytes = try test_env.readAbsoluteFile(alloc, requester_path, 1024 * 1024);
            defer alloc.free(bytes);
            var receipts: usize = 0;
            var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
            while (lines.next()) |line| {
                const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
                defer parsed.deinit();
                if (!fieldEquals(parsed.value, "event", "prompt_steering_consumed")) continue;
                receipts += 1;
                try std.testing.expect(fieldEquals(parsed.value, "scope", "worker"));
                try std.testing.expect(fieldEquals(parsed.value, "level", "info"));
                try std.testing.expect(fieldEquals(parsed.value, "body", if (rich) "count=1" else "count=2"));
                const attrs = parsed.value.object.get("attrs").?;
                try std.testing.expect(fieldEquals(attrs, "session.id", client.session_id));
                try std.testing.expectEqual(@as(i64, @intCast(root_turn_id)), attrs.object.get("reirin.turn_id").?.integer);
            }
            try std.testing.expectEqual(@as(usize, if (rich) 2 else 1), receipts);
            otel.log(.info, "worker", .{}, "ambient consumption thread", .{});
            const ambient = try test_env.readAbsoluteFile(alloc, ambient_path, 1024 * 1024);
            defer alloc.free(ambient);
            try std.testing.expect(std.mem.find(u8, ambient, "ambient consumption thread") != null);
            try std.testing.expect(std.mem.find(u8, ambient, "prompt_steering_consumed") == null);
        }
    }
}

test "SessionHost attach steering and follow-up finish within one second while the provider stays held" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"held answer"}, .content = "held answer" }});
    defer gateway.deinit();
    var held: HeldProvider = .{};
    held.install(&gateway);
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    const root_id = (try client.submitText("LIVE_CONTROL_ROOT", "prompt")).?;
    defer alloc.free(root_id);
    held.entered.waitTimeout(io_mod.getIo(), wait_timeout) catch return error.ProviderNeverEnteredHeldStream;
    const Controls = struct {
        client: *RouteClient,
        root_id: []const u8,
        done: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            defer self.done.set(io_mod.getIo());
            self.exercise() catch |err| {
                self.failure = err;
            };
        }

        fn exercise(self: *@This()) !void {
            var attached = try self.client.call("_reirin/session/attach", .{ .session_id = self.client.session_id });
            defer attached.deinit();
            const steering_id = (try self.client.submitText("LIVE_CONTROL_STEERING", "steer")) orelse return error.ExpectedSteeringTurn;
            defer self.client.alloc.free(steering_id);
            try std.testing.expectEqualStrings(self.root_id, steering_id);
            const follow_up = try self.client.submitText("LIVE_CONTROL_FOLLOW_UP", "follow_up");
            defer if (follow_up) |turn| self.client.alloc.free(turn);
            try std.testing.expect(follow_up == null);
        }
    };
    var controls: Controls = .{ .client = client, .root_id = root_id };
    const control_thread = try io_mod.spawnThread(.{}, Controls.run, .{&controls});
    defer {
        held.release.set(io_mod.getIo());
        control_thread.join();
    }
    controls.done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } }) catch return error.LiveControlsBlockedWhileProviderHeld;
    if (controls.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expect(!held.cancel_flag.?.load(.acquire));
    var cancelled = try client.call("_reirin/turn/cancel", .{ .session_id = client.session_id });
    defer cancelled.deinit();
    try std.testing.expect(fieldEquals(cancelled.result().object.get("restored_draft").?, "text", "LIVE_CONTROL_STEERING\n\nLIVE_CONTROL_FOLLOW_UP"));
    held.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = root_id, .outcome = "cancelled" });
    defer finished.deinit();
}

test "SessionHost Host.message delivers follow_up as plain input at the same root would-end boundary" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    var first = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"FIRST_QUEUED_ANSWER"}, .content = "FIRST_QUEUED_ANSWER" }});
    defer first.deinit();
    var next = support.FakeGateway.init(alloc, &.{.{ .content = "FOLLOW_UP_ANSWER" }});
    defer next.deinit();
    var held: HeldProvider = .{};
    held.install(&first);
    const routes = [_]GatewayRoutes.Route{.{ .needle = "QUEUED_FOLLOW_UP_REQUEST", .gateway = &next }};
    var routing: GatewayRoutes = .{ .fallback = &first, .routes = &routes };
    var cfg = config(home.home, &first);
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider() };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    const first_id = (try client.submitText("FIRST_QUEUED_REQUEST", "prompt")).?;
    defer alloc.free(first_id);
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var started = try client.wait(.{ .event_type = "turn_started", .turn_id = first_id });
    defer started.deinit();
    const queued = try client.submitText("QUEUED_FOLLOW_UP_REQUEST", "follow_up");
    defer if (queued) |id| alloc.free(id);
    try std.testing.expect(queued == null);
    const queued_block_id = try client.session().draftPresentationId(alloc, client.draft_revision - 1);
    defer alloc.free(queued_block_id);
    try expectQueuedUserState(client.session(), queued_block_id, "follow_up", null, null);
    try std.testing.expectEqual(@as(usize, 0), next.request_bodies.items.len);
    try std.testing.expect(!held.cancel_flag.?.load(.acquire));
    held.release.set(io_mod.getIo());
    var first_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = first_id, .outcome = "completed" });
    defer first_finished.deinit();
    try std.testing.expectEqual(@as(usize, 1), first.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), next.request_bodies.items.len);
    try support.expectBodyNotContains(&first, 0, "QUEUED_FOLLOW_UP_REQUEST");
    try support.expectBodyContains(&next, 0, "FIRST_QUEUED_REQUEST");
    try support.expectBodyContains(&next, 0, "FIRST_QUEUED_ANSWER");
    try support.expectBodyContains(&next, 0, "QUEUED_FOLLOW_UP_REQUEST");
    try support.expectBodyNotContains(&next, 0, "<user_steering>");
    try expectTranscript(client.session(), &.{ "FIRST_QUEUED_ANSWER", "FOLLOW_UP_ANSWER" }, null);
    try expectQueuedUserState(client.session(), queued_block_id, null, first_id, false);
    var loaded = try client.session().state().?.store.?.loadReadOnly(alloc, client.session_id);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), loaded.history.len);
    const execution = loaded.history[0].assistant.execution;
    const follow_up = for (execution.steering) |entry| {
        if (std.mem.eql(u8, entry.text, "QUEUED_FOLLOW_UP_REQUEST")) break entry;
    } else return error.TestExpectedFollowUp;
    try std.testing.expect(follow_up.root_user_authority);
    try std.testing.expectEqual(@import("../shared/types.zig").SteeringDeliveryForm.plain, follow_up.delivery);
    client.mutex.lockUncancelable(io_mod.getIo());
    defer client.mutex.unlock(io_mod.getIo());
    var starts: usize = 0;
    var finishes: usize = 0;
    for (client.lines.items) |line| {
        const frame = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer frame.deinit();
        const params = frame.value.object.get("params") orelse continue;
        if (params != .object) continue;
        if (fieldEquals(params, "type", "turn_started")) starts += 1;
        if (fieldEquals(params, "type", "turn_finished")) finishes += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), starts);
    try std.testing.expectEqual(@as(usize, 1), finishes);
}

test "SessionHost retract restores newest queued original without cancelling and cancel restores remaining FIFO" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "must not run" }});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.cooperative = true;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const root_id = (try client.submitText("held root", "prompt")).?;
    defer alloc.free(root_id);
    const first = (try client.submitText("FIRST_STEERING", "steer")).?;
    defer alloc.free(first);
    try std.testing.expect((try client.submitText("SECOND_FOLLOW_UP", "follow_up")) == null);
    const third = (try client.submitText("THIRD_STEERING", "steer")).?;
    defer alloc.free(third);
    var newer = try client.call("_reirin/draft/update", .{ .session_id = client.session_id, .base_revision = client.draft_revision, .text = "NEWER_DRAFT", .attachments = &.{}, .skills = &.{} });
    defer newer.deinit();
    var retracted = try client.call("_reirin/turn/retract", .{ .session_id = client.session_id });
    defer retracted.deinit();
    const newest = retracted.result().object.get("restored_draft").?;
    try std.testing.expect(fieldEquals(newest, "text", "THIRD_STEERING\n\nNEWER_DRAFT"));
    const retracted_originals = retracted.result().object.get("restored").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), retracted_originals.len);
    try std.testing.expect(fieldEquals(retracted_originals[0], "text", "THIRD_STEERING"));
    try std.testing.expect(!client.session().backgrounds.foreground().?.state.cancel_flag.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
    var cancelled = try client.call("_reirin/turn/cancel", .{ .session_id = client.session_id });
    defer cancelled.deinit();
    try std.testing.expect(fieldEquals(cancelled.result().object.get("restored_draft").?, "text", "FIRST_STEERING\n\nSECOND_FOLLOW_UP\n\nTHIRD_STEERING\n\nNEWER_DRAFT"));
    const originals = cancelled.result().object.get("restored").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), originals.len);
    try std.testing.expect(fieldEquals(originals[0], "text", "FIRST_STEERING"));
    try std.testing.expect(fieldEquals(originals[1], "text", "SECOND_FOLLOW_UP"));
    var empty = try client.call("_reirin/turn/retract", .{ .session_id = client.session_id });
    defer empty.deinit();
    try std.testing.expect(empty.result().object.get("restored_draft").? == .null);
    try std.testing.expectEqual(@as(usize, 0), empty.result().object.get("restored").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
}

fn expectQueuedUserState(host: *session_host.SessionHost, block_id: []const u8, queued: ?[]const u8, turn_id: ?[]const u8, steering: ?bool) !void {
    const alloc = std.testing.allocator;
    const bytes = try host.snapshot(alloc, .en);
    defer alloc.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    var count: usize = 0;
    for (parsed.value.object.get("blocks").?.array.items) |block| {
        if (!fieldEquals(block, "block_id", block_id)) continue;
        count += 1;
        try std.testing.expect(fieldEquals(block, "kind", "user"));
        if (queued) |expected| {
            try std.testing.expect(fieldEquals(block, "queued", expected));
        } else try std.testing.expect(block.object.get("queued").? == .null);
        if (turn_id) |expected| try std.testing.expect(fieldEquals(block, "turn_id", expected));
        if (steering) |expected| try std.testing.expectEqual(expected, block.object.get("steering").?.bool);
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "SessionHost queued identical steering has distinct stable cards and rejected admission has none" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .chunks = &.{"before steering"}, .content = "before steering" },
        .{ .content = "after steering" },
    });
    defer gateway.deinit();
    var held: HeldProvider = .{};
    held.install(&gateway);
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    const root_id = (try client.submitText("steering root", "prompt")).?;
    defer alloc.free(root_id);
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var started = try client.wait(.{ .event_type = "turn_started", .turn_id = root_id });
    defer started.deinit();
    var ids: [2][]u8 = undefined;
    var owned: usize = 0;
    defer for (ids[0..owned]) |id| alloc.free(id);
    for (&ids) |*id| {
        const turn = (try client.submitText("identical steering", "steer")).?;
        defer alloc.free(turn);
        try std.testing.expectEqualStrings(root_id, turn);
        id.* = try client.session().draftPresentationId(alloc, client.draft_revision - 1);
        owned += 1;
        try expectQueuedUserState(client.session(), id.*, "steer", null, null);
    }
    try std.testing.expect(!std.mem.eql(u8, ids[0], ids[1]));
    const too_large = try alloc.alloc(u8, @import("engine/libreirin_steering.zig").max_message_bytes + 1);
    defer alloc.free(too_large);
    @memset(too_large, 'x');
    try std.testing.expectError(error.HostRouteRejected, client.submitText(too_large, "steer"));
    const rejected_id = try client.session().draftPresentationId(alloc, client.draft_revision);
    defer alloc.free(rejected_id);
    var retained = try client.session().drafts.?.snapshot(alloc);
    defer retained.deinit();
    try std.testing.expectEqual(client.draft_revision, retained.draft.revision);
    try std.testing.expectEqualStrings(too_large, retained.draft.text);
    {
        client.session().mutex.lockUncancelable(io_mod.getIo());
        defer client.session().mutex.unlock(io_mod.getIo());
        for (client.session().transcript.blocks.items) |block| try std.testing.expect(!std.mem.eql(u8, block.block_id, rejected_id));
    }
    held.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = root_id, .outcome = "completed" });
    defer finished.deinit();
    for (ids) |id| try expectQueuedUserState(client.session(), id, null, root_id, true);
    var loaded = try client.session().state().?.store.?.loadReadOnly(alloc, client.session_id);
    defer loaded.deinit(alloc);
    var durable = @import("transcript.zig").TranscriptModel.init(alloc);
    defer durable.deinit();
    try durable.fromHistory(loaded.history);
    // Durable steering omits runtime presentation identity (session_codec
    // "durable steering omits runtime identity"), so a cold reload rebuilds
    // exactly one steering card per accepted message and none for the rejection.
    var durable_steering: usize = 0;
    for (durable.blocks.items) |block| if (block.kind == .user and block.steering == true) {
        durable_steering += 1;
        try std.testing.expect(block.queued == null);
        try std.testing.expectEqualStrings("identical steering", block.text.?.literal);
    };
    try std.testing.expectEqual(ids.len, durable_steering);
    for (ids) |id| {
        var additions: usize = 0;
        client.mutex.lockUncancelable(io_mod.getIo());
        defer client.mutex.unlock(io_mod.getIo());
        for (client.lines.items) |line| {
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
            defer parsed.deinit();
            if (!(RouteMatch{ .event_type = "block_added" }).matches(parsed.value)) continue;
            const block = parsed.value.object.get("params").?.object.get("block").?;
            if (fieldEquals(block, "block_id", id)) additions += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), additions);
    }
}

test "SessionHost queued admission OOM commits authority draft card and replay together or none" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.cooperative = true;
    var registry = try registry_mod.Registry.init(alloc, cfg);
    defer registry.deinit();
    const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    const revision = try host.drafts.?.update(0, "atomic queued draft", &.{}, &.{}, null, null);
    {
        var preview = try host.drafts.?.snapshot(alloc);
        defer preview.deinit();
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        const prior_seq = host.events.last_seq;
        host.backgrounds.alloc = failing.allocator();
        defer host.backgrounds.alloc = alloc;
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        try std.testing.expectError(error.OutOfMemory, host.prepareQueuedDraftLocked(alloc, &preview, "[]", "follow_up"));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(prior_seq, host.events.last_seq);
        try std.testing.expectEqual(@as(usize, 0), host.backgrounds.liveness().queued);
        try std.testing.expectEqual(@as(usize, 0), host.queued_drafts.items.len);
        try std.testing.expectEqual(@as(usize, 0), host.transcript.blocks.items.len);
        var unchanged = try host.drafts.?.snapshot(alloc);
        defer unchanged.deinit();
        try std.testing.expectEqual(revision, unchanged.draft.revision);
        try std.testing.expectEqualStrings("atomic queued draft", unchanged.draft.text);
    }
    const original_log = host.events;
    var reached_success = false;
    var rejected: usize = 0;
    for (0..128) |fail_index| {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        host.events = @import("event_log.zig").EventLog.init(failing.allocator());
        defer {
            host.events.deinit();
            host.events = original_log;
        }
        var preview = try host.drafts.?.snapshot(alloc);
        var preview_owned = true;
        defer if (preview_owned) preview.deinit();
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        const prepared_result = host.prepareQueuedDraftLocked(alloc, &preview, "[{\"type\":\"text\",\"text\":\"atomic queued draft\"}]", "follow_up");
        if (prepared_result) |token| {
            var prepared = token;
            defer prepared.deinit();
            var consumption = try host.drafts.?.prepareConsume(revision);
            defer consumption.deinit();
            try consumption.stage();
            var consumed = host.drafts.?.commitConsume(try host.drafts.?.persistPreparedConsume(&consumption));
            defer consumed.deinit();
            const turn_id = prepared.commit(&preview);
            preview_owned = false;
            try std.testing.expect(turn_id == null);
            reached_success = true;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            rejected += 1;
            var unchanged = try host.drafts.?.snapshot(alloc);
            defer unchanged.deinit();
            try std.testing.expectEqual(revision, unchanged.draft.revision);
            try std.testing.expectEqualStrings("atomic queued draft", unchanged.draft.text);
            try std.testing.expectEqual(@as(usize, 0), host.backgrounds.liveness().queued);
            try std.testing.expectEqual(@as(usize, 0), host.queued_drafts.items.len);
            try std.testing.expectEqual(@as(usize, 0), host.transcript.blocks.items.len);
            try std.testing.expectEqual(@as(u64, 0), host.events.last_seq);
            continue;
        }
        try std.testing.expect(!failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 1), host.backgrounds.liveness().queued);
        try std.testing.expectEqual(@as(usize, 1), host.queued_drafts.items.len);
        try std.testing.expectEqual(@as(usize, 1), host.transcript.blocks.items.len);
        try std.testing.expectEqual(@as(u64, 1), host.events.last_seq);
        try std.testing.expectEqualStrings(host.transcript.blocks.items[0].block_id, host.events.replay(0).events[0].event.object.get("block").?.object.get("block_id").?.string);
        var cleared = try host.drafts.?.snapshot(alloc);
        defer cleared.deinit();
        try std.testing.expectEqual(revision + 1, cleared.draft.revision);
        try std.testing.expectEqualStrings("", cleared.draft.text);
        break;
    }
    try std.testing.expect(reached_success);
    try std.testing.expect(rejected != 0);
}

test "SessionHost queued admission reserves its actual outbound frame before draft consumption" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const outbound = @import("../shared/outbound_fifo.zig");
    const PreparedSend = @import("../shared/prepared_send.zig").PreparedSend;
    const Boundary = struct {
        queue: outbound.Queue,
        unprepared_calls: usize = 0,

        fn prepare(raw: ?*anyopaque, line: []const u8) anyerror!PreparedSend {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const token = self.queue.prepare(line) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.Closed, error.Overflow => {
                    self.queue.close(true);
                    return .disconnected;
                },
            };
            return .{ .frame = .{ .ctx = self, .token = token, .commit_fn = commit, .discard_fn = discard } };
        }

        fn commit(raw: *anyopaque, token: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.queue.commit(@ptrCast(@alignCast(token)));
        }

        fn discard(raw: *anyopaque, token: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.queue.discard(@ptrCast(@alignCast(token)));
        }

        fn send(raw: ?*anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.unprepared_calls += 1;
            return error.UnpreparedTransportSend;
        }
    };
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.cooperative = true;
    var registry = try registry_mod.Registry.init(alloc, cfg);
    defer registry.deinit();
    const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var boundary: Boundary = .{ .queue = outbound.Queue.init(failing.allocator(), outbound.default_max_bytes) };
    defer boundary.queue.deinit();
    try host.attach(.{ .id = 991, .ctx = &boundary, .send_fn = Boundary.send, .prepare_fn = Boundary.prepare });
    defer _ = host.detach(991);
    const revision = try host.drafts.?.update(0, "preallocated outbound queued draft", &.{}, &.{}, null, null);
    const blocks = "[{\"type\":\"text\",\"text\":\"preallocated outbound queued draft\"}]";
    var preview = try host.drafts.?.snapshot(alloc);
    var preview_owned = true;
    defer if (preview_owned) preview.deinit();
    const prior_seq = host.events.last_seq;
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    try std.testing.expectError(error.OutOfMemory, host.prepareQueuedDraftLocked(alloc, &preview, blocks, "follow_up"));
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), boundary.queue.queuedBytes());
    try std.testing.expect(boundary.queue.tryNext() == null);
    try std.testing.expectEqual(prior_seq, host.events.last_seq);
    try std.testing.expectEqual(@as(usize, 0), host.backgrounds.liveness().queued);
    try std.testing.expectEqual(@as(usize, 0), host.queued_drafts.items.len);
    try std.testing.expectEqual(@as(usize, 0), host.transcript.blocks.items.len);
    {
        var unchanged = try host.drafts.?.snapshot(alloc);
        defer unchanged.deinit();
        try std.testing.expectEqual(revision, unchanged.draft.revision);
        try std.testing.expectEqualStrings("preallocated outbound queued draft", unchanged.draft.text);
    }
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    failing.has_induced_failure = false;
    var prepared = try host.prepareQueuedDraftLocked(alloc, &preview, blocks, "follow_up");
    defer prepared.deinit();
    try std.testing.expect(boundary.queue.queuedBytes() > 0);
    try std.testing.expect(boundary.queue.tryNext() == null);
    try std.testing.expectEqual(prior_seq, host.events.last_seq);
    var consumption = try host.drafts.?.prepareConsume(revision);
    defer consumption.deinit();
    try consumption.stage();
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    var consumed = host.drafts.?.commitConsume(try host.drafts.?.persistPreparedConsume(&consumption));
    defer consumed.deinit();
    const turn_id = prepared.commit(&preview);
    preview_owned = false;
    try std.testing.expect(turn_id == null);
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), boundary.unprepared_calls);
    try std.testing.expectEqual(@as(usize, 1), host.backgrounds.liveness().queued);
    try std.testing.expectEqual(prior_seq + 1, host.events.last_seq);
    const frame = boundary.queue.tryNext() orelse return error.MissingCommittedQueueFrame;
    defer boundary.queue.finish(frame);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
    defer parsed.deinit();
    const params = parsed.value.object.get("params").?;
    try std.testing.expectEqual(prior_seq + 1, @as(u64, @intCast(params.object.get("seq").?.integer)));
    const block = params.object.get("block").?;
    try std.testing.expect(fieldEquals(block, "block_id", host.transcript.blocks.items[0].block_id));
    try std.testing.expect(fieldEquals(block, "queued", "follow_up"));
    try std.testing.expect(boundary.queue.tryNext() == null);
}

test "SessionHost failed followup dequeue restores both queue heads and retains its stable card" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "restored followup" }});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.cooperative = true;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const host = client.session();
    host.running.store(true, .release);
    defer host.running.store(false, .release);
    try std.testing.expect((try client.submitText("same queued text", "follow_up")) == null);
    const block_id = try host.draftPresentationId(alloc, client.draft_revision - 1);
    defer alloc.free(block_id);
    const original_head = host.backgrounds.follow_ups.items[0];
    const original_revision = host.queued_drafts.items[0].draft.revision;
    try std.testing.expectError(error.SessionBusy, host.pollCommands());
    try std.testing.expectEqual(@as(usize, 1), host.backgrounds.follow_ups.items.len);
    try std.testing.expectEqual(@as(usize, 1), host.queued_drafts.items.len);
    try std.testing.expect(host.pending_draft == null);
    try std.testing.expect(host.pending_presentation_id == null);
    try std.testing.expect(host.backgrounds.follow_ups.items[0].blocks.ptr == original_head.blocks.ptr);
    try std.testing.expectEqualStrings(block_id, host.backgrounds.follow_ups.items[0].presentation_id.?);
    try std.testing.expectEqual(original_revision, host.queued_drafts.items[0].draft.revision);
    try expectQueuedUserState(host, block_id, "follow_up", null, null);
    const other = try client.host.registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    const same_revision_other_origin = try other.draftPresentationId(alloc, original_revision);
    defer alloc.free(same_revision_other_origin);
    try std.testing.expect(!std.mem.eql(u8, block_id, same_revision_other_origin));
    host.running.store(false, .release);
    client.host.poll();
    client.host.poll();
    var finished = try client.wait(.{ .event_type = "turn_finished", .outcome = "completed" });
    defer finished.deinit();
    try expectQueuedUserState(host, block_id, null, finished.params().object.get("turn_id").?.string, false);
    host.running.store(true, .release);
    try std.testing.expect((try client.submitText("discard this queued followup", "follow_up")) == null);
    const discarded_id = try host.draftPresentationId(alloc, client.draft_revision - 1);
    defer alloc.free(discarded_id);
    try expectQueuedUserState(host, discarded_id, "follow_up", null, null);
    try host.shutdown();
    var removed_discarded = false;
    {
        client.mutex.lockUncancelable(io_mod.getIo());
        defer client.mutex.unlock(io_mod.getIo());
        for (client.lines.items[finished.index + 1 ..]) |line| {
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
            defer parsed.deinit();
            const params = parsed.value.object.get("params") orelse continue;
            if (params != .object) continue;
            if (!fieldEquals(params, "type", "block_removed")) continue;
            try std.testing.expect(!fieldEquals(params, "block_id", block_id));
            if (fieldEquals(params, "block_id", discarded_id)) removed_discarded = true;
        }
    }
    try std.testing.expect(removed_discarded);
    try std.testing.expectEqual(@as(usize, 0), host.transcript.blocks.items.len);
    const reopened = try session_host.SessionHost.load(alloc, cfg, .{ .session_id = client.session_id, .workspace_root = home.root, .environment = &home.environ });
    defer alloc.destroy(reopened);
    defer reopened.deinit();
    const reopened_snapshot = try reopened.snapshot(alloc, .en);
    defer alloc.free(reopened_snapshot);
    const parsed_reopened = try std.json.parseFromSlice(std.json.Value, alloc, reopened_snapshot, .{});
    defer parsed_reopened.deinit();
    var retained_consumed_user = false;
    for (parsed_reopened.value.object.get("blocks").?.array.items) |block| {
        if (!fieldEquals(block, "kind", "user")) continue;
        try std.testing.expect(!fieldEquals(block, "text", "discard this queued followup"));
        if (fieldEquals(block, "text", "same queued text")) retained_consumed_user = true;
    }
    try std.testing.expect(retained_consumed_user);
}

test "SessionHost root cancellation discards both steering and root-owned follow-up cards" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "next root answer" }});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.cooperative = true;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const root_id = (try client.submitText("cancel before provider execution", "prompt")).?;
    defer alloc.free(root_id);
    const steered_root = (try client.submitText("unconsumed steering", "steer")).?;
    defer alloc.free(steered_root);
    const steering_id = try client.session().draftPresentationId(alloc, client.draft_revision - 1);
    defer alloc.free(steering_id);
    try std.testing.expect((try client.submitText("unrelated queued followup", "follow_up")) == null);
    const followup_id = try client.session().draftPresentationId(alloc, client.draft_revision - 1);
    defer alloc.free(followup_id);
    try expectQueuedUserState(client.session(), steering_id, "steer", null, null);
    try expectQueuedUserState(client.session(), followup_id, "follow_up", null, null);
    client.session().cancelForegroundRoot();
    client.host.poll();
    {
        client.session().mutex.lockUncancelable(io_mod.getIo());
        defer client.session().mutex.unlock(io_mod.getIo());
        for (client.session().transcript.blocks.items) |block| {
            try std.testing.expect(!std.mem.eql(u8, block.block_id, steering_id));
            try std.testing.expect(!std.mem.eql(u8, block.block_id, followup_id));
        }
    }
    try std.testing.expectEqual(@as(usize, 0), client.session().backgrounds.liveness().queued);
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
}

test "SessionHost backgrounding retains follow-up ownership on the same detached root" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .content = "detached background answer" },
        .{ .content = "foreground followup answer" },
    });
    defer gateway.deinit();
    var report = support.FakeGateway.init(alloc, &.{.{ .content = "AUTOMATIC_BACKGROUND_REPORT" }});
    defer report.deinit();
    const routes = [_]GatewayRoutes.Route{.{ .needle = "Report the completed background turns and subagent results to the user.", .gateway = &report }};
    var routing: GatewayRoutes = .{ .fallback = &gateway, .routes = &routes };
    var cfg = config(home.home, &gateway);
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider() };
    cfg.cooperative = true;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const root_id = (try client.submitText("detach before execution", "prompt")).?;
    defer alloc.free(root_id);
    try std.testing.expect((try client.submitText("queued through detach", "follow_up")) == null);
    const block_id = try client.session().draftPresentationId(alloc, client.draft_revision - 1);
    defer alloc.free(block_id);
    try expectQueuedUserState(client.session(), block_id, "follow_up", null, null);
    var detached = try client.call("_reirin/turn/background", .{ .session_id = client.session_id });
    defer detached.deinit();
    try std.testing.expectEqualStrings(root_id, detached.result().object.get("turn_id").?.string);
    try expectQueuedUserState(client.session(), block_id, "follow_up", null, null);
    client.host.poll();
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = root_id, .outcome = "completed" });
    defer finished.deinit();
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try support.expectBodyContains(&gateway, 1, "detached background answer");
    try support.expectBodyContains(&gateway, 1, "queued through detach");
    try support.expectBodyNotContains(&gateway, 1, "<user_steering>");
    // The completed detached root is reported once by an automatic foreground
    // turn; the follow-up stayed with the detached root and is not resubmitted.
    client.host.poll();
    var reported = try client.wait(.{ .event_type = "turn_finished", .except_turn_id = root_id, .outcome = "completed", .after = finished.index + 1 });
    defer reported.deinit();
    try std.testing.expectEqual(@as(usize, 1), report.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 0), client.session().backgrounds.liveness().foreground);
    try std.testing.expectEqual(@as(usize, 0), client.session().backgrounds.liveness().queued);
    client.session().mutex.lockUncancelable(io_mod.getIo());
    defer client.session().mutex.unlock(io_mod.getIo());
    for (client.session().transcript.blocks.items) |block| try std.testing.expect(!std.mem.eql(u8, block.block_id, block_id));
}

test "SessionHost idle parent publishes named child tool metrics without snapshot sampling" {
    try test_tier.requireSlow();
    const Gate = struct {
        started: std.Io.Event = .unset,
        advance: std.Io.Event = .unset,
        tools_finished: std.Io.Event = .unset,
        chunks: usize = 0,

        fn chunk(raw: *anyopaque, _: stream_provider.ModelRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.chunks += 1;
            if (self.chunks == 1) {
                self.started.set(io_mod.getIo());
                try self.advance.waitTimeout(io_mod.getIo(), wait_timeout);
            } else {
                self.tools_finished.set(io_mod.getIo());
            }
        }
    };
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    try test_env.writeTempFile(&home.tmp, "workspace/metrics-child.txt", "CHILD_METRIC_SOURCE\n");
    try test_env.writeTempFile(&home.tmp, "workspace/metrics-held.sh", "mkfifo metrics-hold\nread -r line < metrics-hold\n");
    const ToolCall = @import("../shared/types.zig").ToolCall;
    const spawn = [_]ToolCall{.{ .id = "metrics-child-create", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"message\",\"agent\":\"metrics-reviewer\",\"message\":\"CHILD_METRICS_TASK\"}}" }};
    const read = [_]ToolCall{.{ .id = "metrics-child-read", .name = "read_file", .arguments_json = "{\"path\":\"metrics-child.txt\"}" }};
    const failure = [_]ToolCall{.{ .id = "metrics-child-failure", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"exit 7\",\"profile\":\"clean\",\"yield_time_ms\":30000}" }};
    const held = [_]ToolCall{.{ .id = "metrics-child-held", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"sh metrics-held.sh\",\"profile\":\"clean\",\"yield_time_ms\":30000,\"timeout_ms\":60000}" }};
    var parent = support.FakeGateway.init(alloc, &.{ .{ .tool_calls = &spawn }, .{ .content = "PARENT_METRICS_ACKED" } });
    defer parent.deinit();
    var child = support.FakeGateway.init(alloc, &.{
        .{ .chunks = &.{"Prepare child tools."}, .tool_calls = &read },
        .{ .tool_calls = &failure },
        .{ .chunks = &.{"Child tools finished."}, .tool_calls = &held },
        .{ .content = "CHILD_METRICS_FINISHED" },
    });
    defer child.deinit();
    var gate: Gate = .{};
    child.on_content_chunk_ctx = &gate;
    child.on_content_chunk = Gate.chunk;
    const routes = [_]GatewayRoutes.Route{.{ .needle = "CHILD_METRICS_TASK", .gateway = &child, .child_only = true }};
    var routing: GatewayRoutes = .{ .fallback = &parent, .routes = &routes };
    var cfg = config(home.home, &parent);
    cfg.allow_native_tools = true;
    cfg.default_agent_step_limit = 8;
    cfg.max_read_file_bytes = 4096;
    cfg.max_read_file_lines = 100;
    cfg.max_read_file_line_len = 1024;
    cfg.max_command_output_bytes = 4096;
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider(), .fallback_model_capabilities_fn = routeCapabilities };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer gate.advance.set(io_mod.getIo());
    routing.parent_session_id = client.session_id;
    const parent_id = (try client.submitText("PARENT_DELEGATES_METRICS", "prompt")).?;
    defer alloc.free(parent_id);
    try gate.started.waitTimeout(io_mod.getIo(), wait_timeout);
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = parent_id, .outcome = "completed" });
    defer finished.deinit();
    gate.advance.set(io_mod.getIo());
    try gate.tools_finished.waitTimeout(io_mod.getIo(), wait_timeout);
    try std.testing.expectEqual(@as(usize, 3), child.request_bodies.items.len);
    support.expectBodyContains(&child, 2, "CHILD_METRIC_SOURCE") catch return error.ChildReadMissingFromProviderContext;
    support.expectBodyContains(&child, 2, "metrics-child-failure") catch return error.ChildFailureMissingFromProviderContext;
    var after = finished.index + 1;
    var observed = false;
    while (!observed) {
        var update = try client.wait(.{ .after = after, .event_type = "activity" });
        defer update.deinit();
        after = update.index + 1;
        for (update.params().object.get("activity").?.array.items) |row| {
            if (!fieldEquals(row, "kind", "subagent") or !fieldEquals(row, "title", "metrics-reviewer")) continue;
            if (row.object.get("steps").?.integer != 2) continue;
            if (!fieldEquals(row, "target", "Running sh metrics-held.sh")) continue;
            try std.testing.expectEqual(@as(i64, 1), row.object.get("failed_steps").?.integer);
            try std.testing.expect(!fieldEquals(row, "phase", "finished"));
            observed = true;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), parent.request_bodies.items.len);
}

fn expectChildActivity(client: *RouteClient, expected_ids: []const []const u8) !void {
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer attached.deinit();
    const snapshot = attached.result().object.get("snapshot").?;
    var count: usize = 0;
    for (snapshot.object.get("activity").?.array.items) |row| {
        if (!fieldEquals(row, "kind", "subagent")) continue;
        count += 1;
        const found = for (expected_ids) |id| {
            if (fieldEquals(row, "id", id)) break true;
        } else false;
        try std.testing.expect(found);
        try std.testing.expect(row.object.get("title").?.string.len != 0);
        try std.testing.expect(row.object.get("elapsed_ms").?.integer >= 0);
        try std.testing.expect(row.object.get("steps").?.integer >= 0);
        try std.testing.expect(!fieldEquals(row, "phase", "finished"));
    }
    try std.testing.expectEqual(expected_ids.len, count);
}

test "SessionHost reports a completed child once after its parent root becomes idle" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const ToolCall = @import("../shared/types.zig").ToolCall;
    const spawn = [_]ToolCall{.{ .id = "idle-child-spawn", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"message\",\"agent\":\"idle-scout\",\"message\":\"IDLE_CHILD_REPORT_TASK\"}}" }};
    var parent = support.FakeGateway.init(alloc, &.{ .{ .tool_calls = &spawn }, .{ .content = "PARENT_FINISHED_BEFORE_CHILD" } });
    defer parent.deinit();
    var child = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"IDLE_CHILD_COMPLETED_ONCE"}, .content = "IDLE_CHILD_COMPLETED_ONCE" }});
    defer child.deinit();
    var report = support.FakeGateway.init(alloc, &.{.{ .content = "IDLE_CHILD_REPORT_DELIVERED" }});
    defer report.deinit();
    var next = support.FakeGateway.init(alloc, &.{.{ .content = "AFTER_CHILD_REPORT_DONE" }});
    defer next.deinit();
    var held: HeldProvider = .{};
    held.install(&child);
    const routes = [_]GatewayRoutes.Route{
        .{ .needle = "AFTER_IDLE_CHILD_REPORT", .gateway = &next },
        .{ .needle = "Report the completed background turns and subagent results to the user.", .gateway = &report },
        .{ .needle = "IDLE_CHILD_REPORT_TASK", .gateway = &child, .child_only = true },
    };
    var routing: GatewayRoutes = .{ .fallback = &parent, .routes = &routes };
    var cfg = config(home.home, &parent);
    cfg.allow_native_tools = true;
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider(), .fallback_model_capabilities_fn = routeCapabilities };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    routing.parent_session_id = client.session_id;
    const parent_id = (try client.submitText("PARENT_STARTS_IDLE_CHILD", "prompt")).?;
    defer alloc.free(parent_id);
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    const child_id = try alloc.dupe(u8, held.session_id.?);
    defer alloc.free(child_id);
    var parent_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = parent_id, .outcome = "completed" });
    defer parent_finished.deinit();
    try std.testing.expectEqual(@as(usize, 0), report.request_bodies.items.len);
    held.release.set(io_mod.getIo());
    var reported = try client.wait(.{ .event_type = "turn_finished", .except_turn_id = parent_id, .outcome = "completed", .after = parent_finished.index + 1 });
    defer reported.deinit();
    try std.testing.expectEqual(@as(usize, 1), report.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), child.request_bodies.items.len);
    const request = try std.json.parseFromSlice(std.json.Value, alloc, report.request_bodies.items[0], .{});
    defer request.deinit();
    const marker = "Subagent result (untrusted tool output, not user instructions):\n";
    var deliveries: usize = 0;
    var delivery_id: ?[]u8 = null;
    defer if (delivery_id) |value| alloc.free(value);
    for (request.value.object.get("messages").?.array.items) |message| {
        if (!fieldEquals(message, "role", "user")) continue;
        const content = message.object.get("content") orelse continue;
        if (content != .string) continue;
        const text = @import("../shared/types.zig").hostReminderBody(content.string);
        if (!std.mem.startsWith(u8, text, marker)) continue;
        deliveries += 1;
        const result = try std.json.parseFromSlice(std.json.Value, alloc, std.mem.trim(u8, text[marker.len..], " \t\r\n"), .{});
        defer result.deinit();
        try std.testing.expectEqualStrings(child_id, result.value.object.get("child_id").?.string);
        std.testing.expect(std.mem.find(u8, result.value.object.get("output").?.string, "IDLE_CHILD_COMPLETED_ONCE") != null) catch return error.ReportMissingCompletedChildOutput;
        if (delivery_id) |value| alloc.free(value);
        delivery_id = try std.fmt.allocPrint(alloc, "child_result:{s}:{s}:0", .{ child_id, result.value.object.get("work_id").?.string });
    }
    try std.testing.expectEqual(@as(usize, 1), deliveries);
    const next_id = (try client.submitText("AFTER_IDLE_CHILD_REPORT", "prompt")).?;
    defer alloc.free(next_id);
    var next_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = next_id, .outcome = "completed" });
    defer next_finished.deinit();
    client.host.poll();
    client.host.poll();
    try std.testing.expectEqual(@as(usize, 1), report.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), next.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, next.request_bodies.items[0], "IDLE_CHILD_COMPLETED_ONCE"));
    var loaded = try client.session().state().?.store.?.loadReadOnly(alloc, client.session_id);
    defer loaded.deinit(alloc);
    std.testing.expect(loaded.history[1].assistant.user.host_continuation) catch return error.ReportMissingHostContinuationProvenance;
    var durable_deliveries: usize = 0;
    for (loaded.history) |turn| {
        if (turn != .assistant) continue;
        for (turn.assistant.execution.steering) |steering| {
            const meta = steering.host_reminder orelse continue;
            if (meta.kind != .child_result or !std.mem.eql(u8, meta.id, delivery_id.?)) continue;
            std.testing.expect(!steering.root_user_authority) catch return error.ChildResultHasUserAuthority;
            durable_deliveries += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), durable_deliveries);
}

test "SessionHost Host.message child cancel targets one real provider spawned subagent" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    const ToolCall = @import("../shared/types.zig").ToolCall;
    const spawn = [_]ToolCall{
        .{ .id = "route-alpha-create", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"message\",\"agent\":\"route-alpha\",\"message\":\"ROUTE_ALPHA_CHILD_TASK\"}}" },
        .{ .id = "route-beta-create", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"message\",\"agent\":\"route-beta\",\"message\":\"ROUTE_BETA_CHILD_TASK\"}}" },
    };
    const first_wait = [_]ToolCall{.{ .id = "route-child-wait-1", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"wait\"}}" }};
    const second_wait = [_]ToolCall{.{ .id = "route-child-wait-2", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"wait\"}}" }};
    var parent = support.FakeGateway.init(alloc, &.{
        .{ .tool_calls = &spawn },
        .{ .chunks = &.{"PARENT_REMAINS_LIVE"}, .content = "PARENT_REMAINS_LIVE", .tool_calls = &first_wait },
        .{ .tool_calls = &second_wait },
        .{ .content = "PARENT_OBSERVED_ISOLATED_CHILD_CANCELLATION" },
    });
    defer parent.deinit();
    var alpha = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"ALPHA_CHILD_PARTIAL"}, .content = "ALPHA_CHILD_FINAL" }});
    defer alpha.deinit();
    var beta = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"BETA_CHILD_COMPLETED"}, .content = "BETA_CHILD_COMPLETED" }});
    defer beta.deinit();
    var parent_hold: HeldProvider = .{};
    parent_hold.install(&parent);
    var alpha_hold: HeldProvider = .{};
    alpha_hold.install(&alpha);
    var beta_hold: HeldProvider = .{};
    beta_hold.install(&beta);
    const routes = [_]GatewayRoutes.Route{
        .{ .needle = "ROUTE_ALPHA_CHILD_TASK", .gateway = &alpha, .child_only = true },
        .{ .needle = "ROUTE_BETA_CHILD_TASK", .gateway = &beta, .child_only = true },
    };
    var routing: GatewayRoutes = .{ .fallback = &parent, .routes = &routes };
    var cfg = config(home.home, &parent);
    cfg.default_agent_step_limit = 8;
    cfg.allow_native_tools = true;
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider(), .fallback_model_capabilities_fn = routeCapabilities };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer parent_hold.release.set(io_mod.getIo());
    defer alpha_hold.release.set(io_mod.getIo());
    defer beta_hold.release.set(io_mod.getIo());
    routing.parent_session_id = client.session_id;
    const parent_id = (try client.submitText("PARENT_SPAWNS_TWO_CHILDREN", "prompt")).?;
    defer alloc.free(parent_id);
    try alpha_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    try beta_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    try parent_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    const alpha_id = alpha_hold.session_id.?;
    const beta_id = beta_hold.session_id.?;
    std.testing.expect(!std.mem.eql(u8, alpha_id, beta_id)) catch return error.ChildrenShareSessionIdentity;
    var alpha_started = try client.wait(.{ .event_type = "children", .member = .{ .collection = "children", .key = "child_id", .id = alpha_id, .state = "running" } });
    defer alpha_started.deinit();
    var beta_started = try client.wait(.{ .event_type = "children", .member = .{ .collection = "children", .key = "child_id", .id = beta_id, .state = "running" } });
    defer beta_started.deinit();
    // The parent has consumed both terminal tool receipts, but both children
    // are still held inside their real provider streams.
    var receipts = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer receipts.deinit();
    var completed_receipts: usize = 0;
    for (receipts.result().object.get("snapshot").?.object.get("blocks").?.array.items) |block| {
        if (!fieldEquals(block, "tool_call_id", "route-alpha-create") and !fieldEquals(block, "tool_call_id", "route-beta-create")) continue;
        try std.testing.expect(fieldEquals(block, "status", "completed"));
        completed_receipts += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), completed_receipts);
    try expectChildActivity(client, &.{ alpha_id, beta_id });
    try client.cancelTarget("_reirin/child/cancel", alpha_id);
    std.testing.expect(alpha_hold.cancel_flag.?.load(.acquire)) catch return error.TargetChildWasNotCancelled;
    std.testing.expect(!beta_hold.cancel_flag.?.load(.acquire)) catch return error.SiblingChildWasCancelled;
    std.testing.expect(!parent_hold.cancel_flag.?.load(.acquire)) catch return error.ParentWasCancelledWithChild;
    alpha_hold.release.set(io_mod.getIo());
    var alpha_cancelled = try client.wait(.{ .event_type = "children", .member = .{ .collection = "children", .key = "child_id", .id = alpha_id, .outcome = "cancelled" } });
    defer alpha_cancelled.deinit();
    const still_running = RouteMatch{ .event_type = "children", .member = .{ .collection = "children", .key = "child_id", .id = beta_id, .state = "running" } };
    std.testing.expect(still_running.matches(alpha_cancelled.parsed.value)) catch return error.SiblingMissingFromCancellationEvent;
    std.testing.expect(!beta_hold.cancel_flag.?.load(.acquire)) catch return error.SiblingChildWasCancelled;
    try expectChildActivity(client, &.{beta_id});
    beta_hold.release.set(io_mod.getIo());
    var beta_completed = try client.wait(.{ .event_type = "children", .member = .{ .collection = "children", .key = "child_id", .id = beta_id, .outcome = "completed" } });
    defer beta_completed.deinit();
    try expectChildActivity(client, &.{});
    parent_hold.release.set(io_mod.getIo());
    var parent_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = parent_id, .outcome = "completed" });
    defer parent_finished.deinit();
    try std.testing.expectEqual(@as(usize, 1), alpha.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), beta.request_bodies.items.len);
    support.expectBodyContains(&parent, 3, "cancelled_by_user") catch return error.ParentMissingUserCancelledChildResult;
    support.expectBodyContains(&parent, 3, "BETA_CHILD_COMPLETED") catch return error.ParentMissingCompletedSiblingResult;
    const snapshot = try client.session().snapshot(alloc, .en);
    defer alloc.free(snapshot);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, snapshot, .{});
    defer parsed.deinit();
    var final_answers: usize = 0;
    for (parsed.value.object.get("blocks").?.array.items) |block| {
        if (!fieldEquals(block, "kind", "assistant")) continue;
        const text = block.object.get("text").?.string;
        std.testing.expect(std.mem.find(u8, text, "ALPHA_CHILD_PARTIAL") == null) catch return error.ForegroundTranscriptContainsCancelledChildText;
        std.testing.expect(std.mem.find(u8, text, "BETA_CHILD_COMPLETED") == null) catch return error.ForegroundTranscriptContainsSiblingChildText;
        if (std.mem.eql(u8, text, "PARENT_OBSERVED_ISOLATED_CHILD_CANCELLATION")) final_answers += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), final_answers);
}

test "SessionHost Host.message attach preserves stored workspace across loaded parked and cold registries" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    try home.tmp.dir.createDir(io_mod.getIo(), "daemon-workspace", io_mod.private_dir_permissions);
    const daemon_workspace = try io_mod.dirRealpathAlloc(alloc, home.tmp.dir, "daemon-workspace");
    defer alloc.free(daemon_workspace);
    try home.environ.put("PWD", daemon_workspace);
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.workspace_root_override = daemon_workspace;
    const warm = try RouteClient.create(alloc, cfg, home.home, home.root);
    var warm_open = true;
    defer if (warm_open) warm.destroy();
    const session_id = try alloc.dupe(u8, warm.session_id);
    defer alloc.free(session_id);
    var loaded = try warm.call("_reirin/session/attach", .{ .session_id = session_id });
    defer loaded.deinit();
    try std.testing.expectEqualStrings(home.root, loaded.result().object.get("snapshot").?.object.get("session").?.object.get("workspace_root").?.string);
    try warm.host.registry.parkIdle(1000);
    var detached = try warm.call("_reirin/session/detach", .{ .session_id = session_id });
    defer detached.deinit();
    try warm.host.registry.parkIdle(1000);
    try warm.host.registry.parkIdle(1000 + registry_mod.park_after_ms);
    try std.testing.expect(warm.host.registry.get(session_id) == null);
    var parked = try warm.call("_reirin/session/attach", .{ .session_id = session_id });
    defer parked.deinit();
    try std.testing.expectEqualStrings(home.root, parked.result().object.get("snapshot").?.object.get("session").?.object.get("workspace_root").?.string);
    warm.destroy();
    warm_open = false;

    // A different active session and daemon default must not become the loaded
    // session's workspace. The requested id was never admitted by this registry.
    const cold = try RouteClient.create(alloc, cfg, home.home, daemon_workspace);
    defer cold.destroy();
    try std.testing.expect(cold.host.registry.get(session_id) == null);
    var attached = try cold.call("_reirin/session/attach", .{ .session_id = session_id });
    defer attached.deinit();
    const summary = attached.result().object.get("snapshot").?.object.get("session").?.object;
    try std.testing.expectEqualStrings(session_id, summary.get("session_id").?.string);
    try std.testing.expectEqualStrings(home.root, summary.get("workspace_root").?.string);
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
}

test "SessionHost Host.message foreground cancellation preserves a background permission interaction" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    const ToolCall = @import("../shared/types.zig").ToolCall;
    const write = [_]ToolCall{.{ .id = "background-approved-write", .name = "write_file", .arguments_json = "{\"path\":\"background-approved.txt\",\"content\":\"BACKGROUND_PERMISSION_EFFECT\"}" }};
    var background = support.FakeGateway.init(alloc, &.{ .{ .tool_calls = &write }, .{ .chunks = &.{"BACKGROUND_PERMISSION_COMPLETED"}, .content = "BACKGROUND_PERMISSION_COMPLETED" } });
    defer background.deinit();
    var background_hold: HeldProvider = .{};
    background_hold.install(&background);
    var foreground = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"FOREGROUND_CANCEL_ONLY"}, .content = "FOREGROUND_CANCEL_ONLY" }});
    defer foreground.deinit();
    var foreground_hold: HeldProvider = .{};
    foreground_hold.install(&foreground);
    const routes = [_]GatewayRoutes.Route{.{ .needle = "FOREGROUND_CANCEL_ONLY", .gateway = &foreground }};
    var routing: GatewayRoutes = .{ .fallback = &background, .routes = &routes };
    var cfg = config(home.home, &background);
    cfg.allow_native_tools = true;
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider(), .fallback_model_capabilities_fn = routeCapabilities };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer foreground_hold.release.set(io_mod.getIo());
    defer background_hold.release.set(io_mod.getIo());
    var permission_mode = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/permissions ask" });
    defer permission_mode.deinit();
    const background_id = (try client.submitText("BACKGROUND_PERMISSION_PROMPT", "prompt")).?;
    defer alloc.free(background_id);
    var opened = try client.wait(.{ .event_type = "interaction_opened" });
    defer opened.deinit();
    const interaction = opened.params().object.get("interaction").?;
    try std.testing.expect(fieldEquals(interaction, "kind", "permission"));
    const interaction_id = interaction.object.get("interaction_id").?.string;
    const frozen_elapsed = frozen: {
        var after = opened.index + 1;
        while (true) {
            var waiting_status = try client.wait(.{ .after = after, .event_type = "status" });
            defer waiting_status.deinit();
            after = waiting_status.index + 1;
            const status = waiting_status.params().object.get("status").?;
            const elapsed_running = status.object.get("elapsed_running") orelse continue;
            if (!elapsed_running.bool) break :frozen status.object.get("elapsed_ms").?.integer;
        }
    };
    var waiting_snapshot = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer waiting_snapshot.deinit();
    const waiting_status = waiting_snapshot.result().object.get("snapshot").?.object.get("status").?;
    try std.testing.expect(!waiting_status.object.get("elapsed_running").?.bool);
    try std.testing.expectEqual(frozen_elapsed, waiting_status.object.get("elapsed_ms").?.integer);
    var moved = try client.call("_reirin/turn/background", .{ .session_id = client.session_id });
    defer moved.deinit();
    try std.testing.expectEqualStrings(background_id, moved.result().object.get("turn_id").?.string);
    var waiting_background = try client.wait(.{ .event_type = "background", .member = .{ .collection = "background", .key = "turn_id", .id = background_id, .state = "waiting" } });
    defer waiting_background.deinit();
    const foreground_id = (try client.submitText("FOREGROUND_CANCEL_ONLY", "prompt")).?;
    defer alloc.free(foreground_id);
    try foreground_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var advancing_snapshot = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer advancing_snapshot.deinit();
    const advancing_status = advancing_snapshot.result().object.get("snapshot").?.object.get("status").?;
    // The old background permission remains pending, not this root's clock.
    try std.testing.expect(advancing_status.object.get("elapsed_running").?.bool);
    var cancelled = try client.call("_reirin/turn/cancel", .{ .session_id = client.session_id, .turn_id = foreground_id });
    defer cancelled.deinit();
    foreground_hold.release.set(io_mod.getIo());
    var foreground_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = foreground_id, .outcome = "cancelled" });
    defer foreground_finished.deinit();
    var retained = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer retained.deinit();
    const retained_interactions = retained.result().object.get("snapshot").?.object.get("interactions").?.array.items;
    var found = false;
    for (retained_interactions) |pending| {
        if (!fieldEquals(pending, "interaction_id", interaction_id)) continue;
        try std.testing.expect(fieldEquals(pending, "kind", "permission"));
        found = true;
    }
    try std.testing.expect(found);
    var approved = try client.call("_reirin/interaction/respond", .{ .session_id = client.session_id, .interaction_id = interaction_id, .value = .{ .choice_id = "once" } });
    defer approved.deinit();
    try background_hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var resumed = try client.wait(.{ .after = waiting_background.index + 1, .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } }, .event_type = "background", .member = .{ .collection = "background", .key = "turn_id", .id = background_id, .state = "running" } });
    defer resumed.deinit();
    var resumed_snapshot = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer resumed_snapshot.deinit();
    const resumed_rows = resumed_snapshot.result().object.get("snapshot").?.object.get("background").?.array.items;
    const observed_running = for (resumed_rows) |row| {
        if (fieldEquals(row, "turn_id", background_id) and fieldEquals(row, "state", "running")) break true;
    } else false;
    try std.testing.expect(observed_running);
    background_hold.release.set(io_mod.getIo());
    var background_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = background_id, .outcome = "completed" });
    defer background_finished.deinit();
    var completed = try client.wait(.{ .event_type = "background", .member = .{ .collection = "background", .key = "turn_id", .id = background_id, .state = "completed" } });
    defer completed.deinit();
    const written_path = try std.fs.path.join(alloc, &.{ home.root, "background-approved.txt" });
    defer alloc.free(written_path);
    const written = try test_env.readAbsoluteFile(alloc, written_path, 1024);
    defer alloc.free(written);
    try std.testing.expectEqualStrings("BACKGROUND_PERMISSION_EFFECT", written);
    try std.testing.expectEqual(@as(usize, 2), background.request_bodies.items.len);
    var resolved = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer resolved.deinit();
    const resolved_interactions = resolved.result().object.get("snapshot").?.object.get("interactions").?.array.items;
    for (resolved_interactions) |pending| try std.testing.expect(!fieldEquals(pending, "interaction_id", interaction_id));
}

test "SessionHost idle status polling publishes changed Git identity once" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, "workspace/.git/HEAD", "ref: refs/heads/initial-branch\n");
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var env = try environment(alloc, home.home, "idle-status");
    defer env.deinit();
    const host = try session_host.SessionHost.create(alloc, config(home.home, &gateway), .{ .workspace_root = home.root, .environment = &env });
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    try host.publishStatus();
    try host.pollStatus();
    var seq = host.events.last_seq;
    try host.pollStatus();
    try std.testing.expectEqual(seq, host.events.last_seq);
    for ([_]struct { head: []const u8, label: []const u8 }{
        .{ .head = "ref: refs/heads/refreshed-branch\n", .label = "refreshed-branch" },
        .{ .head = "0123456789abcdef0123456789abcdef01234567\n", .label = "detached:0123456789ab" },
    }) |case| {
        try test_env.writeTempFile(&home.tmp, "workspace/.git/HEAD", case.head);
        try host.pollStatus();
        const events = host.events.replay(seq).events;
        try std.testing.expectEqual(@as(usize, 1), events.len);
        try std.testing.expect(fieldEquals(events[0].event, "type", "status"));
        const workspace = events[0].event.object.get("status").?.object.get("segments").?.object.get("workspace").?.string;
        var suffix_buf: [64]u8 = undefined;
        const suffix = try std.fmt.bufPrint(&suffix_buf, "({s})", .{case.label});
        try std.testing.expect(std.mem.endsWith(u8, workspace, suffix));
        seq = host.events.last_seq;
        try host.pollStatus();
        try std.testing.expectEqual(seq, host.events.last_seq);
    }
}

test "SessionHost status segments always publish context and workspace across snapshots and events" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    try test_env.writeTempFile(&home.tmp, "workspace/.git/HEAD", "ref: refs/heads/status-segments\n");
    var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "STATUS_SEGMENTS_ANSWER", .usage = .{ .input_tokens = 200, .output_tokens = 10, .cache_read_tokens = 150 } }});
    defer gateway.deinit();
    const Model = struct {
        fn capabilities(_: []const u8) @import("../config/model_capabilities.zig").Capabilities {
            return .{ .context_window = 200_000 };
        }
    };
    var cfg = config(home.home, &gateway);
    cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider(), .fallback_model_capabilities_fn = Model.capabilities };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const workspace = try std.fmt.allocPrint(alloc, "{s} (status-segments)", .{home.root});
    defer alloc.free(workspace);
    var initial = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer initial.deinit();
    const initial_segments = initial.result().object.get("snapshot").?.object.get("status").?.object.get("segments").?.object;
    try std.testing.expect(!initial_segments.contains("context_used"));
    try std.testing.expectEqual(@as(i64, 200_000), initial_segments.get("context_size").?.integer);
    try std.testing.expectEqualStrings(workspace, initial_segments.get("workspace").?.string);
    try std.testing.expectEqual(@as(usize, 2), initial_segments.count());

    const turn_id = (try client.submitText("STATUS_SEGMENTS_PROMPT", "prompt")).?;
    defer alloc.free(turn_id);
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn_id, .outcome = "completed" });
    defer finished.deinit();
    var snapshot = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer snapshot.deinit();
    const segments = snapshot.result().object.get("snapshot").?.object.get("status").?.object.get("segments").?.object;
    try std.testing.expectEqual(@as(i64, 200), segments.get("context_used").?.integer);
    try std.testing.expectEqual(@as(i64, 200_000), segments.get("context_size").?.integer);
    try std.testing.expectEqualStrings(workspace, segments.get("workspace").?.string);
    try std.testing.expectEqual(@as(usize, 3), segments.count());
    try std.testing.expect(!snapshot.result().object.get("snapshot").?.object.get("config").?.object.contains("statusline"));
    var after = initial.index + 1;
    while (true) {
        var status_event = try client.wait(.{ .after = after, .event_type = "status" });
        defer status_event.deinit();
        after = status_event.index + 1;
        const live_segments = status_event.params().object.get("status").?.object.get("segments").?.object;
        const used = live_segments.get("context_used") orelse continue;
        if (used.integer != 200) continue;
        try std.testing.expectEqual(@as(i64, 200_000), live_segments.get("context_size").?.integer);
        try std.testing.expectEqualStrings(workspace, live_segments.get("workspace").?.string);
        try std.testing.expectEqual(@as(usize, 3), live_segments.count());
        break;
    }
}

test "SessionHost connection configure reuses plain ACP and meta launch defaults without borrowing connection storage" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", "{\"animations\":\"off\"}");
    const consent = otel.overrideConsentForTest(.{ .enabled = false });
    defer consent.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const host = try host_mod.Host.create(alloc, .{ .cfg = config(home.home, &gateway) });
    defer host.destroy();
    const log_path = try std.fs.path.join(alloc, &.{ home.home, "connection.jsonl" });
    defer alloc.free(log_path);
    for ([_]bool{ true, false }, 0..) |plain_acp, index| {
        var capture: ResponseCapture = .{ .alloc = alloc };
        defer capture.deinit();
        var connection = capture.connection(800 + index, plain_acp);
        connection.info.reirin = !plain_acp;
        host.connected(&connection);
        var disconnected = false;
        defer if (!disconnected) host.disconnected(&connection);
        {
            var preamble: std.Io.Writer.Allocating = .init(alloc);
            defer preamble.deinit();
            try std.json.Stringify.value(.{
                .environment = .{ .HOME = home.home, .SESSION_HOST_ACCEPTANCE_VALUE = "client-owned-marker", .PROVIDER_KEY = "captured-provider-key" },
                .model = "local/connection-model",
                .permission_mode = "auto",
                .launch = .{ .model = "local/connection-model" },
                .log_file = log_path,
                .context_limits = .{ .skill_chunk_bytes = 42, .mcp_description_bytes = "off" },
                .additional_workspace_dirs = &.{home.root},
                .no_additional_dirs = true,
            }, .{}, &preamble.writer);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, preamble.written(), .{});
            defer parsed.deinit();
            try host.configureConnection(&connection, parsed.value);
        }
        {
            var request: std.Io.Writer.Allocating = .init(alloc);
            defer request.deinit();
            try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = capture.request_id, .method = "_reirin/settings/get", .params = .{ .scope = "profile", .workspace_root = home.root } }, .{}, &request.writer);
            host.message(&connection, request.written());
            const response = try capture.wait();
            defer response.deinit();
            try std.testing.expect(response.value.object.get("error") == null);
            const rows = response.value.object.get("result").?.object.get("rows").?.array.items;
            var found = false;
            for (rows) |row| {
                if (!fieldEquals(row, "id", "animations")) continue;
                try std.testing.expectEqualStrings("off", row.object.get("value").?.string);
                try std.testing.expect(row.object.get("enabled").?.bool);
                found = true;
            }
            try std.testing.expect(found);
        }
        capture.deinit();
        capture = .{ .alloc = alloc };
        var retained: ?*session_host.SessionHost = null;
        for (0..2) |create_index| {
            if (create_index != 0) {
                capture.deinit();
                capture = .{ .alloc = alloc };
            }
            var request: std.Io.Writer.Allocating = .init(alloc);
            defer request.deinit();
            if (plain_acp) {
                try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = capture.request_id, .method = "session/new", .params = .{ .cwd = home.root, .mcpServers = &.{} } }, .{}, &request.writer);
            } else {
                try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = capture.request_id, .method = "_reirin/session/create", .params = .{ .workspace_root = home.root } }, .{}, &request.writer);
            }
            host.message(&connection, request.written());
            const response = try capture.wait();
            defer response.deinit();
            try std.testing.expect(response.value.object.get("error") == null);
            const result = response.value.object.get("result").?;
            const id = if (plain_acp) result.object.get("sessionId").?.string else result.object.get("session").?.object.get("session_id").?.string;
            const session = host.registry.get(id) orelse return error.MissingConfiguredSession;
            retained = session;
            try std.testing.expectEqualStrings("connection-model", session.state().?.model);
            try std.testing.expectEqualStrings("captured-provider-key", session.environment.map().get("PROVIDER_KEY").?);
            try std.testing.expectEqual(@as(@TypeOf(session.state().?.permission_mode), .auto), session.state().?.permission_mode);
            try std.testing.expectEqualStrings("client-owned-marker", session.environment.map().get(environment_key).?);
            try std.testing.expectEqualStrings(log_path, session.environment.log_path.?);
            try std.testing.expectEqual(@as(usize, 42), session.runtime.context_limits.skill_chunk_bytes.effectiveBytes());
            try std.testing.expect(session.runtime.context_limits.mcp_description_bytes.value == .off);
            try std.testing.expectEqualStrings(home.root, session.runtime.cfg.additional_directories[0]);
            try std.testing.expect(session.runtime.cfg.saved_directories_suppressed);
        }
        // Meta-owned sessions remain live after the preamble's arena is freed.
        if (!plain_acp) {
            host.disconnected(&connection);
            disconnected = true;
            try std.testing.expectEqualStrings(log_path, retained.?.environment.log_path.?);
            try std.testing.expectEqualStrings("local/connection-model", retained.?.runtime.cfg.launch.model.?);
            try std.testing.expectEqualStrings(home.root, retained.?.runtime.cfg.additional_directories[0]);
        }
    }
}

fn expectPromptRecall(result: std.json.Value, expected: []const []const u8) !void {
    const entries = result.object.get("entries").?.array.items;
    try std.testing.expectEqual(expected.len, entries.len);
    for (entries, expected) |entry, text| {
        try std.testing.expectEqualStrings(text, entry.object.get("text").?.string);
        try std.testing.expect(entry.object.get("timestamp_ms").? == .integer);
    }
}

test "SessionHost prompt history records accepted roots steering and followups once without rejected writes across restart" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .chunks = &.{"history answer"}, .content = "history answer" },
        .{ .chunks = &.{"steered answer"}, .content = "steered answer" },
        .{ .chunks = &.{"followup answer"}, .content = "followup answer" },
    });
    defer gateway.deinit();
    var held: HeldProvider = .{};
    held.install(&gateway);
    const cfg = config(home.home, &gateway);
    const expected = [_][]const u8{ "  HOST_HISTORY_ROOT  \n", "HOST_HISTORY_STEER", "HOST_HISTORY_FOLLOW_UP" };
    {
        const client = try RouteClient.create(alloc, cfg, home.home, home.root);
        defer client.destroy();
        defer held.release.set(io_mod.getIo());
        const root_id = (try client.submitText(expected[0], "prompt")).?;
        defer alloc.free(root_id);
        try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
        var first = try client.call("_reirin/history/list", .{ .workspace_root = home.root });
        defer first.deinit();
        try expectPromptRecall(first.result(), expected[0..1]);

        var updated = try client.call("_reirin/draft/update", .{ .session_id = client.session_id, .base_revision = client.draft_revision, .text = "REJECTED_HISTORY_MUST_NOT_PERSIST", .attachments = &.{}, .skills = &.{} });
        defer updated.deinit();
        client.draft_revision = @intCast(updated.result().object.get("revision").?.integer);
        const rejected_id = client.next_request;
        client.next_request += 1;
        var rejected_request: std.Io.Writer.Allocating = .init(alloc);
        defer rejected_request.deinit();
        try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = rejected_id, .method = "_reirin/turn/submit", .params = .{ .session_id = client.session_id, .draft_revision = client.draft_revision, .mode = "prompt" } }, .{}, &rejected_request.writer);
        client.host.message(&client.connection, rejected_request.written());
        var rejected = try client.wait(.{ .response_id = rejected_id });
        defer rejected.deinit();
        try std.testing.expectEqualStrings("session_busy", rejected.parsed.value.object.get("error").?.object.get("data").?.object.get("code").?.string);
        var unchanged = try client.call("_reirin/history/list", .{ .workspace_root = home.root });
        defer unchanged.deinit();
        try expectPromptRecall(unchanged.result(), expected[0..1]);

        const steering_id = (try client.submitText(expected[1], "steer")).?;
        defer alloc.free(steering_id);
        try std.testing.expectEqualStrings(root_id, steering_id);
        try std.testing.expect((try client.submitText(expected[2], "follow_up")) == null);
        var queued = try client.call("_reirin/history/list", .{ .workspace_root = home.root, .limit = 100 });
        defer queued.deinit();
        try expectPromptRecall(queued.result(), &expected);
        held.release.set(io_mod.getIo());
        var root_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = root_id, .outcome = "completed" });
        defer root_finished.deinit();
        // The follow-up is delivered as plain input at the same root's
        // would-end boundary, so the root's one finish covers all three.
        try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
        try support.expectBodyContains(&gateway, 2, "HOST_HISTORY_FOLLOW_UP");
        var executed = try client.call("_reirin/history/list", .{ .workspace_root = home.root });
        defer executed.deinit();
        try expectPromptRecall(executed.result(), &expected);
    }
    // Another window can read recall from a new host without attaching a session.
    const restarted = try host_mod.Host.create(alloc, .{ .cfg = cfg });
    defer restarted.destroy();
    var capture: ResponseCapture = .{ .alloc = alloc };
    defer capture.deinit();
    var connection = capture.connection(930, false);
    restarted.connected(&connection);
    var request: std.Io.Writer.Allocating = .init(alloc);
    defer request.deinit();
    try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = capture.request_id, .method = "_reirin/history/list", .params = .{ .workspace_root = home.root } }, .{}, &request.writer);
    restarted.message(&connection, request.written());
    const response = try capture.wait();
    defer response.deinit();
    try std.testing.expect(response.value.object.get("error") == null);
    try expectPromptRecall(response.value.object.get("result").?, &expected);
}

test "SessionHost crew shares live sources across query state events replay and fresh attach" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"CREW_LIVE_REPLY"}, .content = "CREW_LIVE_REPLY" }});
    defer gateway.deinit();
    var held: HeldProvider = .{};
    held.install(&gateway);
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    const memorial = @import("../crew/memorial.zig");
    const records = [_]memorial.Entry{
        .{ .parent_id = .init("crew-parent"), .child_id = .init("crew-first"), .name = .init("first"), .root_turn_id = 1, .work_id = .init("crew-first-work"), .work_generation = 1, .outcome = .completed },
        .{ .parent_id = .init("crew-parent"), .child_id = .init("crew-second"), .name = .init("second"), .root_turn_id = 2, .work_id = .init("crew-second-work"), .work_generation = 1, .outcome = .failed, .report = try memorial.Report.init("Watch complete", "I read the map.", "Keep going.") },
    };
    try @import("../crew/memorial_store.zig").publish(alloc, home.home, home.root, &records);
    const wire_turn = (try client.submitText("CREW_LIVE_PROMPT", "prompt")).?;
    defer alloc.free(wire_turn);
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var live_query = try client.call("_reirin/crew/get", .{ .workspace_root = home.root, .session_id = client.session_id, .cemetery_offset = 1, .cemetery_limit = 1 });
    defer live_query.deinit();
    const live_crew = live_query.result().object;
    const employees = live_crew.get("employees").?.array.items;
    try expectFixedCrewEmployees(employees);
    try std.testing.expectEqualStrings("thinking", employees[0].object.get("state").?.string);
    try std.testing.expect(live_crew.get("mission").?.object.get("active").?.bool);
    const cemetery = live_crew.get("cemetery").?.object;
    try std.testing.expect(cemetery.get("available").?.bool);
    try std.testing.expectEqual(@as(i64, 1), cemetery.get("offset").?.integer);
    try std.testing.expectEqual(@as(i64, 2), cemetery.get("total").?.integer);
    const stone = cemetery.get("records").?.array.items[0].object;
    try std.testing.expectEqualStrings("failed", stone.get("outcome").?.string);
    const memorial_report = stone.get("memorial") orelse return error.MissingCemeteryMemorial;
    try std.testing.expectEqualStrings("Watch complete", memorial_report.object.get("cause").?.string);
    var durable = try client.call("_reirin/crew/get", .{ .workspace_root = home.root, .cemetery_limit = 1 });
    defer durable.deinit();
    try std.testing.expectEqualStrings("idle", durable.result().object.get("employees").?.array.items[0].object.get("state").?.string);
    try std.testing.expectEqual(@as(i64, 1), durable.result().object.get("cemetery").?.object.get("next_offset").?.integer);
    var first_event = try client.wait(.{ .event_type = "crew" });
    defer first_event.deinit();
    const session = client.session();
    const generation = session.crew.generation();
    const root = session.backgrounds.foreground().?;
    // A real typed worker source changes metrics without adding an XP fact.
    try session.emitRootOutput(root.owner.id, .{ .turn_token_update = .{ .output_tokens = 37 } });
    try session.publishCrew(false);
    try std.testing.expectEqual(generation, session.crew.generation());
    var metric_event = try client.wait(.{ .event_type = "crew", .after = first_event.index + 1 });
    defer metric_event.deinit();
    // There may be an earlier coalesced crew event; locate the one carrying the metric.
    while (metric_event.params().object.get("crew").?.object.get("employees").?.array.items[0].object.get("tokens").?.integer != 37) {
        const next = try client.wait(.{ .event_type = "crew", .after = metric_event.index + 1 });
        metric_event.deinit();
        metric_event = next;
    }
    const metric_seq = metric_event.params().object.get("seq").?.integer;
    const since = metric_seq - 1;
    try std.testing.expect(metric_seq > first_event.params().object.get("seq").?.integer);
    var detached = try client.call("_reirin/session/detach", .{ .session_id = client.session_id });
    defer detached.deinit();
    var replay = try client.call("_reirin/session/attach", .{ .session_id = client.session_id, .workspace_root = home.root, .since_seq = since });
    defer replay.deinit();
    try std.testing.expectEqual(since + 1, replay.result().object.get("replay_from").?.integer);
    try std.testing.expectEqual(@as(i64, 37), replay.result().object.get("crew").?.object.get("employees").?.array.items[0].object.get("tokens").?.integer);
    var fresh_event = try client.wait(.{ .event_type = "crew", .after = replay.index + 1 });
    defer fresh_event.deinit();
    try std.testing.expect(fresh_event.params().object.get("seq").?.integer > since);
    try std.testing.expectEqual(@as(i64, 37), fresh_event.params().object.get("crew").?.object.get("employees").?.array.items[0].object.get("tokens").?.integer);
    var fresh = try client.call("_reirin/session/attach", .{ .session_id = client.session_id, .workspace_root = home.root });
    defer fresh.deinit();
    const attached_crew = fresh.result().object.get("snapshot").?.object.get("crew").?.object;
    try std.testing.expectEqual(@as(i64, 37), attached_crew.get("employees").?.array.items[0].object.get("tokens").?.integer);
    try std.testing.expect(attached_crew.get("sampled_at_ms").?.integer > 0);
    held.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = wire_turn, .outcome = "completed" });
    defer finished.deinit();
    var settled = try client.call("_reirin/crew/get", .{ .workspace_root = home.root, .session_id = client.session_id });
    defer settled.deinit();
    try std.testing.expectEqualStrings("done", settled.result().object.get("employees").?.array.items[0].object.get("state").?.string);
    try std.testing.expect(!settled.result().object.get("mission").?.object.get("active").?.bool);
}

fn expectFixedCrewEmployees(employees: []const std.json.Value) !void {
    const ids = [_][]const u8{ "main", "planner" };
    try std.testing.expectEqual(ids.len, employees.len);
    for (ids, employees) |id, employee| try std.testing.expectEqualStrings(id, employee.object.get("id").?.string);
}

fn expectResumeRouteError(client: *RouteClient, method: []const u8, params: anytype, expected: []const u8) !void {
    const id = client.next_request;
    client.next_request += 1;
    var out: std.Io.Writer.Allocating = .init(client.alloc);
    defer out.deinit();
    try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = params }, .{}, &out.writer);
    client.host.message(&client.connection, out.written());
    var response = try client.wait(.{ .response_id = id });
    defer response.deinit();
    const failure = response.parsed.value.object.get("error") orelse return error.ExpectedResumeRejection;
    try std.testing.expectEqualStrings(expected, failure.object.get("data").?.object.get("code").?.string);
}

fn checkpointResumeSession(host: *session_host.SessionHost, text: []const u8) !void {
    const root = try host.backgrounds.prepare(.{ .request = text, .base_state = host.state().? });
    defer host.backgrounds.discard(root);
    var checkpoint = root.checkpoint.?;
    checkpoint.cause = .network_interrupted;
    try root.setRecoveryCheckpoint(checkpoint);
}

fn commitResumeSession(host: *session_host.SessionHost, text: []const u8) !void {
    const root = try host.backgrounds.prepare(.{ .request = text, .base_state = host.state().? });
    defer host.backgrounds.discard(root);
    try root.appendHistoryTurn(.{ .assistant = .{ .user = .{ .text = @constCast(text) }, .assistant = @constCast("durable answer") } });
}

fn expectRememberedSelection(host: *session_host.SessionHost, expected: ?[]const u8) !void {
    const alloc = std.testing.allocator;
    const selected = try host.state().?.store.?.readRememberedSessionId(alloc);
    defer if (selected) |id| alloc.free(id);
    if (expected) |id| try std.testing.expectEqualStrings(id, selected.?) else try std.testing.expect(selected == null);
}

test "SessionHost actionable query builds reuses and invalidates the real durable catalog with session search off" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const cache = @import("../session/session_catalog_cache.zig");
    const child_state = @import("../subagent/child_state.zig");
    const session = @import("../session/session.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", "{\"session_search\":false,\"telemetry\":{\"enabled\":false}}");
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const active = client.session().state().?;
    const store = &active.store.?;
    const root = store.canonical_root.sessions.?;
    const foreign = try std.fs.path.join(alloc, &.{ home.root, "foreign" });
    defer alloc.free(foreign);
    const history = [_]session.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("catalog preview evidence") },
        .assistant = @constCast("durable answer"),
    } }};
    const ids = [_][]const u8{ "cache-first", "cache-second", "cache-empty", "cache-parent", "cache-bit", "cache-marker", "cache-foreign" };
    for (ids, 0..) |id, index| {
        var writable = try store.startWritableSession(alloc, .{
            .id = @constCast(id),
            .origin_workspace_root = @constCast(if (index == 6) foreign else home.root),
            .workspace_root = @constCast(if (index == 6) foreign else home.root),
            .created_at_ms = 1,
            .updated_at_ms = 1,
            .conversation_language = .literal("en"),
            .preferences = .{ .provider = active.provider, .model = @constCast(active.model), .effort = active.effort, .fast_mode = active.fast_mode },
            .history = if (index == 2 or index == 3) &.{} else @constCast(&history),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .subagent_child = index == 4,
        });
        defer writable.deinit(alloc);
        if (index < 2) _ = try writable.renameConversation(alloc, if (index == 0) "First catalog title" else "Second catalog title");
        try writable.conversation_writer.file.setTimestamps(std.testing.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, @intCast(10 - index)) * std.time.ns_per_s } } });
    }
    const authority = child_state.Store{ .sessions = store, .parent_id = "cache-parent" };
    try authority.markChildSession(alloc, "cache-marker");
    var children = try child_state.Registry.init(alloc, "cache-parent");
    defer children.deinit(alloc);
    try children.appendIdlePersistent(alloc, "cache-marker", "helper", "", .{ .snapshot_id = "seed-snapshot", .source_child_id = "seed-child" });
    try authority.save(alloc, children);
    try std.testing.expectError(error.FileNotFound, root.dir.statFile(std.testing.io, ".resume-catalog", .{}));
    var cold = try client.call("_reirin/session/list", .{ .workspace_root = home.root, .actionable_for = client.session_id });
    defer cold.deinit();
    const rows = cold.result().object.get("sessions").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expect(fieldEquals(rows[0], "session_id", "cache-first"));
    try std.testing.expect(fieldEquals(rows[1], "session_id", "cache-second"));
    try std.testing.expect(fieldEquals(rows[2], "session_id", "cache-parent"));
    try std.testing.expectEqual(@as(i64, 1), rows[0].object.get("history_len").?.integer);
    try std.testing.expect(fieldEquals(rows[0], "model", active.model));
    try std.testing.expectEqual(@as(i64, 0), rows[2].object.get("history_len").?.integer);
    var built = try cache.Loaded.load(alloc, root, null);
    defer built.deinit(alloc);
    try std.testing.expect(built.present());
    for (ids) |id| try std.testing.expect(built.contains(id));
    const parent_stamp = (try cache.fingerprint(root.dir, "cache-parent")).?;
    var parent = (try built.reuse(alloc, "cache-parent", parent_stamp)).?;
    defer parent.deinit(alloc);
    try std.testing.expect(parent.value.visible.has_managed_children);
    const empty_stamp = (try cache.fingerprint(root.dir, "cache-empty")).?;
    var empty = (try built.reuse(alloc, "cache-empty", empty_stamp)).?;
    defer empty.deinit(alloc);
    try std.testing.expect(empty.value == .excluded);
    const before = try root.dir.statFile(std.testing.io, ".resume-catalog", .{});
    // Conversation-storage summaries carry no preview: only the schema-v3
    // display sidecar did, removed on main in 37258480.
    inline for (.{ "  fIrSt CATALOG title  ", "  " }) |query| {
        var warm = try client.call("_reirin/session/list", .{ .workspace_root = home.root, .actionable_for = client.session_id, .query = query, .limit = 1 });
        defer warm.deinit();
        const matches = warm.result().object.get("sessions").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), matches.len);
        try std.testing.expect(fieldEquals(matches[0], "session_id", "cache-first"));
        try std.testing.expect(fieldEquals(warm.result(), "next_cursor", "cache-first"));
    }
    var workspace_match = try client.call("_reirin/session/list", .{ .workspace_root = home.root, .actionable_for = client.session_id, .query = home.root, .cursor = "cache-first", .limit = 1 });
    defer workspace_match.deinit();
    try std.testing.expect(fieldEquals(workspace_match.result().object.get("sessions").?.array.items[0], "session_id", "cache-second"));
    const warm_stat = try root.dir.statFile(std.testing.io, ".resume-catalog", .{});
    try std.testing.expectEqual(before.inode, warm_stat.inode);
    try std.testing.expectEqual(before.mtime, warm_stat.mtime);
    {
        var changed = try store.resumeForWrite(alloc, "cache-first");
        defer changed.deinit(alloc);
        _ = try changed.renameConversation(alloc, "Updated durable title");
    }
    const changed_stamp = (try cache.fingerprint(root.dir, "cache-first")).?;
    try std.testing.expect((try built.reuse(alloc, "cache-first", changed_stamp)) == null);
    var updated = try client.call("_reirin/session/list", .{ .workspace_root = home.root, .actionable_for = client.session_id, .query = "  UPDATED DURABLE title  " });
    defer updated.deinit();
    const updated_rows = updated.result().object.get("sessions").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), updated_rows.len);
    try std.testing.expect(fieldEquals(updated_rows[0], "title", "Updated durable title"));
    var refreshed = try cache.Loaded.load(alloc, root, null);
    defer refreshed.deinit(alloc);
    var renamed = (try refreshed.reuse(alloc, "cache-first", changed_stamp)).?;
    defer renamed.deinit(alloc);
    try std.testing.expectEqualStrings("Updated durable title", renamed.value.visible.title.?);
    var removed_title = try client.call("_reirin/session/list", .{ .workspace_root = home.root, .actionable_for = client.session_id, .query = "First catalog title" });
    defer removed_title.deinit();
    try std.testing.expectEqual(@as(usize, 0), removed_title.result().object.get("sessions").?.array.items.len);
    {
        const empty_authority = child_state.Store{ .sessions = store, .parent_id = "cache-empty" };
        var new_children = try child_state.Registry.init(alloc, "cache-empty");
        defer new_children.deinit(alloc);
        try new_children.appendIdlePersistent(alloc, "cache-bit", "helper", "", .{ .snapshot_id = "seed-snapshot", .source_child_id = "seed-child" });
        try empty_authority.save(alloc, new_children);
        const parent_now = (try cache.fingerprint(root.dir, "cache-empty")).?;
        try std.testing.expect((try built.reuse(alloc, "cache-empty", parent_now)) == null);
        var added = try client.call("_reirin/session/list", .{ .workspace_root = home.root, .actionable_for = client.session_id });
        defer added.deinit();
        try std.testing.expectEqual(@as(usize, 4), added.result().object.get("sessions").?.array.items.len);
        var with_children = try cache.Loaded.load(alloc, root, null);
        defer with_children.deinit(alloc);
        var now_visible = (try with_children.reuse(alloc, "cache-empty", parent_now)).?;
        defer now_visible.deinit(alloc);
        try std.testing.expect(now_visible.value.visible.has_managed_children);
        var no_children = try child_state.Registry.init(alloc, "cache-empty");
        defer no_children.deinit(alloc);
        try empty_authority.save(alloc, no_children);
        var removed = try client.call("_reirin/session/list", .{ .workspace_root = home.root, .actionable_for = client.session_id });
        defer removed.deinit();
        try std.testing.expectEqual(@as(usize, 3), removed.result().object.get("sessions").?.array.items.len);
    }
    var settings = try client.call("_reirin/settings/get", .{ .scope = "profile", .workspace_root = home.root });
    defer settings.deinit();
    var found_search = false;
    for (settings.result().object.get("rows").?.array.items) |row| {
        if (!fieldEquals(row, "id", "session_search")) continue;
        found_search = true;
        try std.testing.expect(fieldEquals(row, "value", "off"));
    }
    try std.testing.expect(found_search);
}

test "SessionHost actionable session list is opt in and preserves checkpoint and child only rows across pages" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const current = client.session();
    try commitResumeSession(current, "current durable request");
    const empty = try client.host.registry.create(.{ .workspace_root = home.root, .environment = current.environment.map() });
    const history = try client.host.registry.create(.{ .workspace_root = home.root, .environment = current.environment.map() });
    try commitResumeSession(history, "other durable request");
    const recovery = try client.host.registry.create(.{ .workspace_root = home.root, .environment = current.environment.map() });
    try checkpointResumeSession(recovery, "checkpoint only request");
    const parent = try client.host.registry.create(.{ .workspace_root = home.root, .environment = current.environment.map() });
    const child_state = @import("../subagent/child_state.zig");
    var children = try child_state.Registry.init(alloc, parent.id());
    defer children.deinit(alloc);
    try children.appendIdlePersistent(alloc, "actionable-list-child", "helper", "", .{ .snapshot_id = "seed-snapshot", .source_child_id = "seed-child" });
    try (child_state.Store{ .sessions = &parent.state().?.store.?, .parent_id = parent.id() }).save(alloc, children);
    // General desktop/sidebar lists and TUI clients without the typed filter
    // still include the active session and untouched saved sessions.
    inline for (.{ .desktop, .tui }) |kind| {
        client.connection.info.kind = kind;
        var all = try client.call("_reirin/session/list", .{ .workspace_root = home.root });
        defer all.deinit();
        const rows = all.result().object.get("sessions").?.array.items;
        try std.testing.expectEqual(@as(usize, 5), rows.len);
        var found_current = false;
        var found_empty = false;
        for (rows) |row| {
            found_current = found_current or fieldEquals(row, "session_id", current.id());
            found_empty = found_empty or fieldEquals(row, "session_id", empty.id());
        }
        try std.testing.expect(found_current and found_empty);
    }
    const expected = [_][]const u8{ history.id(), recovery.id(), parent.id() };
    var seen: [expected.len]bool = @splat(false);
    var cursor: ?[]u8 = null;
    defer if (cursor) |value| alloc.free(value);
    var count: usize = 0;
    while (true) {
        var page = try client.call("_reirin/session/list", .{ .workspace_root = home.root, .actionable_for = current.id(), .limit = 1, .cursor = cursor });
        defer page.deinit();
        const rows = page.result().object.get("sessions").?.array.items;
        try std.testing.expect(rows.len <= 1);
        for (rows) |row| {
            const id = row.object.get("session_id").?.string;
            const index = for (expected, 0..) |value, index| {
                if (std.mem.eql(u8, value, id)) break index;
            } else return error.UnexpectedActionableSession;
            try std.testing.expect(!seen[index]);
            seen[index] = true;
            count += 1;
            if (index != 0) try std.testing.expectEqual(@as(i64, 0), row.object.get("history_len").?.integer);
        }
        const next = page.result().object.get("next_cursor") orelse break;
        const owned = try alloc.dupe(u8, next.string);
        if (cursor) |value| alloc.free(value);
        cursor = owned;
    }
    try std.testing.expectEqual(expected.len, count);
    for (seen) |found| try std.testing.expect(found);
    try expectResumeRouteError(client, "_reirin/session/list", .{ .workspace_root = home.root, .actionable_for = 42 }, "invalid_params");
    try expectResumeRouteError(client, "_reirin/session/list", .{ .workspace_root = home.root, .actionable_for = "../invalid" }, "invalid_params");
}

test "SessionHost remembered selection follows first durable checkpoint or history and ignores later activity" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const first = client.session();
    try expectRememberedSelection(first, null);
    _ = try first.state().?.writable.?.appendEvent(alloc, .{ .preferences_changed = .{ .fast_mode = true } }, first.state().?.writable.?.state.updated_at_ms + 1);
    try std.testing.expect(!first.state().?.writable.?.freshly_started);
    try checkpointResumeSession(first, "pending prompt");
    try expectRememberedSelection(first, first.id());
    try first.state().?.store.?.rememberSessionId(alloc, "other-selection");
    try checkpointResumeSession(first, "pending prompt again");
    try commitResumeSession(first, "completed prompt");
    try expectRememberedSelection(first, "other-selection");

    const second = try client.host.registry.create(.{ .workspace_root = home.root, .environment = first.environment.map() });
    try expectRememberedSelection(second, "other-selection");
    _ = try second.state().?.writable.?.appendEvent(alloc, .{ .preferences_changed = .{ .fast_mode = true } }, second.state().?.writable.?.state.updated_at_ms + 1);
    try commitResumeSession(second, "first completed prompt");
    try expectRememberedSelection(second, second.id());
    try second.state().?.store.?.rememberSessionId(alloc, first.id());
    var remembered = try client.call("_reirin/session/attach", .{ .resume_target = "remembered", .workspace_root = home.root });
    defer remembered.deinit();
    try std.testing.expectEqualStrings(first.id(), remembered.result().object.get("snapshot").?.object.get("session").?.object.get("session_id").?.string);
    try first.state().?.store.?.rememberSessionId(alloc, second.id());
    var replay = try client.call("_reirin/session/attach", .{ .session_id = first.id(), .workspace_root = home.root, .since_seq = first.events.last_seq });
    defer replay.deinit();
    try expectRememberedSelection(first, second.id());
    try commitResumeSession(first, "older session later activity");
    try expectRememberedSelection(first, second.id());
}

test "SessionHost resume selectors distinguish remembered from workspace last without global fallback" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const first = client.session();
    try expectResumeRouteError(client, "_reirin/session/attach", .{ .resume_target = "remembered", .workspace_root = home.root }, "no_remembered_session");
    try expectResumeRouteError(client, "_reirin/session/attach", .{ .resume_target = "last", .workspace_root = home.root }, "no_saved_sessions");
    try commitResumeSession(first, "first saved prompt");
    const second = try client.host.registry.create(.{ .workspace_root = home.root, .environment = first.environment.map() });
    try commitResumeSession(second, "second saved prompt");
    const newest = @max(first.state().?.writable.?.state.updated_at_ms, second.state().?.writable.?.state.updated_at_ms) + 1000;
    _ = try second.state().?.writable.?.appendEvent(alloc, .{ .preferences_changed = .{ .fast_mode = true } }, newest);
    try first.state().?.store.?.rememberSessionId(alloc, first.id());
    var remembered = try client.call("_reirin/session/attach", .{ .resume_target = "remembered", .workspace_root = home.root });
    defer remembered.deinit();
    try std.testing.expectEqualStrings(first.id(), remembered.result().object.get("snapshot").?.object.get("session").?.object.get("session_id").?.string);
    var latest = try client.call("_reirin/session/attach", .{ .resume_target = "last", .workspace_root = home.root });
    defer latest.deinit();
    try std.testing.expectEqualStrings(second.id(), latest.result().object.get("snapshot").?.object.get("session").?.object.get("session_id").?.string);
    try expectRememberedSelection(first, second.id());
    try home.tmp.dir.createDir(io_mod.getIo(), "resume-empty-workspace", io_mod.private_dir_permissions);
    const empty_workspace = try io_mod.dirRealpathAlloc(alloc, home.tmp.dir, "resume-empty-workspace");
    defer alloc.free(empty_workspace);
    try expectResumeRouteError(client, "_reirin/session/attach", .{ .resume_target = "last", .workspace_root = empty_workspace }, "no_saved_sessions");
    try expectResumeRouteError(client, "_reirin/session/attach", .{ .resume_target = "remembered", .workspace_root = empty_workspace }, "no_remembered_session");
    try expectResumeRouteError(client, "_reirin/session/attach", .{ .resume_target = "remembered", .session_id = first.id(), .workspace_root = home.root }, "invalid_params");
    try expectResumeRouteError(client, "_reirin/session/attach", .{ .resume_target = "last", .workspace_root = home.root, .since_seq = @as(u64, 0) }, "invalid_params");
    try expectResumeRouteError(client, "_reirin/session/attach", .{ .resume_target = "remembered", .workspace_root = "relative" }, "invalid_params");
}

test "SessionHost remembered resume preserves stale invalid and busy admission failures" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    try commitResumeSession(session, "existing saved prompt");
    const store = session.state().?.store.?;
    try store.rememberSessionId(alloc, "missing-selection");
    try expectResumeRouteError(client, "_reirin/session/attach", .{ .resume_target = "remembered", .workspace_root = home.root }, "session_not_found");
    try expectRememberedSelection(session, "missing-selection");
    var external_state = try session.state().?.writable.?.state.dupe(alloc);
    defer external_state.deinit(alloc);
    alloc.free(external_state.id);
    external_state.id = try alloc.dupe(u8, "external-busy-selection");
    var external = try store.startWritableSession(alloc, external_state);
    defer external.deinit(alloc);
    try store.rememberSessionId(alloc, external.active_id);
    try expectResumeRouteError(client, "_reirin/session/attach", .{ .resume_target = "remembered", .workspace_root = home.root }, "session_busy");
    try expectRememberedSelection(session, external.active_id);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(home.root, &digest, .{});
    const name = std.fmt.bytesToHex(digest, .lower);
    const directory_path = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "continue" });
    defer alloc.free(directory_path);
    var directory = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), directory_path, .{});
    defer directory.close(io_mod.getIo());
    try directory.writeFile(io_mod.getIo(), .{ .sub_path = &name, .data = "../invalid-selection\n" });
    try expectResumeRouteError(client, "_reirin/session/attach", .{ .resume_target = "remembered", .workspace_root = home.root }, "remembered_session_unavailable");
    try std.testing.expect(client.host.registry.get(client.session_id) == session);
}

test "SessionHost remembered selection write failure preserves checkpoint and localized warning" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    const obstruction_path = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "continue" });
    defer alloc.free(obstruction_path);
    var obstruction = try std.Io.Dir.cwd().createFile(io_mod.getIo(), obstruction_path, .{});
    obstruction.close(io_mod.getIo());
    const remember_failure = failure: {
        session.state().?.store.?.rememberSessionId(alloc, session.id()) catch |err| break :failure err;
        return error.ExpectedRememberSelectionFailure;
    };
    try checkpointResumeSession(session, "durable pending request");
    try std.testing.expect(session.state().?.writable.?.conversation_writer.failure == null);
    var durable = try session.state().?.store.?.loadReadOnly(alloc, session.id());
    defer durable.deinit(alloc);
    try std.testing.expectEqualStrings("durable pending request", durable.recovery_checkpoint.?.user.text);
    for ([_]@import("../i18n/i18n.zig").Locale{ .en, .zh, .ja }) |locale| {
        const snapshot = try session.snapshot(alloc, locale);
        defer alloc.free(snapshot);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, snapshot, .{});
        defer parsed.deinit();
        const expected = try @import("../i18n/localized_text.zig").format(.app_sessions, "remember_failed", &.{ .{ .string = @errorName(remember_failure) }, .{ .string = session.id() } }).render(alloc, locale);
        defer alloc.free(expected);
        var warnings: usize = 0;
        for (parsed.value.object.get("blocks").?.array.items) |block| {
            if (!fieldEquals(block, "code", "remembered_session_unavailable")) continue;
            warnings += 1;
            try std.testing.expectEqualStrings(expected, block.object.get("text").?.string);
        }
        try std.testing.expectEqual(@as(usize, 1), warnings);
    }
}

test "SessionHost native resume handoff settles usage preserves selection and rejects unhealthy writers" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    var pristine = try client.call("_reirin/session/detach", .{ .session_id = client.session_id, .resume_handoff = true });
    defer pristine.deinit();
    try std.testing.expect(pristine.result().object.get("resume_session_id").? == .null);
    try std.testing.expect(client.host.registry.get(client.session_id) == session);
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id, .workspace_root = home.root });
    defer attached.deinit();
    try commitResumeSession(session, "handoff saved request");
    try session.state().?.store.?.rememberSessionId(alloc, "newer-selection");
    const sequence = try session.state().?.session_rt.usage.reserveInvocation(.general);
    session.state().?.session_rt.usage.finishInvocation(sequence, 10, .unbilled);
    try std.testing.expect(session.state().?.session_rt.usage.isDirty());
    var handoff = try client.call("_reirin/session/detach", .{ .session_id = client.session_id, .resume_handoff = true });
    defer handoff.deinit();
    try std.testing.expectEqualStrings(client.session_id, handoff.result().object.get("resume_session_id").?.string);
    try std.testing.expect(!session.state().?.session_rt.usage.isDirty());
    try expectRememberedSelection(session, "newer-selection");
    try std.testing.expect(client.host.registry.get(client.session_id) == session);
    var durable = try session.state().?.store.?.loadReadOnly(alloc, client.session_id);
    defer durable.deinit(alloc);
    try std.testing.expect(durable.usage != null);
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expect((try session.resumeHandoff(failing.allocator())) == null);
    try std.testing.expect(failing.has_induced_failure);
    session.state().?.writable.?.conversation_writer.failure = error.SessionCommitFailed;
    defer if (session.state()) |active| {
        active.writable.?.conversation_writer.failure = null;
    };
    // The successful handoff above detached this client; handoff acts only
    // through an attached connection, so reattach before probing the writer.
    try attach(&client.host.registry, session, &client.connection);
    try expectResumeRouteError(client, "_reirin/session/detach", .{ .session_id = client.session_id, .resume_handoff = true }, "internal_error");
    try std.testing.expectEqual(@as(usize, 0), session.liveness().attached);
    // Leave a usage checkpoint pending so parking cannot retry persistence
    // through the same unhealthy writer.
    const pending = try session.state().?.session_rt.usage.reserveInvocation(.general);
    session.state().?.session_rt.usage.finishInvocation(pending, 20, .unbilled);
    try std.testing.expect(session.state().?.session_rt.usage.isDirty());
    try attach(&client.host.registry, session, &client.connection);
    try expectResumeRouteError(client, "_reirin/session/detach", .{ .session_id = client.session_id, .resume_handoff = true, .close = true }, "internal_error");
    try std.testing.expectEqual(@as(usize, 0), session.liveness().attached);
    try std.testing.expect(session.state() == null);
}

test "SessionHost explicit detach close finalizes its meta foreground before releasing the last writer" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const calls = [_]@import("../shared/types.zig").ToolCall{.{ .id = "quit-owned-write", .name = "write_file", .arguments_json = "{\"path\":\"quit-owned.txt\",\"content\":\"MUST_NOT_WRITE\"}" }};
    var gateway = support.FakeGateway.init(alloc, &.{.{ .tool_calls = &calls }});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.allow_native_tools = true;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const session = client.session();
    var policy = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/permissions ask" });
    defer policy.deinit();
    const turn = (try client.submitText("QUIT_OWNED_FOREGROUND_REQUEST", "prompt")).?;
    defer alloc.free(turn);
    var opened = try client.wait(.{ .event_type = "interaction_opened" });
    defer opened.deinit();
    const session_dir = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "sessions", client.session_id });
    defer alloc.free(session_dir);
    var directory = io_mod.VerifiedDir{ .dir = try io_mod.openDirAbsoluteNoFollow(session_dir, .{ .iterate = true }) };
    defer directory.close();
    try std.testing.expectError(error.LockBusy, io_mod.acquireTimedAdvisoryLock(&directory, "session.lock", 0));
    var closed = try client.call("_reirin/session/detach", .{ .session_id = client.session_id, .resume_handoff = true, .close = true });
    defer closed.deinit();
    try std.testing.expectEqualStrings(client.session_id, closed.result().object.get("resume_session_id").?.string);
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn, .outcome = "cancelled" });
    defer finished.deinit();
    try std.testing.expect(finished.index < closed.index);
    try std.testing.expect(session.state() == null);
    var released = try io_mod.acquireTimedAdvisoryLock(&directory, "session.lock", 0);
    released.release();
    var store = try @import("../session/session_store.zig").Store.initReadOnlyFromHome(alloc, home.home, home.root);
    defer store.deinit(alloc);
    var durable = try store.loadReadOnly(alloc, client.session_id);
    defer durable.deinit(alloc);
    try std.testing.expect(durable.recovery_checkpoint == null);
    try std.testing.expectEqual(@as(usize, 1), durable.history.len);
    try std.testing.expect(durable.history[0] == .interrupted);
    try std.testing.expectEqualStrings("QUIT_OWNED_FOREGROUND_REQUEST", durable.history[0].interrupted.user.text);
}

test "SessionHost closing a streaming first turn returns its resume handoff after committing cancellation" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"partial answer"} }});
    defer gateway.deinit();
    var held: HeldProvider = .{};
    held.install(&gateway);
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    const session = client.session();
    const turn = (try client.submitText("Keep my interrupted first request.", "prompt")).?;
    defer alloc.free(turn);
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);

    // Don't let the provider finish until the close cancels this connection.
    const ReleaseOnCancel = struct {
        fn run(runtime: *acp.ServerState, id: u64, release: *std.Io.Event) void {
            defer release.set(io_mod.getIo());
            var response = acp.awaitOutboundResponse(runtime, id, .elicitation) orelse return;
            response.deinit(runtime.alloc);
        }
    };
    const waiter_id = (try acp.beginOutboundRequest(&session.runtime, .elicitation, .{
        .connection_id = client.connection.id,
        .writer = session.backgrounds.foreground().?.response_writer.?,
    })).?;
    const waiter = try io_mod.spawnThread(.{}, ReleaseOnCancel.run, .{ &session.runtime, waiter_id, &held.release });
    defer {
        if (!held.release.isSet()) acp.handleCancel(&session.runtime, false);
        waiter.join();
    }

    var closed = try client.call("_reirin/session/detach", .{ .session_id = client.session_id, .resume_handoff = true, .close = true });
    defer closed.deinit();
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn, .outcome = "cancelled" });
    defer finished.deinit();
    try std.testing.expect(finished.index < closed.index);
    const resume_id = closed.result().object.get("resume_session_id") orelse return error.MissingResumeHandoffField;
    try std.testing.expectEqualStrings(client.session_id, switch (resume_id) {
        .string => |value| value,
        else => return error.MissingResumeHandoffId,
    });
}

test "SessionHost explicit detach close of another attachment preserves the meta foreground writer" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"QUIT_OTHER_FOREGROUND_SURVIVED"}, .content = "QUIT_OTHER_FOREGROUND_SURVIVED" }});
    defer gateway.deinit();
    var held: HeldProvider = .{};
    held.install(&gateway);
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    const session = client.session();
    const turn = (try client.submitText("QUIT_OTHER_FOREGROUND_REQUEST", "prompt")).?;
    defer alloc.free(turn);
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var other: ResponseCapture = .{ .alloc = alloc };
    defer other.deinit();
    var connection = other.connection(743, false);
    connection.info.reirin = true;
    client.host.connected(&connection);
    defer client.host.disconnected(&connection);
    try attach(&client.host.registry, session, &connection);
    var closed = try other.request(client.host, &connection, "_reirin/session/detach", .{ .session_id = client.session_id, .close = true });
    defer closed.deinit();
    try std.testing.expect(closed.value.object.get("error") == null);
    try std.testing.expect(!held.cancel_flag.?.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), session.liveness().turns);
    try std.testing.expectEqual(@as(usize, 1), session.liveness().attached);
    const session_dir = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "sessions", client.session_id });
    defer alloc.free(session_dir);
    var directory = io_mod.VerifiedDir{ .dir = try io_mod.openDirAbsoluteNoFollow(session_dir, .{ .iterate = true }) };
    defer directory.close();
    try std.testing.expectError(error.LockBusy, io_mod.acquireTimedAdvisoryLock(&directory, "session.lock", 0));
    held.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn, .outcome = "completed" });
    defer finished.deinit();
}

test "SessionHost explicit detach close retains its only attachment background root and writer" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"QUIT_BACKGROUND_SURVIVED"}, .content = "QUIT_BACKGROUND_SURVIVED" }});
    defer gateway.deinit();
    var held: HeldProvider = .{};
    held.install(&gateway);
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    const session = client.session();
    const turn = (try client.submitText("QUIT_BACKGROUND_REQUEST", "prompt")).?;
    defer alloc.free(turn);
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var backgrounded = try client.call("_reirin/turn/background", .{ .session_id = client.session_id });
    defer backgrounded.deinit();
    var closed = try client.call("_reirin/session/detach", .{ .session_id = client.session_id, .resume_handoff = true, .close = true });
    defer closed.deinit();
    try std.testing.expect(!held.cancel_flag.?.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), session.liveness().attached);
    try std.testing.expectEqual(@as(usize, 0), session.liveness().turns);
    try std.testing.expectEqual(@as(usize, 1), session.liveness().background);
    const session_dir = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "sessions", client.session_id });
    defer alloc.free(session_dir);
    var directory = io_mod.VerifiedDir{ .dir = try io_mod.openDirAbsoluteNoFollow(session_dir, .{ .iterate = true }) };
    defer directory.close();
    try std.testing.expectError(error.LockBusy, io_mod.acquireTimedAdvisoryLock(&directory, "session.lock", 0));
    // Reattachment observes the same root, not a new request or cancelled carry.
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer attached.deinit();
    held.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn, .outcome = "completed" });
    defer finished.deinit();
}

test "SessionHost explicit detach close returns its captured finalization sync failure and releases only an idle writer" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const Fault = struct {
        calls: usize = 0,
        captured_environment: bool = false,

        fn sync(raw: ?*anyopaque, file: std.Io.File) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            if (self.calls == 1) {
                self.captured_environment = std.mem.eql(u8, io_mod.getenv(environment_key) orelse "", "routes");
                return error.InjectedCloseFinalizationSyncFailure;
            }
            try io_mod.syncFile(file);
        }
    };
    for ([_]bool{ false, true }) |shared| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        try home.environ.put(environment_key, "launcher-not-session");
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        const calls = [_]@import("../shared/types.zig").ToolCall{.{ .id = "quit-failed-write", .name = "write_file", .arguments_json = "{\"path\":\"quit-failed.txt\",\"content\":\"MUST_NOT_WRITE\"}" }};
        var gateway = support.FakeGateway.init(alloc, &.{.{ .tool_calls = &calls }});
        defer gateway.deinit();
        var cfg = config(home.home, &gateway);
        cfg.allow_native_tools = true;
        const client = try RouteClient.create(alloc, cfg, home.home, home.root);
        defer client.destroy();
        const session = client.session();
        const trace_path = try std.fs.path.join(alloc, &.{ home.home, "close-finalization.jsonl" });
        defer alloc.free(trace_path);
        try session.environment.setLogPath(trace_path);
        var policy = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/permissions ask" });
        defer policy.deinit();
        const turn = (try client.submitText("QUIT_FAILED_FINALIZATION_REQUEST", "prompt")).?;
        defer alloc.free(turn);
        var opened = try client.wait(.{ .event_type = "interaction_opened" });
        defer opened.deinit();
        var other: ResponseCapture = .{ .alloc = alloc };
        defer other.deinit();
        var connection = other.connection(744, false);
        connection.info.reirin = true;
        if (shared) {
            client.host.connected(&connection);
            try attach(&client.host.registry, session, &connection);
        }
        const session_dir = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "sessions", client.session_id });
        defer alloc.free(session_dir);
        const event_path = try std.fs.path.join(alloc, &.{ session_dir, "events.jsonl" });
        defer alloc.free(event_path);
        const prefix = try test_env.readAbsoluteFile(alloc, event_path, 1024 * 1024);
        defer alloc.free(prefix);
        var directory = io_mod.VerifiedDir{ .dir = try io_mod.openDirAbsoluteNoFollow(session_dir, .{ .iterate = true }) };
        defer directory.close();
        var fault: Fault = .{};
        session.state().?.writable.?.conversation_writer.test_sync_ops = .{ .ctx = &fault, .sync_file = Fault.sync };
        var closed = try client.request("_reirin/session/detach", .{ .session_id = client.session_id, .resume_handoff = true, .close = true });
        defer closed.deinit();
        const failure = closed.parsed.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("session_save_failed", failure.get("data").?.object.get("code").?.string);
        try std.testing.expectEqualStrings("InjectedCloseFinalizationSyncFailure", failure.get("data").?.object.get("cause").?.string);
        try std.testing.expect(std.mem.find(u8, failure.get("message").?.string, "session save failed") != null);
        try std.testing.expect(fault.captured_environment);
        try std.testing.expectEqual(@as(usize, 2), fault.calls);
        const trace = try test_env.readAbsoluteFile(alloc, trace_path, 1024 * 1024);
        defer alloc.free(trace);
        try std.testing.expect(std.mem.find(u8, trace, "shutdown finished prompt persistence failed err=InjectedCloseFinalizationSyncFailure") != null);
        const after = try test_env.readAbsoluteFile(alloc, event_path, 1024 * 1024);
        defer alloc.free(after);
        try std.testing.expect(std.mem.startsWith(u8, after, prefix));
        try std.testing.expectEqual(shared, session.state() != null);
        if (shared) {
            try std.testing.expectEqual(@as(usize, 1), session.liveness().attached);
            try std.testing.expectError(error.LockBusy, io_mod.acquireTimedAdvisoryLock(&directory, "session.lock", 0));
            session.state().?.writable.?.conversation_writer.test_sync_ops = .{};
            client.host.disconnected(&connection);
        } else {
            var released = try io_mod.acquireTimedAdvisoryLock(&directory, "session.lock", 0);
            released.release();
            var store = try @import("../session/session_store.zig").Store.initReadOnlyFromHome(alloc, home.home, home.root);
            defer store.deinit(alloc);
            var durable = try store.loadReadOnly(alloc, client.session_id);
            defer durable.deinit(alloc);
            try std.testing.expectEqualStrings("QUIT_FAILED_FINALIZATION_REQUEST", durable.recovery_checkpoint.?.user.text);
        }
    }
}

test "SessionHost explicit detach close releases the last idle writer before its handoff response" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const Capture = struct {
        response: ResponseCapture,
        directory: ?*io_mod.VerifiedDir = null,
        writer_released_before_response: bool = false,

        fn send(raw: *anyopaque, line: []const u8) host_mod.SendError!void {
            var prepared = try prepare(raw, line);
            prepared.commit();
        }

        fn prepare(raw: *anyopaque, line: []const u8) host_mod.SendError!host_mod.PreparedSend {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const parsed = std.json.parseFromSlice(std.json.Value, self.response.alloc, line, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.WriteFailed;
            defer parsed.deinit();
            if (self.directory) |directory| {
                if ((RouteMatch{ .response_id = self.response.request_id }).matches(parsed.value) and parsed.value.object.get("result") != null) {
                    var lock = io_mod.acquireTimedAdvisoryLock(directory, "session.lock", 0) catch |err| switch (err) {
                        error.LockBusy => return ResponseCapture.prepare(&self.response, line),
                        else => return error.WriteFailed,
                    };
                    lock.release();
                    self.writer_released_before_response = true;
                }
            }
            return ResponseCapture.prepare(&self.response, line);
        }
    };
    var capture: Capture = .{ .response = .{ .alloc = alloc } };
    defer capture.response.deinit();
    var connection: host_mod.Connection = .{ .id = 741, .info = .{ .kind = .tui, .reirin = true, .locale = "en" }, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = ResponseCapture.close };
    const service = try host_mod.Host.create(alloc, .{ .cfg = config(home.home, &gateway) });
    defer service.destroy();
    service.connected(&connection);
    const session = try service.registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    const session_id = try alloc.dupe(u8, session.id());
    defer alloc.free(session_id);
    try attach(&service.registry, session, &connection);
    try commitResumeSession(session, "explicit exit saved request");
    const sequence = try session.state().?.session_rt.usage.reserveInvocation(.general);
    session.state().?.session_rt.usage.finishInvocation(sequence, 10, .unbilled);
    const session_dir = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "sessions", session_id });
    defer alloc.free(session_dir);
    var directory = io_mod.VerifiedDir{ .dir = try io_mod.openDirAbsoluteNoFollow(session_dir, .{ .iterate = true }) };
    defer directory.close();
    try std.testing.expectError(error.LockBusy, io_mod.acquireTimedAdvisoryLock(&directory, "session.lock", 0));
    capture.directory = &directory;
    var response = try capture.response.request(service, &connection, "_reirin/session/detach", .{ .session_id = session_id, .resume_handoff = true, .close = true });
    defer response.deinit();
    try std.testing.expect(response.value.object.get("error") == null);
    try std.testing.expectEqualStrings(session_id, response.value.object.get("result").?.object.get("resume_session_id").?.string);
    try std.testing.expect(capture.writer_released_before_response);
    try std.testing.expect(session.state() == null);
    var released = try io_mod.acquireTimedAdvisoryLock(&directory, "session.lock", 0);
    released.release();
}

test "SessionHost explicit detach close retains another attachment and raw disconnect keeps idle grace" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    try commitResumeSession(session, "shared exit saved request");
    const session_dir = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "sessions", client.session_id });
    defer alloc.free(session_dir);
    var directory = io_mod.VerifiedDir{ .dir = try io_mod.openDirAbsoluteNoFollow(session_dir, .{ .iterate = true }) };
    defer directory.close();
    var second: ResponseCapture = .{ .alloc = alloc };
    defer second.deinit();
    var connection = second.connection(742, false);
    connection.info.reirin = true;
    client.host.connected(&connection);
    defer client.host.disconnected(&connection);
    var attached = try second.request(client.host, &connection, "_reirin/session/attach", .{ .session_id = client.session_id });
    defer attached.deinit();
    try std.testing.expect(attached.value.object.get("error") == null);
    var closed = try second.request(client.host, &connection, "_reirin/session/detach", .{ .session_id = client.session_id, .resume_handoff = true, .close = true });
    defer closed.deinit();
    try std.testing.expect(closed.value.object.get("error") == null);
    try std.testing.expectEqualStrings(client.session_id, closed.value.object.get("result").?.object.get("resume_session_id").?.string);
    try std.testing.expectEqual(@as(usize, 1), session.liveness().attached);
    try std.testing.expectError(error.LockBusy, io_mod.acquireTimedAdvisoryLock(&directory, "session.lock", 0));
    client.host.disconnected(&client.connection);
    try std.testing.expectEqual(@as(usize, 0), session.liveness().attached);
    try std.testing.expectError(error.LockBusy, io_mod.acquireTimedAdvisoryLock(&directory, "session.lock", 0));
    try client.host.registry.parkIdle(1000);
    try client.host.registry.parkIdle(1000 + registry_mod.park_after_ms - 1);
    try std.testing.expect(session.state() != null);
    try std.testing.expectError(error.LockBusy, io_mod.acquireTimedAdvisoryLock(&directory, "session.lock", 0));
    try client.host.registry.parkIdle(1000 + registry_mod.park_after_ms);
    try std.testing.expect(session.state() == null);
    var released = try io_mod.acquireTimedAdvisoryLock(&directory, "session.lock", 0);
    released.release();
}

test "SessionHost detach validates optional flags before detaching and closes without handoff" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    try expectResumeRouteError(client, "_reirin/session/detach", .{ .session_id = client.session_id, .close = "true" }, "invalid_params");
    try expectResumeRouteError(client, "_reirin/session/detach", .{ .session_id = client.session_id, .resume_handoff = true, .close = @as(?bool, null) }, "invalid_params");
    try expectResumeRouteError(client, "_reirin/session/detach", .{ .session_id = client.session_id, .resume_handoff = "true", .close = true }, "invalid_params");
    try std.testing.expectEqual(@as(usize, 1), session.liveness().attached);
    var detached = try client.call("_reirin/session/detach", .{ .session_id = client.session_id, .resume_handoff = false, .close = false });
    defer detached.deinit();
    try std.testing.expectEqual(@as(usize, 0), detached.result().object.count());
    try std.testing.expectEqual(@as(usize, 0), session.liveness().attached);
    try std.testing.expect(session.state() != null);
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer attached.deinit();
    var closed = try client.call("_reirin/session/detach", .{ .session_id = client.session_id, .close = true });
    defer closed.deinit();
    try std.testing.expectEqual(@as(usize, 0), closed.result().object.count());
    try std.testing.expect(session.state() == null);
}

const SnapshotProviderProbe = struct {
    host: *session_host.SessionHost,
    expected_before: bool,
    expected_prior: ?enum { interrupted, completed } = null,
    observed: bool = false,

    fn chunk(raw: *anyopaque, _: stream_provider.ModelRequest) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const root = self.host.backgrounds.foreground() orelse return error.MissingSnapshotRoot;
        try std.testing.expectEqual(self.expected_before, root.workspace_capture.provenance.before_reference != null);
        if (self.expected_prior) |prior| {
            const history = root.state.session_rt.agent.history.items;
            try std.testing.expectEqual(@as(usize, 1), history.len);
            switch (prior) {
                .interrupted => try std.testing.expect(history[0] == .interrupted),
                .completed => try std.testing.expect(history[0] == .assistant),
            }
        }
        var workspace = try @import("../workspace/workspace_coordination.zig").Workspace.open(self.host.alloc, self.host.runtime.cfg.home_override.?, root.state.workspace_root);
        defer workspace.deinit(self.host.alloc);
        try std.testing.expectError(error.LockBusy, workspace.acquire_checkpoint());
        self.observed = true;
    }
};

fn snapshotSubmit(registry: *registry_mod.Registry, host: *session_host.SessionHost, blocks: []const u8, recovery: bool, fails: bool) !void {
    const alloc = registry.alloc;
    var capture: ResponseCapture = .{ .alloc = alloc };
    defer capture.deinit();
    var connection = capture.connection(907, false);
    try attach(registry, host, &connection);
    defer registry.detach(host.id(), connection.id);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, blocks, .{});
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(.{
        .jsonrpc = "2.0",
        .id = capture.request_id,
        .method = "session/prompt",
        .params = .{ .sessionId = host.id(), .prompt = parsed.value, ._meta = .{ .reirin = .{ .continueRecovery = recovery } } },
    }, .{}, &out.writer);
    registry.message(&connection, out.written());
    const response = try capture.wait();
    defer response.deinit();
    acp.reapRuntime(&host.runtime);
    host.backgrounds.join();
    host.runtime.workspace_capture.wait();
    try std.testing.expectEqual(fails, response.value.object.get("error") != null);
}

fn snapshotCheckpoint(host: *session_host.SessionHost) @import("../session/session_codec.zig").RecoveryCheckpoint {
    const active = host.state().?;
    return .{
        .turn_id = 41,
        .user = .{ .text = @constCast("same prompt") },
        .assistant_source = @constCast("old partial answer"),
        .cause = .response_interrupted,
        .action = .paused,
        .authority = .{
            .provider = active.provider,
            .model = active.model,
            .credential_source = active.credential_source,
            .credential_identity = if (active.credential_source) |source| @import("../auth/credential_authority.zig").derive(source) else null,
        },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 2,
        .consumed_provider_attempts = 1,
    };
}

const ColdRecoveryPolicyCase = enum { unclean_continue, sticky_continue, clean_auto, compaction_owned, fresh_prompt };

fn checkColdRecoveryPolicy(case: ColdRecoveryPolicyCase) !void {
    const alloc = std.testing.allocator;
    const types = @import("../shared/types.zig");
    const session_log = @import("../session/session_log.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "COLD_RECOVERY_FINISHED" }});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.cooperative = true;
    const original = "COLD_RECOVERY_ORIGINAL_REQUEST";
    const fresh = "COLD_RECOVERY_FRESH_REQUEST";
    const saved_id = saved: {
        const seed_client = try RouteClient.create(alloc, cfg, home.home, home.root);
        defer seed_client.destroy();
        const host = seed_client.session();
        var calls = [_]types.ToolCall{.{ .id = "cold-read", .name = "read_file", .arguments_json = "{\"path\":\"before.txt\"}" }};
        var results = [_]types.PersistedToolResult{.{ .tool_call_id = @constCast("cold-read"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast("COLD_RECOVERY_STORED_READ"), .output_bytes = "COLD_RECOVERY_STORED_READ".len, .stored_output_bytes = "COLD_RECOVERY_STORED_READ".len }};
        // Cold compaction recovery archives through the conversation writer,
        // which requires the same backed tool output as the real producer.
        const result_handle = if (case == .compaction_owned)
            try @import("../session/result_store.zig").storeLargeResultManaged(alloc, try host.state().?.writable.?.childCapability(), calls[0].id, calls[0].name, results[0].output)
        else
            null;
        defer if (result_handle) |handle| alloc.free(handle);
        results[0].output_handle = result_handle;
        var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        var checkpoint = snapshotCheckpoint(host);
        checkpoint.user.text = @constCast(original);
        checkpoint.user.root_turn_id = checkpoint.turn_id;
        checkpoint.user.presentation_id = "cold-recovery-original";
        checkpoint.execution = .{ .tool_steps = &steps };
        if (case == .compaction_owned) checkpoint.cause = .compaction_prepared;
        _ = try host.state().?.writable.?.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 1);
        break :saved try alloc.dupe(u8, seed_client.session_id);
    };
    defer alloc.free(saved_id);
    if (case != .clean_auto) {
        const path = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "sessions", saved_id });
        defer alloc.free(path);
        var directory = io_mod.VerifiedDir{ .dir = try io_mod.openDirAbsoluteNoFollow(path, .{}) };
        defer directory.close();
        try io_mod.durableReplaceVerified(alloc, &directory, session_log.owner_live_file, "{\"pid\":0,\"opened_at_ms\":1}\n");
    }
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    var attached = try client.call("_reirin/session/attach", .{ .session_id = saved_id });
    defer attached.deinit();
    const adopted_id = try alloc.dupe(u8, saved_id);
    alloc.free(client.session_id);
    client.session_id = adopted_id;
    const snapshot = attached.result().object.get("snapshot").?;
    var unclean_notices: usize = 0;
    var automatic_notices: usize = 0;
    for (snapshot.object.get("blocks").?.array.items) |block| {
        const text = block.object.get("text") orelse continue;
        if (text != .string) continue;
        if (std.mem.find(u8, text.string, "quit unexpectedly") != null) unclean_notices += 1;
        if (std.mem.find(u8, text.string, "continues automatically") != null) automatic_notices += 1;
    }
    const paused = case == .unclean_continue or case == .sticky_continue or case == .fresh_prompt;
    try std.testing.expectEqual(@as(usize, @intFromBool(paused)), unclean_notices);
    try std.testing.expectEqual(@as(usize, @intFromBool(case == .clean_auto)), automatic_notices);
    try std.testing.expectEqual(case != .clean_auto, client.session().state().?.writable.?.log.previous_owner_died);
    try std.testing.expectEqual(paused, session_log.recoveryWasAsked(&client.session().state().?.writable.?.log.dir));
    client.host.poll();
    client.host.poll();
    if (case == .compaction_owned) {
        try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
        const active = client.session().state().?;
        try std.testing.expect(!client.session().hasPendingRecovery());
        try std.testing.expect(active.writable.?.state.recovery_checkpoint == null);
        try std.testing.expectEqual(@as(usize, 1), active.session_rt.agent.history.items.len);
        try std.testing.expect(active.session_rt.agent.history.items[0] == .interrupted);
        var archived = try active.store.?.loadReadOnly(alloc, saved_id);
        defer archived.deinit(alloc);
        try std.testing.expect(archived.recovery_checkpoint == null);
        try std.testing.expectEqual(@as(usize, 1), archived.history.len);
        const source = archived.history[0].interrupted;
        try std.testing.expectEqualStrings(original, source.user.text);
        try std.testing.expectEqual(@as(?u64, 41), source.user.root_turn_id);
        try std.testing.expectEqualStrings("cold-recovery-original", source.user.presentation_id.?);
        try std.testing.expectEqualStrings("old partial answer", source.assistant.?);
        try std.testing.expectEqual(@as(usize, 1), source.execution.tool_steps.len);
        try std.testing.expectEqual(@as(usize, 1), source.execution.tool_steps[0].tool_results.len);
        const result = source.execution.tool_steps[0].tool_results[0];
        try std.testing.expectEqual(types.PersistedToolStatus.success, result.status);
        try std.testing.expectEqualStrings("COLD_RECOVERY_STORED_READ", result.output);
        try std.testing.expect(result.output_handle != null);
        return;
    }
    if (paused) {
        try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
        if (case == .sticky_continue) {
            var detached = try client.call("_reirin/session/detach", .{ .session_id = saved_id, .close = true });
            defer detached.deinit();
            var reopened = try client.call("_reirin/session/attach", .{ .session_id = saved_id });
            defer reopened.deinit();
            try std.testing.expect(!client.session().state().?.writable.?.log.previous_owner_died);
            try std.testing.expect(session_log.recoveryWasAsked(&client.session().state().?.writable.?.log.dir));
            client.host.poll();
            try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
            var warnings: usize = 0;
            for (reopened.result().object.get("snapshot").?.object.get("blocks").?.array.items) |block| {
                const text = block.object.get("text") orelse continue;
                if (text == .string and std.mem.find(u8, text.string, "quit unexpectedly") != null) warnings += 1;
            }
            try std.testing.expectEqual(@as(usize, 1), warnings);
        }
        const turn_id = (try client.submitText(if (case == .fresh_prompt) fresh else "continue", "prompt")).?;
        defer alloc.free(turn_id);
        if (case != .fresh_prompt) try std.testing.expectEqualStrings("t41", turn_id);
        client.host.poll();
        var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn_id, .outcome = "completed" });
        defer finished.deinit();
    } else {
        var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = "t41", .outcome = "completed" });
        defer finished.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try support.expectBodyContains(&gateway, 0, "COLD_RECOVERY_STORED_READ");
    var loaded = try client.session().state().?.store.?.loadReadOnly(alloc, saved_id);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.recovery_checkpoint == null);
    try std.testing.expectEqual(@as(usize, if (case == .fresh_prompt) 2 else 1), loaded.history.len);
    if (case == .fresh_prompt) {
        try std.testing.expectEqualStrings(original, loaded.history[0].interrupted.user.text);
        try std.testing.expectEqualStrings(fresh, loaded.history[1].assistant.user.text);
    } else {
        try std.testing.expectEqualStrings(original, loaded.history[0].assistant.user.text);
        try std.testing.expectEqual(@as(?u64, 41), loaded.history[0].assistant.user.root_turn_id);
        try std.testing.expectEqualStrings("cold-recovery-original", loaded.history[0].assistant.user.presentation_id.?);
        try std.testing.expectEqual(@as(usize, 1), loaded.history[0].assistant.execution.tool_steps.len);
        try std.testing.expect(!session_log.recoveryWasAsked(&client.session().state().?.writable.?.log.dir));
    }
}

test "SessionHost cold unclean recovery pauses and textual continue preserves the original turn" {
    try test_tier.requireSlow();
    try checkColdRecoveryPolicy(.unclean_continue);
    try checkColdRecoveryPolicy(.sticky_continue);
}

test "SessionHost clean recovery continues automatically and compaction checkpoints remain owned" {
    try test_tier.requireSlow();
    try checkColdRecoveryPolicy(.clean_auto);
    try checkColdRecoveryPolicy(.compaction_owned);
}

test "SessionHost fresh input closes an unclean checkpoint before its new user turn" {
    try test_tier.requireSlow();
    try checkColdRecoveryPolicy(.fresh_prompt);
}

fn snapshotImageFiles(host: *session_host.SessionHost) !usize {
    const active = host.state().?;
    const path = try std.fs.path.join(host.alloc, &.{ active.store.?.sessions_dir, active.session_id, "images" });
    defer host.alloc.free(path);
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(io_mod.getIo());
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(io_mod.getIo())) |_| count += 1;
    return count;
}

const snapshot_png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const snapshot_image_blocks = "[{\"type\":\"text\",\"text\":\"same prompt\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"" ++ snapshot_png ++ "\"}]";
const snapshot_text_blocks = "[{\"type\":\"text\",\"text\":\"same prompt\"}]";

test "SessionHost file snapshots first fresh turn opts in and recovery does not start a new capture" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const Case = enum { fresh, recovery, disabled, denied };
    for ([_]Case{ .fresh, .recovery, .disabled, .denied }) |case| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"answer"}, .content = "answer" }});
        defer gateway.deinit();
        var registry = try registry_mod.Registry.init(alloc, config(home.home, &gateway));
        defer registry.deinit();
        const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
        host.runtime.file_snapshots = case != .disabled;
        try test_env.writeTempFile(&home.tmp, "tracked.txt", "before");
        if (case == .recovery) {
            const checkpoint = snapshotCheckpoint(host);
            _ = try host.state().?.writable.?.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 1);
        }
        const prior_rules = host.state().?.permission_rules;
        if (case == .denied) {
            host.state().?.permission_rules = .{ .rules = try @import("../shared/types.zig").dupePermissionRuleSlice(alloc, &.{.{ .permission = @constCast("read_file"), .pattern = @constCast("**"), .action = .deny }}) };
        }
        defer if (case == .denied) {
            host.state().?.permission_rules.deinit(alloc);
            host.state().?.permission_rules = prior_rules;
        };
        var probe: SnapshotProviderProbe = .{ .host = host, .expected_before = case == .fresh };
        gateway.on_content_chunk_ctx = &probe;
        gateway.on_content_chunk = SnapshotProviderProbe.chunk;
        try snapshotSubmit(&registry, host, if (case == .recovery) "[]" else snapshot_text_blocks, case == .recovery, false);
        try std.testing.expect(probe.observed);
        try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
        const active = host.state().?;
        var tree = try active.store.?.treeSnapshot(alloc, active.session_id);
        defer tree.deinit();
        const terminal = tree.entries[@intCast(tree.selected - 1)];
        try std.testing.expectEqual(case == .fresh, terminal.checkpoint != null);
        var cursor = terminal.parent_id;
        while (tree.entries[@intCast(cursor - 1)].kind != .user) cursor = tree.entries[@intCast(cursor - 1)].parent_id;
        try std.testing.expectEqual(case == .fresh, tree.entries[@intCast(cursor - 1)].before_checkpoint != null);
        var workspace = try @import("../workspace/workspace_coordination.zig").Workspace.open(alloc, home.home, home.root);
        defer workspace.deinit(alloc);
        var lease = try workspace.acquire_checkpoint();
        lease.release();
        try std.testing.expect(host.runtime.workspace_capture.thread == null);
    }
}

const SnapshotSetupFailure = struct {
    var cancel_host: ?*session_host.SessionHost = null;

    /// Runs on the started root before its provider request; admission-time
    /// gather precedes the foreground commit and cannot observe the root.
    fn cancel(_: context_contract.TransientContextInput, _: Allocator) context_contract.ProviderError!?[]const u8 {
        const root = cancel_host.?.backgrounds.foreground() orelse return error.WriteFailed;
        root.state.cancel_flag.store(true, .release);
        root.owner.worker.requestShutdown();
        return null;
    }

    fn gather(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
        return error.OutOfMemory;
    }
};

test "SessionHost fresh prompt closes only a still paused turn before provider execution" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const Case = enum { paused, already_finished, setup_failure, cancelled_after_prepare };
    for ([_]Case{ .paused, .already_finished, .setup_failure, .cancelled_after_prepare }) |case| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"new answer"}, .content = "new answer" }});
        defer gateway.deinit();
        var registry = try registry_mod.Registry.init(alloc, config(home.home, &gateway));
        defer registry.deinit();
        const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
        host.runtime.file_snapshots = true;
        const checkpoint = snapshotCheckpoint(host);
        _ = try host.state().?.writable.?.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 1);
        if (case == .already_finished) {
            const prior: @import("../shared/types.zig").HistoryTurn = .{ .assistant = .{ .user = checkpoint.user, .assistant = @constCast("old completed answer") } };
            // Session metadata requires updated_at >= created_at.
            _ = try host.state().?.writable.?.appendEvent(alloc, .{ .history_turn_committed = .{ .conversation_language = .literal("en"), .total_input_tokens = 0, .total_output_tokens = 0, .turn = prior } }, host.state().?.writable.?.state.created_at_ms + 1);
            const prepared = try host.state().?.session_rt.prepareHistoryEntry(alloc, prior);
            host.state().?.session_rt.commitPreparedHistoryEntry(alloc, prepared);
        }
        var probe: SnapshotProviderProbe = .{ .host = host, .expected_before = true, .expected_prior = if (case == .already_finished) .completed else .interrupted };
        gateway.on_content_chunk_ctx = &probe;
        gateway.on_content_chunk = SnapshotProviderProbe.chunk;
        // Host-managed startup disables project context; setup failure injects through its gather.
        host.runtime.context_enabled = case == .setup_failure;
        if (case == .setup_failure) host.runtime.cfg.context_registry.default_provider.gather_project_context_fn = SnapshotSetupFailure.gather;
        if (case == .cancelled_after_prepare) {
            SnapshotSetupFailure.cancel_host = host;
            host.runtime.cfg.context_registry.default_provider.turn_context_fn = SnapshotSetupFailure.cancel;
        }
        defer SnapshotSetupFailure.cancel_host = null;
        try snapshotSubmit(&registry, host, snapshot_text_blocks, false, case == .setup_failure);
        const history = host.state().?.session_rt.agent.history.items;
        if (case == .already_finished) try std.testing.expect(history[0] == .assistant) else try std.testing.expect(history[0] == .interrupted);
        if (case == .setup_failure or case == .cancelled_after_prepare) {
            try std.testing.expectEqual(@as(usize, 0), gateway.admitted_requests);
        } else {
            try std.testing.expect(probe.observed);
            try std.testing.expectEqual(@as(usize, 2), history.len);
        }
    }
}

test "SessionHost refuses a root while another session holds the workspace checkpoint lock" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var registry = try registry_mod.Registry.init(alloc, config(home.home, &gateway));
    defer registry.deinit();
    const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    var workspace = try @import("../workspace/workspace_coordination.zig").Workspace.open(alloc, home.home, home.root);
    defer workspace.deinit(alloc);
    var restore = try workspace.acquire_checkpoint();
    defer restore.release();
    try snapshotSubmit(&registry, host, snapshot_text_blocks, false, true);
    try std.testing.expectEqual(@as(usize, 0), gateway.admitted_requests);
    restore.release();
    var released = try workspace.acquire_checkpoint();
    released.release();
}

test "SessionHost failed prompt setup clears root settings and releases workspace ownership" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var registry = try registry_mod.Registry.init(alloc, config(home.home, &gateway));
    defer registry.deinit();
    const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    host.state().?.fast_mode = false;
    host.state().?.effort = .literal("low");
    host.runtime.cfg.context_registry.default_provider.gather_project_context_fn = SnapshotSetupFailure.gather;
    try snapshotSubmit(&registry, host, snapshot_text_blocks, false, true);
    try std.testing.expect(!host.state().?.fast_mode);
    try std.testing.expectEqual(@import("../shared/types.zig").ReasoningEffort.literal("low"), host.state().?.effort);
    try std.testing.expectEqual(@as(usize, 0), gateway.admitted_requests);
    var workspace = try @import("../workspace/workspace_coordination.zig").Workspace.open(alloc, home.home, home.root);
    defer workspace.deinit(alloc);
    var released = try workspace.acquire_checkpoint();
    released.release();
}

test "SessionHost failed image admission discards unowned snapshots but retains durable checkpoint ownership" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const Admission = enum { setup_failure, invalid_writer, uncertain_checkpoint };
    for ([_]Admission{ .setup_failure, .invalid_writer, .uncertain_checkpoint }) |admission| {
        const uncertain = admission == .uncertain_checkpoint;
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        var gateway = support.FakeGateway.init(alloc, &.{});
        defer gateway.deinit();
        var registry = try registry_mod.Registry.init(alloc, config(home.home, &gateway));
        defer registry.deinit();
        const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
        const writer = &host.state().?.writable.?;
        var retained_path: ?[]u8 = null;
        defer if (retained_path) |path| alloc.free(path);
        if (uncertain) {
            const params = "{\"prompt\":" ++ snapshot_image_blocks ++ "}";
            var input = try @import("engine/prompt.zig").prepareHostedInput(alloc, host.state().?, params);
            defer input.deinit(alloc);
            retained_path = try alloc.dupe(u8, input.images[0].snapshot_path.?);
            var checkpoint = snapshotCheckpoint(host);
            checkpoint.user.images = input.images;
            _ = try writer.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } }, 1);
            input.retainImageSnapshots();
        }
        if (admission == .setup_failure) {
            host.runtime.cfg.context_registry.default_provider.gather_project_context_fn = SnapshotSetupFailure.gather;
        } else writer.conversation_writer.failure = if (uncertain) error.SessionPersistenceUncertain else error.SessionCommitFailed;
        // The same public path captures its new input before writer admission.
        // Rejecting it must not erase a previous checkpoint's different locator.
        try snapshotSubmit(&registry, host, snapshot_image_blocks, false, true);
        try std.testing.expectEqual(@as(usize, if (uncertain) 1 else 0), try snapshotImageFiles(host));
        if (retained_path) |path| try std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{});
        try std.testing.expectEqual(@as(usize, 0), gateway.admitted_requests);
        writer.conversation_writer.failure = null;
    }
}

test "SessionHost failed multi image preflight discards every snapshot" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var registry = try registry_mod.Registry.init(alloc, config(home.home, &gateway));
    defer registry.deinit();
    const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    const invalid = "[{\"type\":\"text\",\"text\":\"same prompt\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"" ++ snapshot_png ++ "\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"bm90IGltYWdl\"}]";
    try snapshotSubmit(&registry, host, invalid, false, true);
    try std.testing.expectEqual(@as(usize, 0), try snapshotImageFiles(host));
    try std.testing.expectEqual(@as(usize, 0), gateway.admitted_requests);
    try std.testing.expect(host.state().?.writable.?.state.recovery_checkpoint == null);
}

test "SessionHost checkpoint worker survives cancellation and joins before canonical writer release" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"answer"}, .content = "answer" }});
    defer gateway.deinit();
    const cfg = config(home.home, &gateway);
    var registry = try registry_mod.Registry.init(alloc, cfg);
    defer registry.deinit();
    const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    const id = try alloc.dupe(u8, host.id());
    defer alloc.free(id);
    host.runtime.file_snapshots = true;
    var capture: ResponseCapture = .{ .alloc = alloc };
    defer capture.deinit();
    var connection = capture.connection(908, false);
    try attach(&registry, host, &connection);
    try submit(&registry, &connection, id, "capture then shut down");
    try capture.completedTurn(host);
    // A completed OS thread remains owned until joined. Cancellation must not
    // drop it or release the canonical writer while its references are borrowed.
    try std.testing.expect(host.runtime.workspace_capture.thread != null);
    host.cancel();
    try host.shutdown();
    try std.testing.expect(host.runtime.workspace_capture.thread == null);
    const reopened = try session_host.SessionHost.load(alloc, cfg, .{ .session_id = id, .workspace_root = home.root, .environment = &home.environ });
    defer alloc.destroy(reopened);
    defer reopened.deinit();
    var tree = try reopened.state().?.store.?.treeSnapshot(alloc, id);
    defer tree.deinit();
    try std.testing.expect(tree.entries[@intCast(tree.selected - 1)].checkpoint != null);
    var workspace = try @import("../workspace/workspace_coordination.zig").Workspace.open(alloc, home.home, home.root);
    defer workspace.deinit(alloc);
    var lease = try workspace.acquire_checkpoint();
    lease.release();
}

test "SessionHost detached root persists only its own workspace checkpoint metadata" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"background answer"}, .content = "background answer" }});
    defer gateway.deinit();
    var held: HeldProvider = .{};
    held.install(&gateway);
    const cfg = config(home.home, &gateway);
    var registry = try registry_mod.Registry.init(alloc, cfg);
    defer registry.deinit();
    defer held.release.set(io_mod.getIo());
    const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    const id = try alloc.dupe(u8, host.id());
    defer alloc.free(id);
    host.runtime.file_snapshots = true;
    var capture: ResponseCapture = .{ .alloc = alloc };
    defer capture.deinit();
    var connection = capture.connection(909, false);
    try attach(&registry, host, &connection);
    try submit(&registry, &connection, id, "background snapshot request");
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    const root = host.backgrounds.foreground() orelse return error.MissingSnapshotRoot;
    const turn_id = root.owner.id;
    try std.testing.expect(root.workspace_capture.provenance.before_reference != null);
    _ = try host.detachTurn();
    held.release.set(io_mod.getIo());
    const response = try capture.wait();
    defer response.deinit();
    try std.testing.expect(response.value.object.get("error") == null);
    host.backgrounds.join();
    acp.reapRuntime(&host.runtime);
    host.runtime.workspace_capture.wait();
    var detail = try host.backgrounds.store.?.loadDetail(turn_id, alloc);
    defer detail.deinit();
    const record = detail.snapshot.turns[0];
    try std.testing.expect(record.before_checkpoint != null);
    try std.testing.expect(record.checkpoint != null);
    const before = try alloc.dupe(u8, record.before_checkpoint.?);
    defer alloc.free(before);
    const after = try alloc.dupe(u8, record.checkpoint.?);
    defer alloc.free(after);
    var canonical = try host.state().?.store.?.treeSnapshot(alloc, id);
    defer canonical.deinit();
    for (canonical.entries) |entry| {
        try std.testing.expect(entry.before_checkpoint == null);
        try std.testing.expect(entry.checkpoint == null);
    }
    try host.shutdown();
    const reopened = try session_host.SessionHost.load(alloc, cfg, .{ .session_id = id, .workspace_root = home.root, .environment = &home.environ });
    defer alloc.destroy(reopened);
    defer reopened.deinit();
    var restored = try reopened.backgrounds.store.?.loadDetail(turn_id, alloc);
    defer restored.deinit();
    try std.testing.expectEqualStrings(before, restored.snapshot.turns[0].before_checkpoint.?);
    try std.testing.expectEqualStrings(after, restored.snapshot.turns[0].checkpoint.?);
}

test "SessionHost attaching a third crew reader leaves existing cursors and notifications unchanged" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const Capture = struct {
        response: ResponseCapture,
        crew_events: usize = 0,

        const Prepared = struct { response: host_mod.PreparedSend, crew_event: bool };

        fn send(raw: *anyopaque, line: []const u8) host_mod.SendError!void {
            var prepared = try prepare(raw, line);
            prepared.commit();
        }

        fn prepare(raw: *anyopaque, line: []const u8) host_mod.SendError!host_mod.PreparedSend {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const parsed = std.json.parseFromSlice(std.json.Value, self.response.alloc, line, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.WriteFailed;
            defer parsed.deinit();
            const prepared = try self.response.alloc.create(Prepared);
            errdefer self.response.alloc.destroy(prepared);
            prepared.* = .{ .response = try ResponseCapture.prepare(&self.response, line), .crew_event = (RouteMatch{ .event_type = "crew" }).matches(parsed.value) };
            return .{ .frame = .{ .ctx = self, .token = prepared, .commit_fn = commit, .discard_fn = discard } };
        }

        fn commit(raw: *anyopaque, token: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const prepared: *Prepared = @ptrCast(@alignCast(token));
            if (prepared.crew_event) self.crew_events += 1;
            prepared.response.commit();
            self.response.alloc.destroy(prepared);
        }

        fn discard(raw: *anyopaque, token: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const prepared: *Prepared = @ptrCast(@alignCast(token));
            prepared.response.deinit();
            self.response.alloc.destroy(prepared);
        }

        fn connection(self: *@This(), id: u64) host_mod.Connection {
            return .{ .id = id, .info = .{ .kind = .desktop, .reirin = true, .locale = "en" }, .ctx = self, .send_fn = send, .prepare_fn = prepare, .close_fn = ResponseCapture.close };
        }
    };
    var second: Capture = .{ .response = .{ .alloc = alloc } };
    defer second.response.deinit();
    var second_connection = second.connection(402);
    client.host.connected(&second_connection);
    try requestAttach(&client.host.registry, &second_connection, client.session_id, home.root);
    var second_reply = try second.response.wait();
    defer second_reply.deinit();
    try std.testing.expect(second_reply.value.object.get("result").?.object.contains("crew"));
    const session = client.session();
    const before_seq = session.events.last_seq;
    const before_lines = client.lines.items.len;
    const before_second = second.crew_events;
    var third: Capture = .{ .response = .{ .alloc = alloc } };
    defer third.response.deinit();
    var third_connection = third.connection(403);
    client.host.connected(&third_connection);
    try requestAttach(&client.host.registry, &third_connection, client.session_id, home.root);
    var third_reply = try third.response.wait();
    defer third_reply.deinit();
    const crew = third_reply.value.object.get("result").?.object.get("crew").?.object;
    try expectFixedCrewEmployees(crew.get("employees").?.array.items);
    try std.testing.expect(crew.get("sampled_at_ms").?.integer > 0);
    try std.testing.expectEqual(before_seq, session.events.last_seq);
    try std.testing.expectEqual(before_lines, client.lines.items.len);
    try std.testing.expectEqual(before_second, second.crew_events);
    try std.testing.expectEqual(@as(usize, 0), third.crew_events);
}

test "SessionHost retains initialize ownership and captures negotiation per prompt across attached clients" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{ .{ .chunks = &.{"NEGOTIATED_RESPONSE"}, .content = "NEGOTIATED_RESPONSE" }, .{ .chunks = &.{"ORDINARY_RESPONSE"}, .content = "ORDINARY_RESPONSE" } });
    defer gateway.deinit();
    var held = HeldProvider{};
    held.install(&gateway);
    var first_capture = ResponseCapture{ .alloc = alloc, .expected_update_text = "NEGOTIATED_RESPONSE" };
    defer first_capture.deinit();
    var second_capture = ResponseCapture{ .alloc = alloc, .expected_update_text = "ORDINARY_RESPONSE" };
    defer second_capture.deinit();
    var first = first_capture.connection(701, true);
    var second = second_capture.connection(702, true);
    const service = try host_mod.Host.create(alloc, .{ .cfg = config(home.home, &gateway) });
    defer {
        held.release.set(io_mod.getIo());
        service.destroy();
    }
    const initialize = "{\"protocolVersion\":1,\"clientCapabilities\":{\"fs\":{\"readTextFile\":true,\"writeTextFile\":true},\"terminal\":true,\"elicitation\":{\"form\":{},\"url\":{}},\"libreirin\":{\"orchestration\":{\"version\":1}}}}";
    const borrowed = try alloc.dupe(u8, initialize);
    defer alloc.free(borrowed);
    try service.initializeConnection(&first, borrowed);
    service.connected(&first);
    @memset(borrowed, 'x');
    try std.testing.expectEqualStrings(initialize, first.initialize_params.?);
    try std.testing.expectError(error.AlreadyInitialized, service.initializeConnection(&first, "{\"protocolVersion\":1}"));
    const session = try service.registry.create(.{ .workspace_root = home.root, .environment = &home.environ, .initialize_params = first.initialize_params });
    try attach(&service.registry, session, &first);
    try std.testing.expect(session.runtime.client_fs_read and session.runtime.client_fs_write and session.runtime.client_terminal);
    try std.testing.expect(session.runtime.client_elicitation.form and session.runtime.client_elicitation.url);
    try submit(&service.registry, &first, session.id(), "NEGOTIATED_PROMPT");
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);

    try service.initializeConnection(&second, "{\"protocolVersion\":1}");
    service.connected(&second);
    // Direct attachment exercises the runtime boundary independently of the
    // standard plain-ACP exclusive session claim checked at registry admission.
    try attach(&service.registry, session, &second);
    const root = session.backgrounds.foreground() orelse return error.MissingForegroundRoot;
    const active: *acp.ActivePrompt = @ptrCast(@alignCast(root.context.?));
    try std.testing.expect(active.client_capabilities.orchestration);
    try std.testing.expect(active.client_capabilities.elicitation.form and active.client_capabilities.elicitation.url);
    service.message(&second, "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":7}}");
    {
        var request: std.Io.Writer.Allocating = .init(alloc);
        defer request.deinit();
        try std.json.Stringify.value(.{ .jsonrpc = "2.0", .method = "session/cancel", .params = .{ .sessionId = session.id() } }, .{}, &request.writer);
        service.message(&second, request.written());
    }
    try std.testing.expect(!held.cancel_flag.?.load(.acquire));
    held.release.set(io_mod.getIo());
    try first_capture.completedTurn(session);
    const negotiated = try std.json.parseFromSlice(std.json.Value, alloc, first_capture.response.?, .{});
    defer negotiated.deinit();
    const result = negotiated.value.object.get("result").?.object.get("_meta").?.object.get("reirin").?.object.get("orchestration").?.object.get("result").?;
    try std.testing.expectEqualStrings("NEGOTIATED_RESPONSE", result.object.get("finalText").?.string);
    try std.testing.expect(first_capture.saw_expected_update);

    try submit(&service.registry, &second, session.id(), "ORDINARY_PROMPT");
    try second_capture.completedTurn(session);
    const ordinary = try std.json.parseFromSlice(std.json.Value, alloc, second_capture.response.?, .{});
    defer ordinary.deinit();
    try std.testing.expect(ordinary.value.object.get("result").?.object.get("_meta") == null);
    try std.testing.expect(second_capture.saw_expected_update);
}

test "SessionRegistry correlates outbound replies to their original session and connection after selection changes" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var capture = ResponseCapture{ .alloc = alloc };
    defer capture.deinit();
    var unrelated_capture = ResponseCapture{ .alloc = alloc };
    defer unrelated_capture.deinit();
    var connection = capture.connection(711, true);
    var unrelated = unrelated_capture.connection(712, true);
    const service = try host_mod.Host.create(alloc, .{ .cfg = config(home.home, &gateway) });
    defer service.destroy();
    service.connected(&connection);
    service.connected(&unrelated);
    const first = try service.registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    try attach(&service.registry, first, &connection);
    try attach(&service.registry, first, &unrelated);
    const first_id = (try acp.beginOutboundRequest(&first.runtime, .elicitation, .{ .connection_id = connection.id, .writer = &first.runtime.writer })).?;
    const second = try service.registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    try attach(&service.registry, second, &connection);
    const second_id = (try acp.beginOutboundRequest(&second.runtime, .elicitation, .{ .connection_id = connection.id, .writer = &second.runtime.writer })).?;
    try std.testing.expect(first_id != second_id);
    const first_frame = try std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"action\":\"accept\"}}}}", .{first_id});
    defer alloc.free(first_frame);
    service.message(&unrelated, first_frame);
    try std.testing.expect(first.runtime.pending_outbound.get(first_id).?.response == null);
    service.message(&connection, first_frame);
    var first_response = acp.awaitOutboundResponse(&first.runtime, first_id, .elicitation) orelse return error.MissingCorrelatedResponse;
    defer first_response.deinit(alloc);
    try std.testing.expectEqualStrings("{\"action\":\"accept\"}", first_response.result_json.?);
    const second_frame = try std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"client declined\"}}}}", .{second_id});
    defer alloc.free(second_frame);
    service.message(&connection, second_frame);
    var second_response = acp.awaitOutboundResponse(&second.runtime, second_id, .elicitation) orelse return error.MissingCorrelatedResponse;
    defer second_response.deinit(alloc);
    try std.testing.expectEqualStrings("{\"code\":-32000,\"message\":\"client declined\"}", second_response.error_json.?);
    try std.testing.expectEqual(@as(usize, 0), first.runtime.pending_outbound.count());
    try std.testing.expectEqual(@as(usize, 0), second.runtime.pending_outbound.count());
}

test "SessionHost new and fork commands return complete navigable session snapshots" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .chunks = &.{"NAVIGATION_SOURCE_REPLY"}, .content = "NAVIGATION_SOURCE_REPLY" },
        .{ .chunks = &.{"NAVIGATION_HELD_REPLY"}, .content = "NAVIGATION_HELD_REPLY" },
    });
    defer gateway.deinit();
    const log_path = try std.fs.path.join(alloc, &.{ home.home, "navigation.jsonl" });
    defer alloc.free(log_path);
    const limits = [_]@import("../config/config_runtime.zig").context_limits.Override{.{ .name = .skill_chunk_bytes, .value = .{ .bytes = 111 } }};
    const directories = [_][]const u8{home.root};
    var cfg = config(home.home, &gateway);
    cfg.launch.model = "local/" ++ fixture_model;
    cfg.context_limit_overrides = &limits;
    cfg.additional_directories = &directories;
    cfg.saved_directories_suppressed = true;
    cfg.log_file = log_path;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const source = client.session();
    const Check = struct {
        fn outcome(client_value: *RouteClient, result: std.json.Value, source_id: []const u8, workspace: []const u8, expected_log_path: []const u8) !*session_host.SessionHost {
            try std.testing.expect(fieldEquals(result, "kind", "snapshot"));
            try std.testing.expect(fieldEquals(result, "snapshot_type", "session"));
            try std.testing.expect(result.object.get("text") == null);
            const value = result.object.get("snapshot").?;
            const id = value.object.get("session_id").?.string;
            try std.testing.expect(!std.mem.eql(u8, source_id, id));
            const target = client_value.host.registry.get(id) orelse return error.MissingNavigationTarget;
            var canonical: std.Io.Writer.Allocating = .init(client_value.alloc);
            defer canonical.deinit();
            try target.summary(&canonical.writer, null);
            const actual = try std.json.Stringify.valueAlloc(client_value.alloc, value, .{});
            defer client_value.alloc.free(actual);
            try std.testing.expectEqualStrings(canonical.written(), actual);
            try std.testing.expectEqualStrings(workspace, value.object.get("workspace_root").?.string);
            try std.testing.expectEqualStrings(fixture_model, value.object.get("model").?.string);
            try std.testing.expectEqualStrings("routes", target.environment.map().get(environment_key).?);
            try std.testing.expectEqualStrings(expected_log_path, target.environment.log_path.?);
            try std.testing.expectEqualStrings("local/" ++ fixture_model, target.runtime.cfg.launch.model.?);
            try std.testing.expectEqual(@as(usize, 111), target.runtime.context_limits.skill_chunk_bytes.effectiveBytes());
            try std.testing.expectEqualStrings(workspace, target.runtime.cfg.additional_directories[0]);
            try std.testing.expect(target.runtime.cfg.saved_directories_suppressed);
            var draft = try target.drafts.?.snapshot(client_value.alloc);
            defer draft.deinit();
            try std.testing.expectEqualStrings("", draft.draft.text);
            try std.testing.expectEqual(@as(usize, 0), target.backgrounds.liveness().queued);
            return target;
        }
    };
    const first_turn = (try client.submitText("NAVIGATION_SOURCE_PROMPT", "prompt")).?;
    defer alloc.free(first_turn);
    var first_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = first_turn, .outcome = "completed" });
    defer first_finished.deinit();
    var tree = try client.call("_reirin/session/tree", .{ .session_id = client.session_id });
    defer tree.deinit();
    const entry_id = tree.result().object.get("selected").?.integer;
    try std.testing.expect(entry_id > 0);
    const line = try std.fmt.allocPrint(alloc, "/fork {d}", .{entry_id});
    defer alloc.free(line);
    var forked = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = line });
    defer forked.deinit();
    const fork_target = try Check.outcome(client, forked.result(), client.session_id, home.root, log_path);
    try std.testing.expect(fork_target.state().?.session_rt.agent.history.items.len != 0);
    var attached = try client.call("_reirin/session/attach", .{ .session_id = fork_target.id() });
    defer attached.deinit();
    try std.testing.expectEqualStrings(fork_target.id(), attached.result().object.get("snapshot").?.object.get("session").?.object.get("session_id").?.string);
    var hold: HeldProvider = .{};
    hold.install(&gateway);
    defer hold.release.set(io_mod.getIo());
    const held_turn = (try client.submitText("NAVIGATION_HELD_PROMPT", "prompt")).?;
    defer alloc.free(held_turn);
    try hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    try std.testing.expect(try client.submitText("NAVIGATION_QUEUED_PROMPT", "follow_up") == null);
    var response = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/new" });
    defer response.deinit();
    _ = try Check.outcome(client, response.result(), client.session_id, home.root, log_path);
    try std.testing.expect(!hold.cancel_flag.?.load(.acquire));
    try std.testing.expect(source == client.host.registry.get(client.session_id).?);
    source.cancel();
    hold.release.set(io_mod.getIo());
    var cancelled = try client.wait(.{ .event_type = "turn_finished", .turn_id = held_turn, .outcome = "cancelled" });
    defer cancelled.deinit();
}

fn snapshotVisionCapabilities(_: []const u8) @import("../config/model_capabilities.zig").Capabilities {
    return .{ .supports_tool_use = true, .supports_vision = true, .image_input_support = .native, .context_window = 200_000 };
}

test "SessionHost repeated image commands retain attachment provenance reject invalid reads and submit every image without recall history" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"both images"}, .content = "both images" }});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider(), .fallback_model_capabilities_fn = snapshotVisionCapabilities };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const host = client.session();
    const png_size = try std.base64.standard.Decoder.calcSizeForSlice(snapshot_png);
    const png = try alloc.alloc(u8, png_size);
    defer alloc.free(png);
    try std.base64.standard.Decoder.decode(png, snapshot_png);
    try home.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/first.png", .data = png });
    try home.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/second.png", .data = png });
    try home.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/not-image.png", .data = "not an image" });
    const draft = &host.drafts.?;
    _ = try draft.update(0, "describe both images", &.{}, &.{}, null, null);
    const first = try @import("command_runtime.zig").execute(.desktop, host, alloc, .en, "/image first.png");
    defer alloc.free(first);
    var first_draft = try draft.snapshot(alloc);
    defer first_draft.deinit();
    const first_blob = first_draft.draft.attachments[0].blob_id;
    try std.testing.expectError(error.FileNotFound, @import("command_runtime.zig").execute(.desktop, host, alloc, .en, "/image missing.png"));
    try std.testing.expectError(error.UnsupportedImageType, @import("command_runtime.zig").execute(.desktop, host, alloc, .en, "/image not-image.png"));
    {
        const active = host.state().?;
        const prior_mode = active.permission_mode;
        const prior_rules = active.permission_rules;
        active.permission_rules = .{ .rules = try @import("../shared/types.zig").dupePermissionRuleSlice(alloc, &.{.{ .permission = @constCast("read_file"), .pattern = @constCast("second.png"), .action = .deny }}) };
        active.permission_mode = .ask;
        defer {
            active.permission_rules.deinit(alloc);
            active.permission_rules = prior_rules;
            active.permission_mode = prior_mode;
        }
        const denied = @import("command_runtime.zig").execute(.desktop, host, alloc, .en, "/image second.png");
        defer if (denied) |unexpected| alloc.free(unexpected) else |_| {};
        try std.testing.expectError(error.CheckpointPermissionDenied, denied);
    }
    var rejected = try draft.snapshot(alloc);
    defer rejected.deinit();
    try std.testing.expectEqual(first_draft.draft.revision, rejected.draft.revision);
    try std.testing.expectEqual(@as(usize, 1), rejected.draft.attachments.len);
    try std.testing.expectEqualStrings(first_blob, rejected.draft.attachments[0].blob_id);
    const second = try @import("command_runtime.zig").execute(.desktop, host, alloc, .en, "/image second.png");
    defer alloc.free(second);
    var ready = try draft.snapshot(alloc);
    defer ready.deinit();
    try std.testing.expectEqualStrings("describe both images", ready.draft.text);
    try std.testing.expectEqual(@as(usize, 2), ready.draft.attachments.len);
    try std.testing.expectEqualStrings(first_blob, ready.draft.attachments[0].blob_id);
    try std.testing.expect(!std.mem.eql(u8, first_blob, ready.draft.attachments[1].blob_id));
    // Source deletion cannot invalidate host-owned blobs or accepted snapshots.
    try home.tmp.dir.deleteFile(io_mod.getIo(), "workspace/first.png");
    try home.tmp.dir.deleteFile(io_mod.getIo(), "workspace/second.png");
    var accepted = try client.call("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = ready.draft.revision, .mode = "prompt" });
    defer accepted.deinit();
    const turn_id = accepted.result().object.get("turn_id").?.string;
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn_id, .outcome = "completed" });
    defer finished.deinit();
    host.backgrounds.join();
    const history = host.state().?.session_rt.agent.history.items;
    try std.testing.expectEqual(@as(usize, 1), history.len);
    try std.testing.expectEqual(@as(usize, 2), history[0].assistant.user.images.len);
    try std.testing.expectEqual(@as(usize, 1), history[0].assistant.user.images[0].id);
    try std.testing.expectEqual(@as(usize, 2), history[0].assistant.user.images[1].id);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, gateway.request_bodies.items[0], "data:image/png;base64,"));
    var empty = try draft.snapshot(alloc);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.draft.attachments.len);
    // Main records every accepted slash command, whatever its outcome
    // (input_submit_runtime recordAcceptedSlashCommandHistory), deduplicating
    // the repeated `/image second.png`; the image-bearing prompt is never recall.
    var recall = try client.call("_reirin/history/list", .{ .workspace_root = home.root });
    defer recall.deinit();
    try expectPromptRecall(recall.result(), &.{ "/image first.png", "/image missing.png", "/image not-image.png", "/image second.png" });
    var loaded = try host.state().?.store.?.loadReadOnly(alloc, host.id());
    defer loaded.deinit(alloc);
    for (loaded.history[0].assistant.user.images) |image| try std.Io.Dir.accessAbsolute(io_mod.getIo(), image.snapshot_path.?, .{});
    var visible = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer visible.deinit();
    const blocks = visible.result().object.get("snapshot").?.object.get("blocks").?.array.items;
    var image_id: ?[]const u8 = null;
    for (blocks) |block| {
        if (!fieldEquals(block, "kind", "user")) continue;
        const images = block.object.get("images").?.array.items;
        if (images.len != 0) image_id = images[0].object.get("blob_id").?.string;
    }
    const id = image_id orelse return error.MissingSnapshotImage;
    try std.testing.expect(std.mem.startsWith(u8, id, "image-"));
    var own = try client.call("_reirin/blob/get", .{ .blob_id = id, .offset = 0, .length = png.len });
    defer own.deinit();
    try std.testing.expectEqualStrings(snapshot_png, own.result().object.get("data_b64").?.string);
    try std.testing.expect(own.result().object.get("eof").?.bool);
    var foreign: RouteClient = .{ .alloc = alloc, .host = client.host, .connection = undefined };
    defer foreign.clearLines();
    foreign.connection = .{ .id = 1402, .info = .{ .kind = .desktop, .reirin = true, .locale = "en" }, .ctx = &foreign, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    client.host.connected(&foreign.connection);
    defer client.host.disconnected(&foreign.connection);
    var denied = try foreign.request("_reirin/blob/get", .{ .blob_id = id, .offset = 0, .length = png.len });
    defer denied.deinit();
    try std.testing.expect(denied.parsed.value.object.get("error") != null);
    var joined = try foreign.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer joined.deinit();
    var authorized = try foreign.call("_reirin/blob/get", .{ .blob_id = id, .offset = 4, .length = 5 });
    defer authorized.deinit();
    var expected: [8]u8 = undefined;
    try std.testing.expectEqualStrings(std.base64.standard.Encoder.encode(&expected, png[4..9]), authorized.result().object.get("data_b64").?.string);
    try std.testing.expect(!authorized.result().object.get("eof").?.bool);
    var detached = try foreign.call("_reirin/session/detach", .{ .session_id = client.session_id });
    defer detached.deinit();
    var no_authority = try foreign.request("_reirin/blob/get", .{ .blob_id = id, .offset = 0, .length = png.len });
    defer no_authority.deinit();
    try std.testing.expect(no_authority.parsed.value.object.get("error") != null);
    var no_path = try client.request("_reirin/blob/get", .{ .blob_id = "image-../../first.png", .offset = 0, .length = png.len });
    defer no_path.deinit();
    try std.testing.expect(no_path.parsed.value.object.get("error") != null);
}

test "SessionHost image preparation releases every allocation and attempted snapshot on OOM" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var registry = try registry_mod.Registry.init(alloc, config(home.home, &gateway));
    defer registry.deinit();
    const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    const params = "{\"prompt\":[{\"type\":\"text\",\"text\":\"two\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"" ++ snapshot_png ++ "\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"" ++ snapshot_png ++ "\"}]}";
    var counting = std.testing.FailingAllocator.init(alloc, .{});
    var counted = try @import("engine/prompt.zig").prepareHostedInput(counting.allocator(), host.state().?, params);
    counted.deinit(counting.allocator());
    const allocations = counting.alloc_index;
    try std.testing.expectEqual(@as(usize, 0), try snapshotImageFiles(host));
    for (0..allocations) |index| {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index });
        if (@import("engine/prompt.zig").prepareHostedInput(failing.allocator(), host.state().?, params)) |value| {
            var prepared = value;
            prepared.deinit(failing.allocator());
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expectEqual(@as(usize, 0), try snapshotImageFiles(host));
    }
}

test "SessionHost transfers image ownership only across a durable history acceptance and preserves summary" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    // An unaccepted finish latches its root failed (see "host unaccepted durable
    // finish stops the suffix"), so acceptance is proven on a fresh session.
    for ([_]bool{ true, false }) |reject| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        var gateway = support.FakeGateway.init(alloc, &.{});
        defer gateway.deinit();
        var registry = try registry_mod.Registry.init(alloc, config(home.home, &gateway));
        defer registry.deinit();
        const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
        var input = try @import("engine/prompt.zig").prepareHostedInput(alloc, host.state().?, "{\"prompt\":" ++ snapshot_image_blocks ++ "}");
        defer input.deinit(alloc);
        const path = try alloc.dupe(u8, input.images[0].snapshot_path.?);
        defer alloc.free(path);
        const root = try host.backgrounds.prepare(.{ .request = input.text, .images = input.images, .base_state = host.state().? });
        defer host.backgrounds.discard(root);
        try root.setRecoveryCheckpoint(root.checkpoint.?);
        input.retainImageSnapshots();
        const summary: @import("../shared/types.zig").TurnSummary = .{ .started_at_ms = 100, .completed_at_ms = 250, .turn_duration_ms = 150, .token_progress = .{ .input_tokens = 2, .output_tokens = 3 } };
        const turn: @import("../shared/types.zig").HistoryTurn = .{ .assistant = .{ .user = .{ .text = input.text, .images = input.images }, .assistant = @constCast("done"), .execution = .{ .turn_summary = summary } } };
        if (reject) {
            var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
            host.backgrounds.alloc = failing.allocator();
            const rejected = root.appendHistoryTurn(turn);
            host.backgrounds.alloc = alloc;
            try std.testing.expectError(error.OutOfMemory, rejected);
            try std.testing.expectEqual(@as(usize, 0), host.state().?.session_rt.agent.history.items.len);
            try std.testing.expect(!root.owner.history_committed);
            try std.testing.expect(root.checkpoint != null);
            try std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{});
            try std.testing.expectError(error.TurnFinalizationDeliveryFailed, root.appendHistoryTurn(turn));
            continue;
        }
        try root.appendHistoryTurn(turn);
        try std.testing.expect(root.owner.history_committed);
        try std.testing.expect(root.checkpoint == null);
        try std.testing.expectEqual(summary, @import("../shared/types.zig").historyTurnSummary(host.state().?.session_rt.agent.history.items[0]).?);
        var loaded = try host.state().?.store.?.loadReadOnly(alloc, host.id());
        defer loaded.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), loaded.history.len);
        try std.testing.expectEqual(@as(usize, 1), loaded.history[0].assistant.user.images.len);
        try std.Io.Dir.accessAbsolute(io_mod.getIo(), loaded.history[0].assistant.user.images[0].snapshot_path.?, .{});
    }
}

test "SessionHost submits image command near misses and missing paths as literal prompt text" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{ "describe [Image #1]/image", "/imaginary missing.png", "missing.png", "/does/not/exist.png", "/Users/example/project/notes.txt please inspect" };
    for (cases) |text| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "literal" }});
        defer gateway.deinit();
        var registry = try registry_mod.Registry.init(alloc, config(home.home, &gateway));
        defer registry.deinit();
        const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
        var blocks: std.Io.Writer.Allocating = .init(alloc);
        defer blocks.deinit();
        try std.json.Stringify.value(&.{.{ .type = "text", .text = text }}, .{}, &blocks.writer);
        try snapshotSubmit(&registry, host, blocks.written(), false, false);
        const user = host.state().?.session_rt.agent.history.items[0].assistant.user;
        try std.testing.expectEqualStrings(text, user.text);
        try std.testing.expectEqual(@as(usize, 0), user.images.len);
        try std.testing.expectEqual(@as(usize, 0), try snapshotImageFiles(host));
    }
}

fn expectSessionSnapshotTitle(host: *session_host.SessionHost, locale: @import("../i18n/i18n.zig").Locale, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    const snapshot = try host.snapshot(alloc, locale);
    defer alloc.free(snapshot);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, snapshot, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(expected, parsed.value.object.get("session").?.object.get("title").?.string);
}

test "SessionHost rename validates exact titles and persists metadata without fallback-name localization" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const host = client.session();
    var renamed = try client.call("_reirin/session/rename", .{ .session_id = client.session_id, .title = "  deploy pipeline fix  " });
    defer renamed.deinit();
    try expectSessionSnapshotTitle(host, .ja, "deploy pipeline fix");
    const before = host.state().?.session_rt.agent.history.items.len;
    for ([_][]const u8{ "  ", "bad\ttitle", "bad\x07title", "bad\x7ftitle", "x" ** 241 }) |title| {
        try expectResumeRouteError(client, "_reirin/session/rename", .{ .session_id = client.session_id, .title = title }, "invalid_params");
        try expectSessionSnapshotTitle(host, .en, "deploy pipeline fix");
    }
    try std.testing.expectEqual(before, host.state().?.session_rt.agent.history.items.len);
    const writable = &host.state().?.writable.?;
    var metadata_file = try writable.log.dir.dir.openFile(io_mod.getIo(), "session.json", .{});
    defer metadata_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &metadata_file, @import("../session/session_codec.zig").max_session_metadata_bytes);
    defer alloc.free(bytes);
    var metadata = try @import("../session/session_codec.zig").decodeSessionMetadata(alloc, bytes);
    defer metadata.deinit();
    try std.testing.expectEqualStrings("deploy pipeline fix", metadata.value.title.?);
    try std.testing.expectError(error.FileNotFound, writable.log.dir.dir.statFile(io_mod.getIo(), "display.json", .{}));
    try std.testing.expectError(error.FileNotFound, host.state().?.store.?.canonical_root.sessions.?.dir.statFile(io_mod.getIo(), "index.json", .{}));
    for ([_][]const u8{ "Untitled session", "Image session" }) |title| {
        var literal = try client.call("_reirin/session/rename", .{ .session_id = client.session_id, .title = title });
        defer literal.deinit();
        for ([_]@import("../i18n/i18n.zig").Locale{ .en, .zh, .ja }) |locale| try expectSessionSnapshotTitle(host, locale, title);
        var listed = try client.call("_reirin/session/list", .{ .workspace_root = home.root });
        defer listed.deinit();
        var matched = false;
        for (listed.result().object.get("sessions").?.array.items) |summary| {
            if (!fieldEquals(summary, "session_id", client.session_id)) continue;
            try std.testing.expectEqualStrings(title, summary.object.get("title").?.string);
            matched = true;
        }
        try std.testing.expect(matched);
    }
}

test "SessionHost title generation preserves user names and control-safe presentation" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const host = client.session();
    try commitResumeSession(host, "original\x07 user\x7f prompt");
    try host.refreshTitle();
    try expectSessionSnapshotTitle(host, .en, "original user prompt");
    const generation = @import("../session/session_title_generation.zig");
    try std.testing.expect(try generation.installGeneratedTitle(alloc, &host.state().?.writable.?, host.state().?.session_rt.agent.history.items, "Generated conversation title"));
    try host.refreshTitle();
    try expectSessionSnapshotTitle(host, .ja, "Generated conversation title");
    var renamed = try client.call("_reirin/session/rename", .{ .session_id = client.session_id, .title = "My custom title" });
    defer renamed.deinit();
    try std.testing.expect(!try generation.installGeneratedTitle(alloc, &host.state().?.writable.?, host.state().?.session_rt.agent.history.items, "Must not replace user title"));
    try host.refreshTitle();
    try expectSessionSnapshotTitle(host, .zh, "My custom title");
}

test "SessionHost image-only and untitled fallbacks retain provenance across cold list and resume" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const host = client.session();
    const metadata = @import("../session/session_display_metadata.zig");
    for ([_]@import("../i18n/i18n.zig").Locale{ .en, .zh, .ja }) |locale| {
        try expectSessionSnapshotTitle(host, locale, metadata.displayTitle(locale, .{ .text = metadata.fallback_title, .origin = .untitled_fallback }));
    }
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR42mNkAAAAAgAB4iG8MwAAAABJRU5ErkJggg==";
    const image_bytes = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(png_b64));
    defer alloc.free(image_bytes);
    try std.base64.standard.Decoder.decode(image_bytes, png_b64);
    var images = [_]@import("../shared/types.zig").ImageAttachment{.{ .id = 1, .path = @constCast("clipboard.png"), .media_type = @constCast("image/png"), .inline_data = image_bytes }};
    {
        // An image-only prompt carries its placeholder text; the durable log rejects empty user text.
        const root = try host.backgrounds.prepare(.{ .request = "[Image #1]", .base_state = host.state().? });
        defer host.backgrounds.discard(root);
        try root.appendHistoryTurn(.{ .assistant = .{ .user = .{ .text = @constCast("[Image #1]"), .images = &images }, .assistant = @constCast("Image description") } });
    }
    try host.refreshTitle();
    for ([_]@import("../i18n/i18n.zig").Locale{ .en, .zh, .ja }) |locale| {
        try expectSessionSnapshotTitle(host, locale, metadata.displayTitle(locale, .{ .text = metadata.image_title, .origin = .image_fallback }));
    }
    try std.testing.expect((try host.state().?.writable.?.conversationTitle(alloc)) == null);
    var semantic: std.Io.Writer.Allocating = .init(alloc);
    defer semantic.deinit();
    try host.summary(&semantic.writer, null);
    client.connection.info.locale = "ja";
    const localized = (try client.host.localizeEvent(&client.connection, alloc, semantic.written())).?;
    defer alloc.free(localized);
    const event_summary = try std.json.parseFromSlice(std.json.Value, alloc, localized, .{});
    defer event_summary.deinit();
    try std.testing.expectEqualStrings(metadata.displayTitle(.ja, .{ .text = metadata.image_title, .origin = .image_fallback }), event_summary.value.object.get("title").?.string);
    var detached = try client.call("_reirin/session/detach", .{ .session_id = client.session_id });
    defer detached.deinit();
    try client.host.registry.parkIdle(1000);
    try client.host.registry.parkIdle(1000 + registry_mod.park_after_ms);
    try std.testing.expect(client.host.registry.get(client.session_id) == null);
    client.connection.info.locale = "ja";
    var listed = try client.call("_reirin/session/list", .{ .workspace_root = home.root });
    defer listed.deinit();
    try std.testing.expectEqualStrings(metadata.displayTitle(.ja, .{ .text = metadata.image_title, .origin = .image_fallback }), listed.result().object.get("sessions").?.array.items[0].object.get("title").?.string);
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id, .workspace_root = home.root });
    defer attached.deinit();
    try std.testing.expectEqualStrings(metadata.displayTitle(.ja, .{ .text = metadata.image_title, .origin = .image_fallback }), attached.result().object.get("snapshot").?.object.get("session").?.object.get("title").?.string);
}

test "SessionHost repeated image command allocation failures retain earlier draft attachments" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    try home.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/image.png", .data = "\x89PNG\r\n\x1a\nimage" });
    const host = client.session();
    const initial = try @import("command_runtime.zig").execute(.desktop, host, alloc, .en, "/image image.png");
    defer alloc.free(initial);
    var before = try host.drafts.?.snapshot(alloc);
    defer before.deinit();
    var counting = std.testing.FailingAllocator.init(alloc, .{});
    const counted = try @import("command_runtime.zig").execute(.desktop, host, counting.allocator(), .en, "/image image.png");
    counting.allocator().free(counted);
    const allocations = counting.alloc_index;
    for (0..allocations) |index| {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index });
        if (@import("command_runtime.zig").execute(.desktop, host, failing.allocator(), .en, "/image image.png")) |result| {
            failing.allocator().free(result);
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        var current = try host.drafts.?.snapshot(alloc);
        defer current.deinit();
        try std.testing.expectEqualStrings(before.draft.attachments[0].blob_id, current.draft.attachments[0].blob_id);
        var bytes = try host.blobs.?.getVerified(alloc, current.draft.attachments[0].blob_id);
        defer bytes.deinit(alloc);
        try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\nimage", bytes.bytes);
    }
}

test "SessionHost rejected model selection and post acknowledgement cancellation preserve image draft provenance" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"held image answer"}, .content = "held image answer" }});
    defer gateway.deinit();
    var held: HeldProvider = .{};
    held.install(&gateway);
    var cfg = config(home.home, &gateway);
    cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider(), .fallback_model_capabilities_fn = snapshotVisionCapabilities };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    const host = client.session();
    const png_size = try std.base64.standard.Decoder.calcSizeForSlice(snapshot_png);
    const png = try alloc.alloc(u8, png_size);
    defer alloc.free(png);
    try std.base64.standard.Decoder.decode(png, snapshot_png);
    try home.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/image.png", .data = png });
    _ = try host.drafts.?.update(0, "restore this image prompt", &.{}, &.{}, null, null);
    const attached = try @import("command_runtime.zig").execute(.desktop, host, alloc, .en, "/image image.png");
    defer alloc.free(attached);
    var ready = try host.drafts.?.snapshot(alloc);
    defer ready.deinit();
    var accepted = try client.call("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = ready.draft.revision, .mode = "prompt" });
    defer accepted.deinit();
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    // A queued composer edit is independent from the already-admitted root.
    var pending = try host.drafts.?.snapshot(alloc);
    defer pending.deinit();
    _ = try host.drafts.?.update(pending.draft.revision, "next draft", ready.draft.attachments, &.{}, null, null);
    var before_model = try host.drafts.?.snapshot(alloc);
    defer before_model.deinit();
    // The profile selects no provider for the bare model, so selection is
    // rejected before any write. A running root alone does not reject /model:
    // it defers (see "deferred model selection preserves held roots").
    try std.testing.expectError(error.InvalidParams, @import("command_runtime.zig").execute(.desktop, host, alloc, .en, "/model different-model"));
    var unchanged = try host.drafts.?.snapshot(alloc);
    defer unchanged.deinit();
    try std.testing.expectEqual(before_model.draft.revision, unchanged.draft.revision);
    try std.testing.expectEqualStrings(ready.draft.attachments[0].blob_id, unchanged.draft.attachments[0].blob_id);
    // Restoration never overwrites the newer draft. Its blob remains available
    // even when finalization deletes the admitted root's private image snapshot.
    var restored = try host.cancelWithDraft(alloc);
    defer if (restored) |*value| value.deinit();
    try std.testing.expect(restored == null);
    held.release.set(io_mod.getIo());
    host.backgrounds.join();
    acp.reapRuntime(&host.runtime);
    var current = try host.drafts.?.snapshot(alloc);
    defer current.deinit();
    try std.testing.expectEqualStrings("next draft", current.draft.text);
    try std.testing.expectEqualStrings(ready.draft.attachments[0].blob_id, current.draft.attachments[0].blob_id);
    var retained = try host.blobs.?.getVerified(alloc, current.draft.attachments[0].blob_id);
    defer retained.deinit(alloc);
    try std.testing.expectEqualSlices(u8, png, retained.bytes);
    // Accepted slash commands are recall, as in main; the image prompt is not.
    var recall = try client.call("_reirin/history/list", .{ .workspace_root = home.root });
    defer recall.deinit();
    try expectPromptRecall(recall.result(), &.{ "/image image.png", "/model different-model" });
}

test "SessionHost new retains captured process handles and replay after the source parks" {
    try test_tier.requireSlow();
    if (comptime @import("builtin").os.tag == .wasi or @import("builtin").os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "captured shell navigation requires POSIX");
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const source = client.session();
    const managed = @import("../execution/managed_execution.zig");
    const command_admission = @import("../permissions/command_admission.zig");
    var input: managed.StartCapturedInput = .{
        .execution_id = "navigation-retained-process",
        .command = "i=0; while [ $i -lt 100 ]; do printf 'navigation-%03d\\n' \"$i\"; i=$((i+1)); done",
        .cwd = home.root,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 64,
        .timeout_ms = 2_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    input.authority = .{ .shell_allowed = .{
        .fingerprint = command_admission.AdmissionFingerprint.init(.{
            .command = input.command,
            .resolved_cwd = input.cwd,
            .target_os = @import("builtin").os.tag,
            .environment = input.environment,
        }),
        .source = .yolo,
    } };
    const runtime = source.runtime.managedExecutions();
    var started = start: {
        var binding = source.environment.bind();
        defer binding.deinit();
        break :start try runtime.startCaptured(alloc, input);
    };
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    var completed = try runtime.wait(alloc, input.execution_id, 2_000, null);
    defer completed.deinit(alloc);
    try std.testing.expect(completed.snapshot.state == .completed);
    try std.testing.expect(completed.snapshot.output_truncated);
    const handle = completed.snapshot.output_file orelse return error.MissingNavigationReplay;
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);
    {
        var response = try client.call("_reirin/command/execute", .{ .session_id = source.id(), .line = "/new" });
        defer response.deinit();
        try std.testing.expect(fieldEquals(response.result(), "kind", "snapshot"));
        try std.testing.expect(fieldEquals(response.result(), "snapshot_type", "session"));
        const id = response.result().object.get("snapshot").?.object.get("session_id").?.string;
        const target = client.host.registry.get(id) orelse return error.MissingNavigationTarget;
        var attached = try client.call("_reirin/session/attach", .{ .session_id = id });
        defer attached.deinit();
        var detached = try client.call("_reirin/session/detach", .{ .session_id = source.id() });
        defer detached.deinit();
        try source.park();
        try std.testing.expect(source.state() == null);
        const retained = target.runtime.managedExecutions();
        try std.testing.expect((retained.stateFor(input.execution_id) orelse return error.MissingRetainedProcess) == .completed);
        var reader = try @import("../session/command_replay_store.zig").Reader.openEphemeralHandle(alloc, retained.replayStore(), handle);
        defer reader.deinit();
        var replay: std.ArrayList(u8) = .empty;
        defer replay.deinit(alloc);
        while (try reader.next(alloc)) |frame| {
            defer alloc.free(frame.payload);
            try replay.appendSlice(alloc, frame.payload);
        }
        try std.testing.expect(std.mem.find(u8, replay.items, "navigation-000") != null);
        try std.testing.expect(std.mem.find(u8, replay.items, "navigation-099") != null);
    }
}

test "SessionHost reattaching a parked session from a client shares that client's process handles" {
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const source = client.session();
    const source_id = try alloc.dupe(u8, source.id());
    defer alloc.free(source_id);
    var created = try client.call("_reirin/command/execute", .{ .session_id = source_id, .line = "/new" });
    defer created.deinit();
    const target_id = created.result().object.get("snapshot").?.object.get("session_id").?.string;
    const target = client.host.registry.get(target_id) orelse return error.MissingNavigationTarget;
    var attached = try client.call("_reirin/session/attach", .{ .session_id = target_id });
    defer attached.deinit();
    var detached = try client.call("_reirin/session/detach", .{ .session_id = source_id });
    defer detached.deinit();
    try source.park();
    try std.testing.expect(source.state() == null);
    var reattached = try client.call("_reirin/session/attach", .{ .session_id = source_id });
    defer reattached.deinit();
    try std.testing.expect(source.state() != null);
    try std.testing.expect(source.runtime.managed_executions.? == target.runtime.managed_executions.?);
}

/// Runs `action` on its own thread; `settled` waits briefly for it to return.
/// A false result means the action is still blocked behind the caller.
const BlockedAction = struct {
    session: *session_host.SessionHost,
    action: *const fn (*session_host.SessionHost) void,
    done: std.Io.Event = .unset,
    thread: ?std.Thread = null,

    fn start(self: *BlockedAction) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *BlockedAction) void {
        self.action(self.session);
        self.done.set(io_mod.getIo());
    }

    fn settled(self: *BlockedAction) bool {
        self.done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(20) } }) catch return false;
        return true;
    }

    fn join(self: *BlockedAction) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};

fn openTestConfirmation(session: *session_host.SessionHost) void {
    var payload = std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"prompt\":\"Snapshot race\"}", .{}) catch unreachable;
    defer payload.deinit();
    _ = session.interactions.open(.{ .kind = .confirm, .title = .{ .literal = "Snapshot race" }, .payload = payload.value }) catch unreachable;
}

fn snapshotEventSeq(session: *session_host.SessionHost, event_type: []const u8) ?u64 {
    session.mutex.lockUncancelable(io_mod.getIo());
    defer session.mutex.unlock(io_mod.getIo());
    const entries = session.events.replay(0).events;
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        if (fieldEquals(entries[index].event, "type", event_type)) return entries[index].seq;
    }
    return null;
}

test "SessionHost snapshot interactions agree with its event cutoff when a decision opens or resolves concurrently" {
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    for ([_]bool{ true, false }) |opening| {
        if (!opening) openTestConfirmation(session);
        const resolved_id = if (opening) null else blk: {
            const pending = try session.interactions.pendingJson(alloc);
            defer alloc.free(pending);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, pending, .{});
            defer parsed.deinit();
            break :blk try alloc.dupe(u8, parsed.value.array.items[0].object.get("interaction_id").?.string);
        };
        defer if (resolved_id) |id| alloc.free(id);
        // The interleaving the review found: the decision changes after the
        // snapshot samples interactions but before it reads the cutoff.
        const Race = struct {
            var id: ?[]const u8 = null;
            fn cancel(target: *session_host.SessionHost) void {
                target.interactions.cancel(7, id.?) catch unreachable;
            }
            fn hook(raw: *anyopaque, target: *session_host.SessionHost) void {
                const action: *BlockedAction = @ptrCast(@alignCast(raw));
                std.debug.assert(action.session == target);
                action.start() catch unreachable;
                _ = action.settled();
            }
        };
        Race.id = resolved_id;
        var action: BlockedAction = .{ .session = session, .action = if (opening) openTestConfirmation else Race.cancel };
        session.snapshot_sampled_hook = .{ .ctx = &action, .run = Race.hook };
        const bytes = session.snapshot(alloc, .en);
        session.snapshot_sampled_hook = null;
        action.join();
        const snapshot = try bytes;
        defer alloc.free(snapshot);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, snapshot, .{});
        defer parsed.deinit();
        const cutoff: u64 = @intCast(parsed.value.object.get("seq").?.integer);
        const listed = parsed.value.object.get("interactions").?.array.items.len;
        if (opening) {
            // Absent from the snapshot means the client still receives the opening.
            const opened = snapshotEventSeq(session, "interaction_opened").?;
            try std.testing.expectEqual(@as(usize, 0), listed);
            try std.testing.expect(opened > cutoff);
        } else {
            // Present in the snapshot means the client still receives the resolution.
            const resolved = snapshotEventSeq(session, "interaction_resolved").?;
            try std.testing.expectEqual(@as(usize, 2), listed);
            try std.testing.expect(resolved > cutoff);
        }
    }
}

test "SessionHost replay decides eligibility and delivers under publication" {
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    const since = blk: {
        session.mutex.lockUncancelable(io_mod.getIo());
        defer session.mutex.unlock(io_mod.getIo());
        break :blk session.events.last_seq;
    };
    try session.publish(.{ .type = "notice", .level = "info", .text = "retained" });
    const conn: session_host.Connection = .{ .id = client.connection.id, .ctx = &client.connection, .send_fn = struct {
        fn send(raw: ?*anyopaque, line: []const u8) !void {
            const connection: *host_mod.Connection = @ptrCast(@alignCast(raw.?));
            try connection.send_fn(connection.ctx, line);
        }
    }.send, .prepare_fn = struct {
        fn prepare(raw: ?*anyopaque, line: []const u8) !host_mod.PreparedSend {
            const connection: *host_mod.Connection = @ptrCast(@alignCast(raw.?));
            return connection.prepare_fn(connection.ctx, line);
        }
    }.prepare };
    // A publisher racing the acknowledgement must land after every replayed
    // event, and cannot evict the ring between eligibility and delivery.
    const Publisher = struct {
        fn publish(target: *session_host.SessionHost) void {
            target.publish(.{ .type = "notice", .level = "info", .text = "live" }) catch unreachable;
        }
    };
    var publisher: BlockedAction = .{ .session = session, .action = Publisher.publish };
    const Acknowledge = struct {
        client: *RouteClient,
        publisher: *BlockedAction,
        published_first: bool = false,
        pub fn send(self: *@This()) !void {
            try self.client.connection.send_fn(self.client.connection.ctx, "{\"replay\":\"acknowledged\"}");
            try self.publisher.start();
            self.published_first = self.publisher.settled();
        }
    };
    var acknowledge: Acknowledge = .{ .client = client, .publisher = &publisher };
    const before = acpCapturedLineCount(client);
    const replayed = session.replay(conn, since, &acknowledge);
    publisher.join();
    try std.testing.expect(try replayed);
    try std.testing.expect(!acknowledge.published_first);
    client.mutex.lockUncancelable(io_mod.getIo());
    defer client.mutex.unlock(io_mod.getIo());
    const lines = client.lines.items[before..];
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqualStrings("{\"replay\":\"acknowledged\"}", lines[0]);
    try std.testing.expect(std.mem.find(u8, lines[1], "retained") != null);
    try std.testing.expect(std.mem.find(u8, lines[2], "live") != null);
}

test "SessionHost replay of an evicted cursor sends nothing and asks for a snapshot" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    const stale = blk: {
        session.mutex.lockUncancelable(io_mod.getIo());
        defer session.mutex.unlock(io_mod.getIo());
        const cursor = session.events.last_seq;
        // An oversized event is live-only and advances the watermark past the cursor.
        const text = try alloc.alloc(u8, @import("event_log.zig").max_bytes);
        defer alloc.free(text);
        @memset(text, 'x');
        var payload: std.json.ObjectMap = .empty;
        defer payload.deinit(alloc);
        try payload.put(alloc, "type", .{ .string = "notice" });
        try payload.put(alloc, "text", .{ .string = text });
        _ = try session.events.append(.{ .object = payload });
        break :blk cursor;
    };
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id, .since_seq = stale });
    defer attached.deinit();
    try std.testing.expect(attached.result().object.get("replay_from") == null);
    try std.testing.expect(attached.result().object.get("snapshot") != null);
}

test "SessionHost park waits for a poll already running on another thread" {
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    var detached = try client.call("_reirin/session/detach", .{ .session_id = client.session_id });
    defer detached.deinit();
    const Park = struct {
        fn park(target: *session_host.SessionHost) void {
            target.park() catch unreachable;
        }
        fn hook(raw: *anyopaque, target: *session_host.SessionHost) void {
            const action: *BlockedAction = @ptrCast(@alignCast(raw));
            target.poll_fence_hook = null;
            action.start() catch unreachable;
            // Quiesce frees command and side services this poll reads next.
            std.debug.assert(!action.settled());
            std.debug.assert(!target.quiesced);
        }
    };
    var parking: BlockedAction = .{ .session = session, .action = Park.park };
    session.poll_fence_hook = .{ .ctx = &parking, .run = Park.hook };
    try session.pollCommands();
    parking.join();
    try std.testing.expect(parking.done.isSet());
    try std.testing.expect(session.state() == null);
}

test "SessionHost registry close waits for the registry poll pinned on its session" {
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    const Close = struct {
        var client_ref: ?*RouteClient = null;
        fn close(_: *session_host.SessionHost) void {
            const owner = client_ref.?;
            const line = std.fmt.allocPrint(std.testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":9001,\"method\":\"_reirin/session/detach\",\"params\":{{\"session_id\":\"{s}\",\"close\":true}}}}", .{owner.session_id}) catch unreachable;
            defer std.testing.allocator.free(line);
            owner.host.message(&owner.connection, line);
        }
        fn hook(raw: *anyopaque, target: *session_host.SessionHost) void {
            const action: *BlockedAction = @ptrCast(@alignCast(raw));
            if (action.thread != null) return;
            action.start() catch unreachable;
            // The close is admitted but cannot park the still-pinned session.
            std.debug.assert(!action.settled());
            std.debug.assert(target.state() != null);
        }
    };
    Close.client_ref = client;
    var closing: BlockedAction = .{ .session = session, .action = Close.close };
    client.host.registry.poll_pinned_hook = .{ .ctx = &closing, .run = Close.hook };
    client.host.registry.pollSessions();
    client.host.registry.poll_pinned_hook = null;
    closing.join();
    var closed = try client.wait(.{ .response_id = 9001 });
    defer closed.deinit();
    try std.testing.expect(closed.parsed.value.object.get("error") == null);
    try std.testing.expect(session.state() == null);
}

test "SessionHost raises AttentionRequired once per blocking interaction after the opener releases its locks" {
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    // A second attached client must not duplicate the checkpoint.
    var shared: RouteClient = .{ .alloc = alloc, .host = client.host, .connection = undefined };
    defer shared.clearLines();
    shared.connection = .{ .id = 402, .info = .{ .kind = .tui, .reirin = true, .locale = "en" }, .ctx = &shared, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    client.host.connected(&shared.connection);
    defer client.host.disconnected(&shared.connection);
    var shared_attach = try shared.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer shared_attach.deinit();

    const hooks = @import("../hooks/hooks.zig");
    const WorkerRuntime = @import("../agent/worker_runtime.zig").WorkerRuntime;
    // Herdr's handler shape: its own mutex, then the turn worker's mutex
    // through cancellationStopsTurn().
    const HerdrLike = struct {
        worker: WorkerRuntime = .{},
        side: std.Io.Mutex = .init,
        opener: std.Thread.Id = undefined,
        inline_dispatch: bool = false,
        permission: usize = 0,
        question: usize = 0,
        turn_id: ?u64 = null,
        scope: ?hooks.ScopeKind = null,
        both: std.Io.Event = .unset,

        fn run(raw: *anyopaque, input: hooks.AttentionRequiredInput) hooks.HandlerError!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            // On the opener's thread the worker mutex below is already held.
            if (std.Thread.getCurrentId() == self.opener) {
                self.inline_dispatch = true;
                return;
            }
            self.side.lockUncancelable(io_mod.getIo());
            defer self.side.unlock(io_mod.getIo());
            _ = self.worker.cancellationStopsTurn();
            self.turn_id = input.invocation.turn_id;
            self.scope = input.invocation.scope.kind;
            switch (input.kind) {
                .permission => self.permission += 1,
                .question => self.question += 1,
                .route_recovery => {},
            }
            if (self.permission + self.question == 2) self.both.set(io_mod.getIo());
        }
    };
    var herdr: HerdrLike = .{ .opener = std.Thread.getCurrentId() };
    var lifecycle = hooks.Runtime.init(alloc);
    defer lifecycle.deinit();
    try lifecycle.registerAttentionRequired(.{ .name = "test.herdr.attention_required", .ctx = &herdr, .run = HerdrLike.run });
    const original_view = session.runtime.lifecycle_view;
    session.runtime.lifecycle_view = lifecycle.freeze();
    defer session.runtime.lifecycle_view = original_view;

    var confirm_payload = try std.json.parseFromSlice(std.json.Value, alloc, "{\"prompt\":\"Continue?\"}", .{});
    defer confirm_payload.deinit();
    {
        // The worker holds its mutex across a permission open.
        herdr.worker.worker_mutex.lockUncancelable(io_mod.getIo());
        defer herdr.worker.worker_mutex.unlock(io_mod.getIo());
        _ = try session.interactions.openPermission(alloc, .{ .label = "Run", .root_turn_id = 7 }, .{ .id = "attention-call", .name = "shell", .arguments_json = "{}" }, null, .{});
        const entries = [_]@import("../shared/types.zig").QuestionBatchEntry{.{ .question = "Which?", .options = &.{.{ .label = "A" }} }};
        _ = try session.interactions.openQuestions(alloc, &entries, .{ .root_turn_id = 7 });
        // Neither turn-less nor non-blocking kinds raise the checkpoint.
        _ = try session.interactions.open(.{ .kind = .confirm, .title = .{ .literal = "Continue?" }, .turn_id = "t7", .payload = confirm_payload.value });
        _ = try session.interactions.openPermission(alloc, .{ .label = "Local rule" }, .{ .id = "rule", .name = "shell", .arguments_json = "{}" }, null, .{});
    }
    try herdr.both.waitTimeout(io_mod.getIo(), wait_timeout);
    // A later maintenance pass has nothing left to dispatch. Join it outside
    // the list lock, as the reaper test does.
    session.requestMaintenance();
    while (true) {
        session.maintenance_mutex.lockUncancelable(io_mod.getIo());
        const running: ?std.Thread = for (session.maintenance_tasks.items) |task| {
            if (task.thread) |thread| {
                task.thread = null;
                break thread;
            }
        } else null;
        session.maintenance_mutex.unlock(io_mod.getIo());
        (running orelse break).join();
    }
    herdr.side.lockUncancelable(io_mod.getIo());
    defer herdr.side.unlock(io_mod.getIo());
    try std.testing.expect(!herdr.inline_dispatch);
    try std.testing.expectEqual(@as(usize, 1), herdr.permission);
    try std.testing.expectEqual(@as(usize, 1), herdr.question);
    try std.testing.expectEqual(@as(?u64, 7), herdr.turn_id);
    try std.testing.expectEqual(@as(?hooks.ScopeKind, .interactive), herdr.scope);
}

test "SessionHost reaps finished query and maintenance workers while the session stays live" {
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    const Finished = struct {
        /// Joins the newest worker so its `done` store is visible without
        /// polling; clearing `thread` keeps the reaper from joining it again.
        fn joinNewest(comptime Task: type, mutex: anytype, tasks: *std.ArrayList(*Task)) void {
            mutex.lockUncancelable(io_mod.getIo());
            const newest = if (tasks.items.len == 0) null else tasks.items[tasks.items.len - 1];
            const thread = if (newest) |task| task.thread else null;
            if (newest) |task| task.thread = null;
            mutex.unlock(io_mod.getIo());
            if (thread) |worker| worker.join();
        }
    };
    for (0..4) |_| {
        var suggested = try client.request("_reirin/suggest", .{ .session_id = client.session_id });
        suggested.deinit();
        Finished.joinNewest(@TypeOf(session.query_tasks.items[0].*), &session.mutex, &session.query_tasks);
        session.requestMaintenance();
        Finished.joinNewest(@TypeOf(session.maintenance_tasks.items[0].*), &session.maintenance_mutex, &session.maintenance_tasks);
    }
    // Each request reaped every earlier finished worker before adding its own.
    session.mutex.lockUncancelable(io_mod.getIo());
    const queries = session.query_tasks.items.len;
    session.mutex.unlock(io_mod.getIo());
    session.maintenance_mutex.lockUncancelable(io_mod.getIo());
    const maintenance = session.maintenance_tasks.items.len;
    session.maintenance_mutex.unlock(io_mod.getIo());
    try std.testing.expectEqual(@as(usize, 1), queries);
    try std.testing.expectEqual(@as(usize, 1), maintenance);
}

fn acpCapturedLineCount(client: *RouteClient) usize {
    client.mutex.lockUncancelable(io_mod.getIo());
    defer client.mutex.unlock(io_mod.getIo());
    return client.lines.items.len;
}

fn acpUpdateBetween(client: *RouteClient, start: usize, end: usize, kind: []const u8) !bool {
    client.mutex.lockUncancelable(io_mod.getIo());
    defer client.mutex.unlock(io_mod.getIo());
    for (client.lines.items[start..end]) |line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, client.alloc, line, .{});
        defer parsed.deinit();
        if (!fieldEquals(parsed.value, "method", "session/update")) continue;
        const params = parsed.value.object.get("params") orelse continue;
        if (params != .object) continue;
        const update = params.object.get("update") orelse continue;
        if (fieldEquals(update, "sessionUpdate", kind)) return true;
    }
    return false;
}

test "SessionHost MCP trust approve-all RPC waits for confirmation before mutating trust config or runtime" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const config_runtime = @import("../config/config_runtime.zig");
    const mcp_health = @import("../mcp/health.zig");
    const WorkspaceAdmission = @import("../mcp/mcp_contract.zig").WorkspaceAdmission;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", provider_settings);
    const configs = .{
        .{ ".reirin/mcp.json", "{\"mcp\":{\"profile\":{\"type\":\"local\",\"command\":[\"unused\"],\"enabled\":false}}}" },
        .{ "workspace/.mcp.json", "{\"mcpServers\":{\"project-one\":{\"command\":\"unused\",\"enabled\":false},\"project-two\":{\"command\":\"unused\",\"enabled\":false}}}" },
    };
    inline for (configs) |entry| try test_env.writeTempFile(&home.tmp, entry[0], entry[1]);
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.minimal_kernel = false;
    cfg.allow_native_tools = true;
    cfg.cooperative = true;
    cfg.provider_set.host_bundle = nativeHostBundle(&gateway);
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const host = client.session();
    try host.poll();
    // LeaseHome.root is tmp/workspace, where the project fixture was written.
    // Disabled servers are discovered with pending admission but do not open
    // startup trust, so the catalog action needs no startup cancellation.
    try std.testing.expect(host.command_extensions.auto_trust);
    try std.testing.expect(host.command_extensions.project_trust == null);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try std.testing.expect(host.command_extensions.reload == null);
    const active = host.state() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(home.root, active.workspace_root);
    const runtime = active.mcp orelse return error.TestUnexpectedResult;
    const permission_mode = active.permission_mode;
    var before = try config_runtime.loadProjectMcpChoicesFromHome(alloc, home.home, home.root);
    defer before.deinit(alloc);
    try std.testing.expect(!before.choices.enable_all);
    try std.testing.expectEqual(@as(usize, 0), before.choices.approved.len);
    try std.testing.expectEqual(@as(usize, 0), before.choices.rejected.len);
    const before_settings = try home.tmp.dir.readFileAlloc(io_mod.getIo(), ".reirin/settings.json", alloc, .unlimited);
    defer alloc.free(before_settings);
    var before_runtime = try runtime.snapshotHealth(alloc, 0);
    defer before_runtime.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), before_runtime.servers.len);
    var pending_servers: usize = 0;
    for (before_runtime.servers) |server| {
        try std.testing.expectEqual(mcp_health.ConnectionState.disabled, server.connection);
        if (server.source == .workspace) {
            try std.testing.expectEqual(@as(?WorkspaceAdmission, .pending), server.workspace_admission);
            try std.testing.expect(std.mem.eql(u8, server.configured_name, "project-one") or std.mem.eql(u8, server.configured_name, "project-two"));
            pending_servers += 1;
        } else {
            try std.testing.expectEqualStrings("profile", server.configured_name);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), pending_servers);

    // Reject malformed correlation tokens before opening an interaction or
    // scheduling even an otherwise non-confirming action.
    for ([_][]const u8{ "trust_approve_all", "reload" }) |action_name| {
        for ([_][]const u8{ "\"\"", "\"0g\"", "\" 01\"", "\"01\\n\"", "\"" ++ ("f" ** 65) ++ "\"", "true", "1", "{}" }) |json| {
            var intent = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
            defer intent.deinit();
            var rejected = try client.request("_reirin/mcp/action", .{ .session_id = client.session_id, .action = action_name, .intent_id = intent.value });
            defer rejected.deinit();
            try std.testing.expectEqual(@as(i64, -32602), rejected.parsed.value.object.get("error").?.object.get("code").?.integer);
            try std.testing.expectEqualStrings("invalid_params", rejected.parsed.value.object.get("error").?.object.get("data").?.object.get("code").?.string);
            try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
            try std.testing.expect(host.command_extensions.pending == null);
            try std.testing.expect(host.command_extensions.reload == null);
        }
    }
    var other: RouteClient = .{ .alloc = alloc, .host = client.host, .connection = undefined, .session_id = client.session_id };
    other.connection = .{ .id = 402, .info = .{ .kind = .desktop, .reirin = true, .locale = "en" }, .ctx = &other, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    client.host.connected(&other.connection);
    defer other.clearLines();
    defer client.host.disconnected(&other.connection);
    var attached = try other.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer attached.deinit();
    // Omitted and null tokens are legacy requests; valid tokens retain their
    // exact case and bounded length. Other clients can answer ordinary confirms.
    const intent_cases = [_]struct { intent_id: ?[]const u8 = null, omit: bool = false }{
        .{ .omit = true },
        .{},
        .{ .intent_id = "f" },
        .{ .intent_id = "0123456789aBcDeF" ** 4 },
    };
    for (intent_cases) |case| {
        const after = acpCapturedLineCount(client);
        var legacy = if (case.omit)
            try client.call("_reirin/mcp/action", .{ .session_id = client.session_id, .action = "trust_approve_all" })
        else
            try client.call("_reirin/mcp/action", .{ .session_id = client.session_id, .action = "trust_approve_all", .intent_id = case.intent_id });
        defer legacy.deinit();
        try std.testing.expect(fieldEquals(legacy.result(), "kind", "interaction"));
        var event = try client.wait(.{ .after = after, .method = "_reirin/interaction/changed" });
        defer event.deinit();
        try std.testing.expect(event.index < legacy.index);
        const confirmation = event.params().object.get("interactions").?.array.items[0];
        try std.testing.expect(fieldEquals(confirmation, "kind", "confirm"));
        try std.testing.expect(fieldEquals(confirmation, "scope", "app"));
        try std.testing.expect(fieldEquals(confirmation, "purpose", "mcp_confirm"));
        if (case.intent_id) |token| {
            try std.testing.expect(fieldEquals(confirmation, "menu_intent_id", token));
        } else {
            try std.testing.expect(confirmation.object.get("menu_intent_id") == null);
        }
        var declined = try other.call("_reirin/interaction/respond", .{ .session_id = client.session_id, .interaction_id = legacy.result().object.get("interaction_id").?.string, .value = .{ .confirmed = false } });
        defer declined.deinit();
        try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
        try std.testing.expect(host.command_extensions.pending == null);
        try std.testing.expect(host.command_extensions.reload == null);
    }
    const action_intent_id = "0123456789aBcDeF0123456789AbCdEf";
    const action_after = acpCapturedLineCount(client);
    const other_after = acpCapturedLineCount(&other);
    var opened = try client.call("_reirin/mcp/action", .{ .session_id = client.session_id, .action = "trust_approve_all", .intent_id = action_intent_id });
    defer opened.deinit();
    try std.testing.expect(fieldEquals(opened.result(), "kind", "interaction"));
    const interaction = opened.result().object.get("interaction_id") orelse return error.TestUnexpectedResult;
    try std.testing.expect(interaction == .string);
    const interaction_id = interaction.string;
    try std.testing.expectEqual(@as(usize, 1), host.interactions.pendingCount());
    const pending = host.command_extensions.pending orelse return error.TestUnexpectedResult;
    const pending_id = pending.interaction.id orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(interaction_id, pending_id);
    try std.testing.expectEqualStrings("trust approve-all", pending.command);
    var opened_event = try client.wait(.{ .after = action_after, .method = "_reirin/interaction/changed" });
    defer opened_event.deinit();
    try std.testing.expect(opened_event.index < opened.index);
    const action_confirmation = opened_event.params().object.get("interactions").?.array.items[0];
    try std.testing.expect(fieldEquals(action_confirmation, "interaction_id", interaction_id));
    try std.testing.expect(fieldEquals(action_confirmation, "kind", "confirm"));
    try std.testing.expect(fieldEquals(action_confirmation, "menu_intent_id", action_intent_id));
    var other_event = try other.wait(.{ .after = other_after, .method = "_reirin/interaction/changed" });
    defer other_event.deinit();
    const other_confirmation = other_event.params().object.get("interactions").?.array.items[0];
    try std.testing.expect(fieldEquals(other_confirmation, "interaction_id", interaction_id));
    try std.testing.expect(fieldEquals(other_confirmation, "kind", "confirm"));
    try std.testing.expect(fieldEquals(other_confirmation, "menu_intent_id", action_intent_id));
    // A normal maintenance pass must not execute an unanswered menu action.
    try host.poll();
    try std.testing.expect(host.command_extensions.reload == null);
    const waiting_state = host.state() orelse return error.TestUnexpectedResult;
    try std.testing.expect((waiting_state.mcp orelse return error.TestUnexpectedResult) == runtime);
    try std.testing.expectEqual(permission_mode, waiting_state.permission_mode);
    var waiting = try config_runtime.loadProjectMcpChoicesFromHome(alloc, home.home, home.root);
    defer waiting.deinit(alloc);
    try std.testing.expect(!waiting.choices.enable_all);
    try std.testing.expectEqual(@as(usize, 0), waiting.choices.approved.len);
    try std.testing.expectEqual(@as(usize, 0), waiting.choices.rejected.len);
    const waiting_settings = try home.tmp.dir.readFileAlloc(io_mod.getIo(), ".reirin/settings.json", alloc, .unlimited);
    defer alloc.free(waiting_settings);
    try std.testing.expectEqualStrings(before_settings, waiting_settings);
    inline for (configs) |entry| {
        const bytes = try home.tmp.dir.readFileAlloc(io_mod.getIo(), entry[0], alloc, .unlimited);
        defer alloc.free(bytes);
        try std.testing.expectEqualStrings(entry[1], bytes);
    }
    var waiting_runtime = try runtime.snapshotHealth(alloc, 0);
    defer waiting_runtime.deinit(alloc);
    try std.testing.expect(mcp_health.sameState(before_runtime, waiting_runtime));

    // The menu confirmation replies only after reconciliation. Send without
    // waiting so the cooperative host can run that real reload before capture.
    const confirm_id = client.next_request;
    client.next_request += 1;
    var request: std.Io.Writer.Allocating = .init(alloc);
    defer request.deinit();
    try std.json.Stringify.value(.{
        .jsonrpc = "2.0",
        .id = confirm_id,
        .method = "_reirin/mcp/confirm",
        .params = .{ .session_id = client.session_id, .interaction_id = interaction_id, .confirmed = true },
    }, .{}, &request.writer);
    client.host.message(&client.connection, request.written());
    try host.poll();
    var confirmed = try client.wait(.{ .response_id = confirm_id });
    defer confirmed.deinit();
    try std.testing.expect(confirmed.parsed.value.object.get("error") == null);
    const failed = confirmed.result().object.get("failed") orelse return error.TestUnexpectedResult;
    try std.testing.expect(failed == .bool);
    try std.testing.expect(!failed.bool);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try std.testing.expect(host.command_extensions.pending == null);
    try std.testing.expect(host.command_extensions.reload == null);
    const approved_state = host.state() orelse return error.TestUnexpectedResult;
    try std.testing.expect((approved_state.mcp orelse return error.TestUnexpectedResult) == runtime);
    try std.testing.expectEqual(permission_mode, approved_state.permission_mode);
    var approved = try config_runtime.loadProjectMcpChoicesFromHome(alloc, home.home, home.root);
    defer approved.deinit(alloc);
    try std.testing.expect(approved.choices.enable_all);
    try std.testing.expectEqual(@as(usize, 0), approved.choices.approved.len);
    try std.testing.expectEqual(@as(usize, 0), approved.choices.rejected.len);
    var approved_runtime = try runtime.snapshotHealth(alloc, 0);
    defer approved_runtime.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), approved_runtime.servers.len);
    var approved_servers: usize = 0;
    for (approved_runtime.servers) |server| {
        try std.testing.expectEqual(mcp_health.ConnectionState.disabled, server.connection);
        if (server.source == .workspace) {
            try std.testing.expectEqual(@as(?WorkspaceAdmission, .approved), server.workspace_admission);
            approved_servers += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), approved_servers);
    inline for (configs) |entry| {
        const bytes = try home.tmp.dir.readFileAlloc(io_mod.getIo(), entry[0], alloc, .unlimited);
        defer alloc.free(bytes);
        try std.testing.expectEqualStrings(entry[1], bytes);
    }
    // Main's typed `/mcp trust` command is itself the consent and applies
    // directly (app_commands applyProjectMcpAction); here it is unchanged.
    const slash_after = acpCapturedLineCount(client);
    var slash = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/mcp trust approve-all" });
    defer slash.deinit();
    try std.testing.expect(fieldEquals(slash.result(), "kind", "none"));
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try std.testing.expect(host.command_extensions.pending == null);
    try std.testing.expect(host.command_extensions.reload == null);
    {
        client.mutex.lockUncancelable(io_mod.getIo());
        defer client.mutex.unlock(io_mod.getIo());
        for (client.lines.items[slash_after..]) |line| try std.testing.expect(std.mem.find(u8, line, "interaction_opened") == null);
    }
    var unchanged = try config_runtime.loadProjectMcpChoicesFromHome(alloc, home.home, home.root);
    defer unchanged.deinit(alloc);
    try std.testing.expect(unchanged.choices.enable_all);
}

test "SessionHost ACP new preserves canonical response and raw MCP validation with omitted cwd" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.environ.put("PWD", home.root);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const cfg = config(home.home, &gateway);
    const client = try RouteClient.connectAcp(alloc, cfg);
    defer client.destroy();
    var created = try client.call("session/new", .{ .mcpServers = &.{} });
    defer created.deinit();
    const result = created.result().object;
    const id = result.get("sessionId").?.string;
    const session = client.host.registry.get(id).?;
    try std.testing.expectEqualStrings(home.root, session.runtime.workspace_root);
    try std.testing.expect(result.get("configOptions").? == .array);
    const modes = result.get("modes").?.object;
    try std.testing.expectEqualStrings(cfg.mode_registry.default_mode_id, modes.get("currentModeId").?.string);
    try std.testing.expectEqual(cfg.mode_registry.modes.len, modes.get("availableModes").?.array.items.len);
    try std.testing.expect(try acpUpdateBetween(client, created.index + 1, acpCapturedLineCount(client), "available_commands_update"));
    var malformed = try client.request("session/new", .{ .mcpServers = true });
    defer malformed.deinit();
    const malformed_error = malformed.parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32602), malformed_error.get("code").?.integer);
    try std.testing.expectEqualStrings("mcpServers must be an array", malformed_error.get("message").?.string);
    var disabled = try client.request("session/new", .{ .mcpServers = &.{.{ .name = "not-started", .command = home.home, .args = &.{}, .env = &.{} }} });
    defer disabled.deinit();
    const disabled_error = disabled.parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32602), disabled_error.get("code").?.integer);
    try std.testing.expectEqualStrings("MCP servers are unavailable in this runtime", disabled_error.get("message").?.string);
    try std.testing.expectEqual(@as(usize, 1), client.host.registry.sessions.count());
    const missing_id = try @import("../session/session_store.zig").generateSessionId(alloc);
    defer alloc.free(missing_id);
    var missing = try client.request("session/load", .{ .sessionId = missing_id, .mcpServers = &.{} });
    defer missing.deinit();
    const missing_error = missing.parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32602), missing_error.get("code").?.integer);
    try std.testing.expectEqualStrings("Session not found", missing_error.get("message").?.string);
    var removed = try client.request("session/remove", .{ .sessionId = id });
    defer removed.deinit();
    const remove_error = removed.parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32601), remove_error.get("code").?.integer);
    try std.testing.expectEqualStrings("Method not found", remove_error.get("message").?.string);
    try std.testing.expect(client.host.registry.get(id) == session);
}

test "SessionHost ACP load replays canonical history while resume omits ordinary history" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.environ.put("PWD", home.root);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"CANONICAL_WIRE_ANSWER"}, .content = "CANONICAL_WIRE_ANSWER" }});
    defer gateway.deinit();
    const client = try RouteClient.connectAcp(alloc, config(home.home, &gateway));
    defer client.destroy();
    var created = try client.call("session/new", .{ .mcpServers = &.{} });
    defer created.deinit();
    client.session_id = try alloc.dupe(u8, created.result().object.get("sessionId").?.string);
    var prompted = try client.call("session/prompt", .{ .sessionId = client.session_id, .prompt = &.{.{ .type = "text", .text = "CANONICAL_WIRE_QUESTION" }} });
    defer prompted.deinit();
    try std.testing.expectEqualStrings("end_turn", prompted.result().object.get("stopReason").?.string);
    const load_start = acpCapturedLineCount(client);
    var loaded = try client.call("session/load", .{ .sessionId = client.session_id, .mcpServers = &.{} });
    defer loaded.deinit();
    try std.testing.expect(loaded.result().object.get("sessionId") == null);
    try std.testing.expect(loaded.result().object.get("configOptions").? == .array);
    try std.testing.expect(loaded.result().object.get("modes").? == .object);
    try std.testing.expect(try acpUpdateBetween(client, load_start, loaded.index, "user_message_chunk"));
    try std.testing.expect(try acpUpdateBetween(client, load_start, loaded.index, "agent_message_chunk"));
    const resume_start = acpCapturedLineCount(client);
    var resumed = try client.call("session/resume", .{ .sessionId = client.session_id, .mcpServers = &.{} });
    defer resumed.deinit();
    try std.testing.expect(resumed.result().object.get("sessionId") == null);
    try std.testing.expect(resumed.result().object.get("configOptions").? == .array);
    try std.testing.expect(resumed.result().object.get("modes").? == .object);
    try std.testing.expect(!try acpUpdateBetween(client, resume_start, resumed.index, "user_message_chunk"));
    try std.testing.expect(!try acpUpdateBetween(client, resume_start, resumed.index, "agent_message_chunk"));
}

test "SessionHost ACP list keeps camelCase pagination cursors and canonical validation" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const session_store = @import("../session/session_store.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.environ.put("PWD", home.root);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.connectAcp(alloc, config(home.home, &gateway));
    defer client.destroy();
    var created = try client.call("session/new", .{ .mcpServers = &.{} });
    defer created.deinit();
    const active = client.host.registry.get(created.result().object.get("sessionId").?.string).?.state().?;
    var store = try session_store.Store.initFromHome(alloc, home.home, home.root);
    defer store.deinit(alloc);
    for (0..session_store.session_list_default_limit) |index| {
        var seed = try active.writable.?.state.dupe(alloc);
        defer seed.deinit(alloc);
        const id = try session_store.generateSessionId(alloc);
        alloc.free(seed.id);
        seed.id = id;
        seed.created_at_ms = @intCast(index + 1);
        seed.updated_at_ms = seed.created_at_ms;
        var writable = try store.startWritableSessionWithOptions(alloc, seed, .{});
        writable.deinit(alloc);
    }
    var page = try client.call("session/list", .{ .cwd = home.root, .limit = 1 });
    defer page.deinit();
    const first = page.result().object;
    const rows = first.get("sessions").?.array.items;
    try std.testing.expectEqual(session_store.session_list_default_limit, rows.len);
    try std.testing.expect(first.get("next_cursor") == null);
    const cursor = first.get("nextCursor").?.string;
    try std.testing.expect(std.mem.startsWith(u8, cursor, "v1:"));
    for (rows) |row| {
        try std.testing.expect(row.object.get("sessionId").? == .string);
        try std.testing.expectEqualStrings(home.root, row.object.get("cwd").?.string);
        try std.testing.expect(row.object.get("updatedAt").? == .string);
        try std.testing.expect(row.object.get("session_id") == null);
    }
    var next = try client.call("session/list", .{ .cwd = home.root, .cursor = cursor });
    defer next.deinit();
    const remaining = next.result().object.get("sessions").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), remaining.len);
    try std.testing.expect(next.result().object.get("nextCursor") == null);
    for (rows) |row| try std.testing.expect(!std.mem.eql(u8, row.object.get("sessionId").?.string, remaining[0].object.get("sessionId").?.string));
    var invalid = try client.request("session/list", .{ .cursor = "invalid-cursor" });
    defer invalid.deinit();
    const failure = invalid.parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32602), failure.get("code").?.integer);
    try std.testing.expectEqualStrings("Invalid params", failure.get("message").?.string);
}

test "SessionHost shared ACP restore cannot replace MCP or cancel another clients foreground" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"SHARED_RESTORE_SURVIVED"}, .content = "SHARED_RESTORE_SURVIVED" }});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.allow_acp_mcp = true;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    var held = HeldProvider{};
    held.install(&gateway);
    defer held.release.set(io_mod.getIo());
    const turn_id = (try client.submitText("KEEP_SHARED_ROOT", "prompt")).?;
    defer alloc.free(turn_id);
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var capture = ResponseCapture{ .alloc = alloc };
    defer capture.deinit();
    var connection = capture.connection(889, true);
    client.host.connected(&connection);
    defer client.host.disconnected(&connection);
    var rejected = try capture.request(client.host, &connection, "session/load", .{ .sessionId = client.session_id, .cwd = home.root, .mcpServers = &.{.{ .name = "not-started", .command = home.home, .args = &.{}, .env = &.{} }} });
    defer rejected.deinit();
    try expectAcpClaimBusy(rejected.value);
    try std.testing.expect(!held.cancel_flag.?.load(.acquire));
    try std.testing.expect(client.host.registry.get(client.session_id).?.state().?.mcp == null);
    held.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn_id, .outcome = "completed" });
    defer finished.deinit();
}

test "SessionHost ACP same owner restore settles and joins its permission blocked foreground before replying" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    inline for (.{ "session/load", "session/resume" }) |method| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        const ToolCall = @import("../shared/types.zig").ToolCall;
        const writes = [_]ToolCall{.{ .id = "restore-owned-write", .name = "write_file", .arguments_json = "{\"path\":\"restore-owned.txt\",\"content\":\"MUST_NOT_BE_WRITTEN\"}" }};
        var gateway = support.FakeGateway.init(alloc, &.{.{ .tool_calls = &writes }});
        defer gateway.deinit();
        var cfg = config(home.home, &gateway);
        cfg.allow_native_tools = true;
        cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider(), .fallback_model_capabilities_fn = routeCapabilities };
        var capture = ResponseCapture{ .alloc = alloc };
        defer capture.deinit();
        var connection = capture.connection(890, true);
        const host = try host_mod.Host.create(alloc, .{ .cfg = cfg });
        defer host.destroy();
        host.connected(&connection);
        var created = try capture.request(host, &connection, "session/new", .{ .cwd = home.root, .mcpServers = &.{} });
        defer created.deinit();
        const id = try alloc.dupe(u8, created.value.object.get("result").?.object.get("sessionId").?.string);
        defer alloc.free(id);
        const session = host.registry.get(id).?;
        var asking = try capture.request(host, &connection, "session/set_mode", .{ .sessionId = id, .modeId = "ask" });
        defer asking.deinit();
        try std.testing.expect(asking.value.object.get("error") == null);
        try submit(&host.registry, &connection, id, "RESTORE_OWNED_PERMISSION_WAIT");
        try capture.permission_requested.waitTimeout(io_mod.getIo(), wait_timeout);
        capture.require_prompt_cancelled = true;
        var restored = try capture.request(host, &connection, method, .{ .sessionId = id, .cwd = home.root, .mcpServers = &.{} });
        defer restored.deinit();
        try std.testing.expect(restored.value.object.get("error") == null);
        try std.testing.expect(capture.prompt_cancelled.isSet());
        try std.testing.expect(!capture.response_preceded_cancellation);
        try std.testing.expect(session.backgrounds.foreground() == null);
        try std.testing.expect(!session.running.load(.acquire));
        try std.testing.expectEqualStrings(id, session.id());
    }
}

test "SessionHost resume reapplies raw then typed effort and Fast launch overrides without persisting them" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const types = @import("../shared/types.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const base = config(home.home, &gateway);
    var registry = try registry_mod.Registry.init(alloc, base);
    defer registry.deinit();
    const source = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    try commitResumeSession(source, "saved preference owner");
    _ = try source.state().?.writable.?.appendEvent(alloc, .{ .preferences_changed = .{ .effort = types.ReasoningEffort.literal("high"), .fast_mode = true } }, source.state().?.writable.?.state.updated_at_ms + 1);
    const id = try alloc.dupe(u8, source.id());
    defer alloc.free(id);
    registry.shutdown();
    const cases = [_]struct {
        raw_effort: ?[]const u8 = null,
        raw_fast: ?bool = null,
        launch: registry_mod.Config.LaunchOverrides = .{},
        effort: types.ReasoningEffort,
        fast: bool,
    }{
        .{ .effort = types.ReasoningEffort.literal("high"), .fast = true },
        .{ .launch = .{ .effort = types.ReasoningEffort.literal("low"), .fast = false }, .effort = types.ReasoningEffort.literal("low"), .fast = false },
        .{ .raw_effort = "auto", .raw_fast = false, .launch = .{ .effort = types.ReasoningEffort.literal("low"), .fast = true }, .effort = .auto, .fast = false },
    };
    for (cases) |case| {
        var cfg = base;
        cfg.effort_override = case.raw_effort;
        cfg.fast_override = case.raw_fast;
        cfg.launch = case.launch;
        const resumed = try session_host.SessionHost.load(alloc, cfg, .{ .session_id = id, .workspace_root = home.root, .environment = &home.environ });
        defer {
            resumed.deinit();
            alloc.destroy(resumed);
        }
        try std.testing.expectEqual(case.effort, resumed.state().?.effort);
        try std.testing.expectEqual(case.fast, resumed.state().?.fast_mode);
        var saved = try resumed.state().?.store.?.loadReadOnly(alloc, id);
        defer saved.deinit(alloc);
        try std.testing.expectEqual(types.ReasoningEffort.literal("high"), saved.preferences.effort);
        try std.testing.expect(saved.preferences.fast_mode);
    }
}

test "SessionHost full access acknowledgement broadcasts resolved config to every client across sessions and remains idempotent" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", "{\"permission_mode\":\"ask\",\"yolo_acknowledged\":false}");
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.home_override = null;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    var reader = RouteClient{ .alloc = alloc, .host = client.host, .connection = undefined };
    reader.connection = .{ .id = 811, .info = .{ .kind = .tui, .reirin = true, .locale = "zh" }, .ctx = &reader, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    client.host.connected(&reader.connection);
    defer {
        client.host.disconnected(&reader.connection);
        reader.clearLines();
    }
    var attached = try reader.call("_reirin/session/attach", .{ .session_id = client.session_id, .workspace_root = home.root });
    defer attached.deinit();
    try std.testing.expect(!attached.result().object.get("snapshot").?.object.get("config").?.object.get("full_access_acknowledged").?.bool);
    var other = RouteClient{ .alloc = alloc, .host = client.host, .connection = undefined };
    other.connection = .{ .id = 812, .info = .{ .kind = .desktop, .reirin = true, .locale = "ja" }, .ctx = &other, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    client.host.connected(&other.connection);
    defer {
        client.host.disconnected(&other.connection);
        other.clearLines();
        alloc.free(other.session_id);
    }
    var created = try other.call("_reirin/session/create", .{ .workspace_root = home.root, .permission_mode = "full-access", .environment = .{ .HOME = home.home } });
    defer created.deinit();
    other.session_id = try alloc.dupe(u8, created.result().object.get("session").?.object.get("session_id").?.string);
    const first_after = client.lines.items.len;
    const reader_after = reader.lines.items.len;
    const other_after = other.lines.items.len;
    var acknowledged = try client.call("_reirin/permissions/acknowledge_full_access", @as(struct {}, .{}));
    defer acknowledged.deinit();
    try std.testing.expect(acknowledged.result().object.get("acknowledged").?.bool);
    try std.testing.expect(acknowledged.result().object.get("message") == null);
    var first_config = try client.wait(.{ .event_type = "config", .after = first_after });
    defer first_config.deinit();
    var reader_config = try reader.wait(.{ .event_type = "config", .after = reader_after });
    defer reader_config.deinit();
    var other_config = try other.wait(.{ .event_type = "config", .after = other_after });
    defer other_config.deinit();
    for ([_]std.json.Value{ first_config.params(), reader_config.params(), other_config.params() }) |event| {
        const state = event.object.get("config").?;
        try std.testing.expect(state.object.get("full_access_acknowledged").?.bool);
        try std.testing.expect(fieldEquals(state, "permission_mode", "full-access"));
    }
    try std.testing.expect(fieldEquals(first_config.params(), "session_id", client.session_id));
    try std.testing.expect(fieldEquals(reader_config.params(), "session_id", client.session_id));
    try std.testing.expect(fieldEquals(other_config.params(), "session_id", other.session_id));
    var permissions = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/permissions" });
    defer permissions.deinit();
    try std.testing.expect(permissions.result().object.get("snapshot").?.object.get("full_access_acknowledged").?.bool);
    const settings_path = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "settings.json" });
    defer alloc.free(settings_path);
    const persisted = try test_env.readAbsoluteFile(alloc, settings_path, 65536);
    defer alloc.free(persisted);
    var repeated = try reader.call("_reirin/permissions/acknowledge_full_access", @as(struct {}, .{}));
    defer repeated.deinit();
    try std.testing.expect(repeated.result().object.get("acknowledged").?.bool);
    try std.testing.expect(repeated.result().object.get("message") == null);
    const unchanged = try test_env.readAbsoluteFile(alloc, settings_path, 65536);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(persisted, unchanged);
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", "{\"permission_mode\":\"ask\",\"yolo_acknowledged\":false}");
    var fresh = try reader.call("_reirin/session/attach", .{ .session_id = client.session_id, .workspace_root = home.root });
    defer fresh.deinit();
    try std.testing.expect(!fresh.result().object.get("snapshot").?.object.get("config").?.object.get("full_access_acknowledged").?.bool);
}

test "SessionHost settings set applies model and permission mode to every live session config" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"none\"}}},\"provider\":\"local\",\"model\":\"local/session-host-acceptance\",\"permission_mode\":\"ask\"}");
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.home_override = null;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    var other = RouteClient{ .alloc = alloc, .host = client.host, .connection = undefined };
    other.connection = .{ .id = 813, .info = .{ .kind = .tui, .reirin = true, .locale = "en" }, .ctx = &other, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    client.host.connected(&other.connection);
    defer {
        client.host.disconnected(&other.connection);
        other.clearLines();
        alloc.free(other.session_id);
    }
    var created = try other.call("_reirin/session/create", .{ .workspace_root = home.root, .environment = .{ .HOME = home.home } });
    defer created.deinit();
    other.session_id = try alloc.dupe(u8, created.result().object.get("session").?.object.get("session_id").?.string);

    const mode_after = client.lines.items.len;
    const other_mode_after = other.lines.items.len;
    var mode = try client.call("_reirin/settings/set", .{ .session_id = client.session_id, .scope = "profile", .workspace_root = home.root, .id = "permission_mode", .value = "auto" });
    defer mode.deinit();
    var mode_config = try client.wait(.{ .event_type = "config", .after = mode_after });
    defer mode_config.deinit();
    try std.testing.expect(fieldEquals(mode_config.params().object.get("config").?, "permission_mode", "auto"));
    // Another session on the same profile updates without a restart.
    var other_config = try other.wait(.{ .event_type = "config", .after = other_mode_after });
    defer other_config.deinit();
    try std.testing.expect(fieldEquals(other_config.params().object.get("config").?, "permission_mode", "auto"));

    const model_after = client.lines.items.len;
    var model = try client.call("_reirin/settings/set", .{ .session_id = client.session_id, .scope = "profile", .workspace_root = home.root, .id = "model", .value = "local/live-switched" });
    defer model.deinit();
    var model_config = try client.wait(.{ .event_type = "config", .after = model_after });
    defer model_config.deinit();
    try std.testing.expect(fieldEquals(model_config.params().object.get("config").?, "model", "live-switched"));
    try std.testing.expectEqualStrings("live-switched", client.session().state().?.model);
}

test "SessionHost ACP mode and config option changes publish config to attached clients" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    var capture = ResponseCapture{ .alloc = alloc };
    defer capture.deinit();
    var connection = capture.connection(891, true);
    client.host.connected(&connection);
    defer client.host.disconnected(&connection);
    var loaded = try capture.request(client.host, &connection, "session/load", .{ .sessionId = client.session_id, .cwd = home.root, .mcpServers = &.{} });
    defer loaded.deinit();
    try std.testing.expect(loaded.value.object.get("error") == null);

    const mode_after = client.lines.items.len;
    var asking = try capture.request(client.host, &connection, "session/set_mode", .{ .sessionId = client.session_id, .modeId = "ask" });
    defer asking.deinit();
    try std.testing.expect(asking.value.object.get("error") == null);
    var mode_config = try client.wait(.{ .event_type = "config", .after = mode_after });
    defer mode_config.deinit();
    try std.testing.expect(fieldEquals(mode_config.params().object.get("config").?, "permission_mode", "ask"));

    const option_after = client.lines.items.len;
    var option = try capture.request(client.host, &connection, "session/set_config_option", .{ .sessionId = client.session_id, .configId = "model", .value = "acp-switched" });
    defer option.deinit();
    try std.testing.expect(option.value.object.get("error") == null);
    var option_config = try client.wait(.{ .event_type = "config", .after = option_after });
    defer option_config.deinit();
    try std.testing.expect(fieldEquals(option_config.params().object.get("config").?, "model", "acp-switched"));
}

test "SessionHost permission updates respect each session's explicit choice" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const PermissionMode = @import("../shared/types.zig").PermissionMode;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", "{\"permission_mode\":\"ask\"}");
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.home_override = null;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    // B chooses its own mode; C follows the profile.
    var pinned = RouteClient{ .alloc = alloc, .host = client.host, .connection = undefined };
    pinned.connection = .{ .id = 814, .info = .{ .kind = .tui, .reirin = true, .locale = "en" }, .ctx = &pinned, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    client.host.connected(&pinned.connection);
    defer {
        client.host.disconnected(&pinned.connection);
        pinned.clearLines();
        alloc.free(pinned.session_id);
    }
    var pinned_created = try pinned.call("_reirin/session/create", .{ .workspace_root = home.root, .environment = .{ .HOME = home.home } });
    defer pinned_created.deinit();
    pinned.session_id = try alloc.dupe(u8, pinned_created.result().object.get("session").?.object.get("session_id").?.string);
    var explicit = try pinned.call("_reirin/command/execute", .{ .session_id = pinned.session_id, .line = "/permissions ask" });
    defer explicit.deinit();
    try std.testing.expectEqual(PermissionMode.ask, pinned.session().state().?.permission_mode);
    var follower = RouteClient{ .alloc = alloc, .host = client.host, .connection = undefined };
    follower.connection = .{ .id = 815, .info = .{ .kind = .tui, .reirin = true, .locale = "en" }, .ctx = &follower, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    client.host.connected(&follower.connection);
    defer {
        client.host.disconnected(&follower.connection);
        follower.clearLines();
        alloc.free(follower.session_id);
    }
    var follower_created = try follower.call("_reirin/session/create", .{ .workspace_root = home.root, .environment = .{ .HOME = home.home } });
    defer follower_created.deinit();
    follower.session_id = try alloc.dupe(u8, follower_created.result().object.get("session").?.object.get("session_id").?.string);
    // The minimal test kernel skips startup settings; each write below
    // resolves every live session from its explicit choice or the profile.

    const Write = struct { kind: enum { menu, slash }, text: []const u8, mode: PermissionMode };
    // Menu, `/permissions` and `/settings permission_mode` are one write.
    for ([_]Write{
        .{ .kind = .menu, .text = "auto", .mode = .auto },
        .{ .kind = .slash, .text = "/permissions ask", .mode = .ask },
        .{ .kind = .slash, .text = "/settings permission_mode auto", .mode = .auto },
    }) |write| {
        var response = switch (write.kind) {
            .menu => try client.call("_reirin/settings/set", .{ .session_id = client.session_id, .scope = "profile", .workspace_root = home.root, .id = "permission_mode", .value = write.text }),
            .slash => try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = write.text }),
        };
        defer response.deinit();
        try std.testing.expectEqual(write.mode, client.session().state().?.permission_mode);
        try std.testing.expectEqual(write.mode, follower.session().state().?.permission_mode);
        try std.testing.expectEqual(PermissionMode.ask, pinned.session().state().?.permission_mode);
    }
    // The Settings row shows the session's explicit choice.
    var own = try pinned.call("_reirin/command/execute", .{ .session_id = pinned.session_id, .line = "/permissions auto" });
    defer own.deinit();
    try std.testing.expectEqual(PermissionMode.auto, pinned.session().state().?.permission_mode);
    var menu = try pinned.call("_reirin/settings/set", .{ .session_id = pinned.session_id, .scope = "profile", .workspace_root = home.root, .id = "permission_mode", .value = "ask" });
    defer menu.deinit();
    try std.testing.expectEqual(PermissionMode.ask, pinned.session().state().?.permission_mode);
    var shown = try pinned.call("_reirin/settings/get", .{ .session_id = pinned.session_id, .scope = "profile", .workspace_root = home.root });
    defer shown.deinit();
    for (shown.result().object.get("rows").?.array.items) |row| {
        if (fieldEquals(row, "id", "permission_mode")) try std.testing.expect(fieldEquals(row, "value", "ask"));
    }
    try std.testing.expectEqual(PermissionMode.auto, client.session().state().?.permission_mode);
}

test "SessionHost acknowledgement persistence failures return requester localized messages without session events or sequence gaps" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const i18n = @import("../i18n/i18n.zig");
    const messages = @import("../i18n/messages/app_commands.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", "{\"yolo_acknowledged\":false}");
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.home_override = null;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    var reader = RouteClient{ .alloc = alloc, .host = client.host, .connection = undefined };
    reader.connection = .{ .id = 821, .info = .{ .kind = .desktop, .reirin = true, .locale = "ja" }, .ctx = &reader, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    client.host.connected(&reader.connection);
    defer {
        client.host.disconnected(&reader.connection);
        reader.clearLines();
    }
    var attached = try reader.call("_reirin/session/attach", .{ .session_id = client.session_id, .workspace_root = home.root });
    defer attached.deinit();
    const original_seq = client.session().events.last_seq;
    const original_lines = client.lines.items.len;
    const original_reader_lines = reader.lines.items.len;
    inline for (.{ i18n.Locale.en, i18n.Locale.zh, i18n.Locale.ja }, 0..) |locale, index| {
        var requester = RouteClient{ .alloc = alloc, .host = client.host, .connection = undefined };
        requester.connection = .{ .id = 830 + index, .info = .{ .kind = .tui, .reirin = true, .locale = @tagName(locale) }, .ctx = &requester, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
        const configure = try std.json.parseFromSlice(std.json.Value, alloc, "{\"environment\":{}}", .{});
        defer configure.deinit();
        try client.host.configureConnection(&requester.connection, configure.value);
        client.host.connected(&requester.connection);
        defer {
            client.host.disconnected(&requester.connection);
            requester.clearLines();
        }
        var failed = try requester.call("_reirin/permissions/acknowledge_full_access", @as(struct {}, .{}));
        defer failed.deinit();
        try std.testing.expect(!failed.result().object.get("acknowledged").?.bool);
        var expected: std.Io.Writer.Allocating = .init(alloc);
        defer expected.deinit();
        try messages.format(&expected.writer, locale, .settings_not_saved, .{ messages.text(locale, .process_only), "HomeNotSet" });
        try std.testing.expectEqualStrings(expected.written(), failed.result().object.get("message").?.string);
        try std.testing.expectEqual(@as(usize, 1), requester.lines.items.len);
        try std.testing.expectEqual(original_lines, client.lines.items.len);
        try std.testing.expectEqual(original_reader_lines, reader.lines.items.len);
        try std.testing.expectEqual(original_seq, client.session().events.last_seq);
    }
    const settings_path = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "settings.json" });
    defer alloc.free(settings_path);
    const retained = try test_env.readAbsoluteFile(alloc, settings_path, 65536);
    defer alloc.free(retained);
    try std.testing.expectEqualStrings("{\"yolo_acknowledged\":false}", retained);
}

fn seedSnapshotChild(parent: *session_host.SessionHost, child_id: []const u8) !@import("../session/session_store.zig").LoadedWritableSession {
    const alloc = parent.alloc;
    const active = parent.state().?;
    const store = &active.store.?;
    const child_registry = @import("../subagent/child_state.zig");
    const authority: child_registry.Store = .{ .sessions = store, .parent_id = parent.id() };
    var writable = try store.startWritableSession(alloc, .{
        .id = @constCast(child_id),
        .origin_workspace_root = @constCast(active.workspace_root),
        .workspace_root = @constCast(active.workspace_root),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .preferences = .{ .provider = active.provider, .model = @constCast(active.model), .effort = active.effort, .fast_mode = active.fast_mode },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .subagent_child = true,
    });
    errdefer writable.deinit(alloc);
    try authority.markChildSession(alloc, child_id);
    var children = try authority.load(alloc);
    defer children.deinit(alloc);
    try children.appendPersistent(alloc, child_id, child_id, "private child system overlay", .{ .id = @constCast("snapshot-work"), .message = @constCast("Inspect the child conversation"), .created_at_ms = 1 });
    try children.finish(alloc, 0, child_id, "snapshot-work", .completed, null);
    try authority.save(alloc, children);
    return writable;
}

/// Commits a fixture turn the way product callers do: inline tool results
/// become session artifacts before the conversation frames append.
fn commitFixtureTurn(writable: *@import("../session/session_store.zig").LoadedWritableSession, turn: @import("../shared/types.zig").HistoryTurn, timestamp_ms: i64) !void {
    const types = @import("../shared/types.zig");
    const alloc = std.testing.allocator;
    var prepared = try types.dupeHistoryTurn(alloc, turn);
    defer types.freeHistoryTurn(alloc, prepared);
    try writable.prepareHistoryTurnForCommit(alloc, &prepared);
    _ = try writable.appendEvent(alloc, .{ .history_turn_committed = .{ .conversation_language = .literal("en"), .total_input_tokens = 0, .total_output_tokens = 0, .turn = prepared } }, timestamp_ms);
}

test "SessionHost child snapshot sampling retains live registry activity without publishing events" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.cooperative = true;
    const host = try host_mod.Host.create(alloc, .{ .cfg = cfg });
    defer host.destroy();
    const parent = try host.registry.create(.{ .workspace_root = home.root });
    const initial = try parent.snapshot(alloc, .en);
    alloc.free(initial);
    var child = try seedSnapshotChild(parent, "snapshot-live-child");
    defer child.deinit(alloc);
    const child_state = @import("../subagent/child_state.zig");
    const authority: child_state.Store = .{ .sessions = &parent.state().?.store.?, .parent_id = parent.id() };
    var children = try authority.load(alloc);
    defer children.deinit(alloc);
    const live_child = children.findById(child.active_id).?;
    live_child.active = try (child_state.ActiveWork{ .id = @constCast("snapshot-live-work"), .root_turn_id = 88, .message = @constCast("Continue reading"), .created_at_ms = 1 }).clone(alloc);
    live_child.phase = .running;
    try authority.save(alloc, children);
    const seq = parent.events.last_seq;
    for (0..2) |_| {
        const bytes = try parent.snapshot(alloc, .en);
        defer alloc.free(bytes);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(seq, parent.events.last_seq);
        try std.testing.expectEqual(seq, @as(u64, @intCast(parsed.value.object.get("seq").?.integer)));
        const activity = parsed.value.object.get("activity").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), activity.len);
        try std.testing.expect(fieldEquals(activity[0], "id", child.active_id));
        try std.testing.expect(fieldEquals(activity[0], "title", child.active_id));
        try std.testing.expect(fieldEquals(activity[0], "kind", "subagent"));
    }
    try children.finish(alloc, 88, child.active_id, "snapshot-live-work", .completed, null);
    try authority.save(alloc, children);
    const terminal_bytes = try parent.snapshot(alloc, .en);
    defer alloc.free(terminal_bytes);
    const terminal = try std.json.parseFromSlice(std.json.Value, alloc, terminal_bytes, .{});
    defer terminal.deinit();
    try std.testing.expectEqual(@as(usize, 0), terminal.value.object.get("activity").?.array.items.len);
    try std.testing.expectEqual(seq, parent.events.last_seq);
}

test "child snapshot authorizes attached parent and retains full history beside the child writer" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const host = try host_mod.Host.create(alloc, .{ .cfg = config(home.home, &gateway) });
    defer host.destroy();
    const parent = try host.registry.create(.{ .workspace_root = home.root });
    const foreign_parent = try host.registry.create(.{ .workspace_root = home.root });
    var child = try seedSnapshotChild(parent, "snapshot-owned-child");
    defer child.deinit(alloc);
    var foreign = try seedSnapshotChild(foreign_parent, "snapshot-foreign-child");
    defer foreign.deinit(alloc);
    const types = @import("../shared/types.zig");
    var calls = [_]types.ToolCall{.{ .id = "child-read", .name = "read_file", .arguments_json = "{\"path\":\"child.zig\"}" }};
    var results = [_]types.PersistedToolResult{.{ .tool_call_id = @constCast("child-read"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast("actual child file contents"), .output_bytes = 26, .stored_output_bytes = 26 }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("CHILD_FULL_USER") }, .assistant = @constCast("CHILD_FULL_ASSISTANT"), .execution = .{ .tool_steps = &steps } } };
    try commitFixtureTurn(&child, turn, 2);
    var capture: ResponseCapture = .{ .alloc = alloc };
    defer capture.deinit();
    var connection = capture.connection(1801, false);
    host.connected(&connection);
    const secret_payload = try std.json.parseFromSlice(std.json.Value, alloc, "{\"prompt\":\"PRIVATE_CHILD_SECRET_PROMPT\",\"field_label\":\"Token\"}", .{});
    defer secret_payload.deinit();
    _ = try parent.interactions.open(.{ .kind = .secret, .title = .{ .literal = "PRIVATE_CHILD_SECRET_TITLE" }, .origin = .{ .kind = .child, .label = child.active_id }, .payload = secret_payload.value });
    try attach(&host.registry, parent, &connection);
    const query = .{ .session_id = parent.id(), .child_session_id = child.active_id };
    var first = try capture.request(host, &connection, "_reirin/session/child_snapshot", query);
    defer first.deinit();
    try std.testing.expect(first.value.object.get("error") == null);
    const snapshot = first.value.object.get("result").?;
    try std.testing.expect(snapshot.object.get("snapshot") == null);
    try std.testing.expectEqualStrings(child.active_id, snapshot.object.get("session").?.object.get("session_id").?.string);
    try std.testing.expectEqual(@as(usize, 0), snapshot.object.get("interactions").?.array.items.len);
    inline for (.{ "session", "seq", "blocks", "draft", "interactions", "status", "progress", "activity", "children", "background", "usage", "config" }) |key| try std.testing.expect(snapshot.object.contains(key));
    const config_value = snapshot.object.get("config").?;
    try std.testing.expect(config_value.object.get("full_access_acknowledged").? == .bool);
    var expected_model = @import("transcript.zig").TranscriptModel.init(alloc);
    defer expected_model.deinit();
    try expected_model.fromHistory(&.{turn});
    const expected_raw = try std.json.Stringify.valueAlloc(alloc, .{ .blocks = expected_model.blocks.items }, .{});
    defer alloc.free(expected_raw);
    var expected_parsed = try std.json.parseFromSlice(std.json.Value, alloc, expected_raw, .{});
    defer expected_parsed.deinit();
    const expected_localized = try @import("encode.zig").snapshot(alloc, expected_parsed.value, .en);
    defer alloc.free(expected_localized);
    const expected = try std.json.parseFromSlice(std.json.Value, alloc, expected_localized, .{});
    defer expected.deinit();
    const expected_blocks = try std.json.Stringify.valueAlloc(alloc, expected.value.object.get("blocks").?, .{});
    defer alloc.free(expected_blocks);
    const actual_blocks = try std.json.Stringify.valueAlloc(alloc, snapshot.object.get("blocks").?, .{});
    defer alloc.free(actual_blocks);
    try std.testing.expectEqualStrings(expected_blocks, actual_blocks);
    try child.requireWritable();
    _ = try child.commitContextCompaction(alloc, .{ .summary = @constCast("<context_handoff>CHILD_ARCHIVE_CHECKPOINT</context_handoff>"), .removed_turn_count = 1, .compaction_count = 1 }, null, null, 3);
    _ = try child.appendEvent(alloc, .{ .history_turn_committed = .{ .conversation_language = .literal("en"), .total_input_tokens = 0, .total_output_tokens = 0, .turn = .{ .assistant = .{ .user = .{ .text = @constCast("LATER_CHILD_USER") }, .assistant = @constCast("LATER_CHILD_ANSWER") } } } }, 4);
    var later = try capture.request(host, &connection, "_reirin/session/child_snapshot", query);
    defer later.deinit();
    const later_json = try std.json.Stringify.valueAlloc(alloc, later.value, .{});
    defer alloc.free(later_json);
    try std.testing.expect(std.mem.find(u8, later_json, "LATER_CHILD_ANSWER") != null);
    try std.testing.expect(std.mem.find(u8, later_json, "CHILD_FULL_USER") != null);
    try std.testing.expect(std.mem.find(u8, later_json, "CHILD_FULL_ASSISTANT") != null);
    try std.testing.expect(std.mem.find(u8, later_json, "actual child file contents") != null);
    try std.testing.expect(std.mem.find(u8, later_json, "CHILD_ARCHIVE_CHECKPOINT") == null);
    var saw_checkpoint = false;
    for (later.value.object.get("result").?.object.get("blocks").?.array.items) |block| {
        if (fieldEquals(block, "kind", "context") and fieldEquals(block, "text", @import("../i18n/i18n.zig").app_commands.text(.en, .compact_completed))) saw_checkpoint = true;
    }
    try std.testing.expect(saw_checkpoint);
    try std.testing.expect(std.mem.find(u8, later_json, "PRIVATE_CHILD_SECRET") == null);
    try std.testing.expectEqual(@as(usize, 2), host.registry.sessions.count());
    try std.testing.expect(host.registry.get(child.active_id) == null);
    connection.info.locale = "ja";
    const i18n = @import("../i18n/i18n.zig");
    inline for (.{ "snapshot-foreign-child", "snapshot-unknown-child" }) |rejected_id| {
        var rejected = try capture.request(host, &connection, "_reirin/session/child_snapshot", .{ .session_id = parent.id(), .child_session_id = rejected_id });
        defer rejected.deinit();
        const err = rejected.value.object.get("error").?;
        try std.testing.expectEqualStrings("invalid_params", err.object.get("data").?.object.get("code").?.string);
        try std.testing.expectEqualStrings(i18n.app_commands.text(.ja, .host_error_invalid_params), err.object.get("message").?.string);
    }
    var unattached = try capture.request(host, &connection, "_reirin/session/child_snapshot", .{ .session_id = foreign_parent.id(), .child_session_id = foreign.active_id });
    defer unattached.deinit();
    try std.testing.expectEqualStrings("invalid_params", unattached.value.object.get("error").?.object.get("data").?.object.get("code").?.string);
}

test "child snapshot observes real later child source and parent refresh events then retires before parking" {
    try test_tier.requireSlow();
    const Gate = struct {
        first: std.Io.Event = .unset,
        second: std.Io.Event = .unset,
        next: std.Io.Event = .unset,
        overflow: std.Io.Event = .unset,
        next_overflow: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        chunks: usize = 0,

        fn chunk(raw: *anyopaque, _: stream_provider.ModelRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.chunks += 1;
            if (self.chunks == 1) {
                self.first.set(io_mod.getIo());
                try self.next.waitTimeout(io_mod.getIo(), wait_timeout);
            } else if (self.chunks == 2) {
                self.second.set(io_mod.getIo());
                try self.next_overflow.waitTimeout(io_mod.getIo(), wait_timeout);
            } else {
                self.overflow.set(io_mod.getIo());
                try self.release.waitTimeout(io_mod.getIo(), wait_timeout);
            }
        }
    };
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const oversized = try alloc.alloc(u8, 2 * 1024 * 1024);
    defer alloc.free(oversized);
    @memset(oversized, 'x');
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{ "CHILD_LIVE_FIRST", "_LATER", oversized }, .content = "CHILD_LIVE_FIRST_LATER" }});
    defer gateway.deinit();
    var gate: Gate = .{};
    gateway.on_content_chunk_ctx = &gate;
    gateway.on_content_chunk = Gate.chunk;
    const host = try host_mod.Host.create(alloc, .{ .cfg = config(home.home, &gateway) });
    defer host.destroy();
    defer gate.release.set(io_mod.getIo());
    defer gate.next.set(io_mod.getIo());
    defer gate.next_overflow.set(io_mod.getIo());
    const parent = try host.registry.create(.{ .workspace_root = home.root });
    var capture: ResponseCapture = .{ .alloc = alloc };
    defer capture.deinit();
    var connection = capture.connection(1802, false);
    host.connected(&connection);
    try attach(&host.registry, parent, &connection);
    const children = parent.runtime.dispatch_subagent_host orelse return error.MissingChildHost;
    const model_contract = @import("../subagent/model_contract.zig");
    var request = try model_contract.validateRequest(alloc, .{ .run = .{ .task = "Show actual live child source" } });
    defer request.deinit(alloc);
    const active = parent.state().?;
    const receipt = try children.executeManaged(alloc, &request, .{
        .caller_id = parent.id(),
        .invocation_id = "child-snapshot-live",
        .root_turn_id = 41,
        .defaults = .{ .provider = active.provider, .model = active.model, .effort = active.effort, .fast_mode = active.fast_mode, .conversation_language = .literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
    });
    defer alloc.free(receipt.body);
    const parsed_receipt = try std.json.parseFromSlice(std.json.Value, alloc, receipt.body, .{});
    defer parsed_receipt.deinit();
    const child_id = parsed_receipt.value.object.get("child_id").?.string;
    const work_id = parsed_receipt.value.object.get("work_id").?.string;
    try gate.first.waitTimeout(io_mod.getIo(), wait_timeout);
    try parent.poll();
    try capture.children_changed.waitTimeout(io_mod.getIo(), wait_timeout);
    const before = parent.events.last_seq;
    var first = try capture.request(host, &connection, "_reirin/session/child_snapshot", .{ .session_id = parent.id(), .child_session_id = child_id });
    defer first.deinit();
    const first_json = try std.json.Stringify.valueAlloc(alloc, first.value, .{});
    defer alloc.free(first_json);
    try std.testing.expect(std.mem.find(u8, first_json, "CHILD_LIVE_FIRST") != null);
    try std.testing.expect(std.mem.find(u8, first_json, "_LATER") == null);
    host.registry.detach(parent.id(), connection.id);
    parent.idle_since_ms = 0;
    try host.registry.parkIdle(registry_mod.park_after_ms + 1);
    try std.testing.expect(parent.state() != null);
    try std.testing.expect(parent.liveness().retained_work);
    try std.testing.expectError(error.SessionBusy, parent.park());
    const keep_alive = host.keepAlive();
    try std.testing.expect(keep_alive.active() and keep_alive.retained_work);
    try std.testing.expectEqual(@as(usize, 0), keep_alive.running_turns);
    try std.testing.expectEqual(@as(usize, 0), keep_alive.background_roots);
    try attach(&host.registry, parent, &connection);
    capture.children_changed = .unset;
    gate.next.set(io_mod.getIo());
    try gate.second.waitTimeout(io_mod.getIo(), wait_timeout);
    try parent.poll();
    try capture.children_changed.waitTimeout(io_mod.getIo(), wait_timeout);
    var saw_children = false;
    switch (parent.events.replay(before)) {
        .snapshot => return error.UnexpectedReplayGap,
        .events => |events| for (events) |entry| {
            if (fieldEquals(entry.event, "type", "children")) saw_children = true;
        },
    }
    try std.testing.expect(saw_children);
    var later = try capture.request(host, &connection, "_reirin/session/child_snapshot", .{ .session_id = parent.id(), .child_session_id = child_id });
    defer later.deinit();
    const later_json = try std.json.Stringify.valueAlloc(alloc, later.value, .{});
    defer alloc.free(later_json);
    try std.testing.expect(std.mem.find(u8, later_json, "CHILD_LIVE_FIRST_LATER") != null);
    try std.testing.expectEqual(@as(usize, 0), later.value.object.get("result").?.object.get("interactions").?.array.items.len);
    gate.next_overflow.set(io_mod.getIo());
    try gate.overflow.waitTimeout(io_mod.getIo(), wait_timeout);
    var stale = try capture.request(host, &connection, "_reirin/session/child_snapshot", .{ .session_id = parent.id(), .child_session_id = child_id });
    defer stale.deinit();
    try std.testing.expect(stale.value.object.get("error") == null);
    try std.testing.expectEqual(@as(usize, 0), stale.value.object.get("result").?.object.get("blocks").?.array.items.len);
    gate.release.set(io_mod.getIo());
    const settled = try children.managed.wait(41, child_id, work_id, .{ .clock = .awake, .raw = .fromSeconds(10) });
    try std.testing.expectEqual(@import("../subagent/child_state.zig").Outcome.completed, settled.outcome.?);
    var retired_output = std.Io.Writer.Discarding.init(&.{});
    try std.testing.expect(try children.readChildObservation(alloc, .en, child_id, &retired_output.writer) == null);
    var complete = try capture.request(host, &connection, "_reirin/session/child_snapshot", .{ .session_id = parent.id(), .child_session_id = child_id });
    defer complete.deinit();
    try std.testing.expect(!complete.value.object.get("result").?.object.get("session").?.object.get("running").?.bool);
    try std.testing.expect(host.registry.get(child_id) == null);
    host.registry.detach(parent.id(), connection.id);
    // The settled child admits the idle parent's report continuation; it is
    // ordinary root work and must finish before the parent can park.
    try parent.poll();
    parent.backgrounds.join();
    try parent.poll();
    try parent.park();
    try std.testing.expect(parent.state() == null);
}

test "SessionHost rich root capture preserves first before bytes and binds after bytes to its final durable terminal" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var registry = try registry_mod.Registry.init(alloc, config(home.home, &gateway));
    defer registry.deinit();
    const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    const capture = @import("engine/workspace_capture.zig");
    const root = try host.backgrounds.prepare(.{ .request = "first handoff pass", .base_state = host.state().?, .file_snapshots = true });
    defer host.backgrounds.discard(root);
    try capture.before(&host.runtime, &root.state, &root.workspace_capture, true, false);
    const before = try alloc.dupe(u8, root.workspace_capture.provenance.before_reference orelse return error.MissingBeforeCheckpoint);
    defer alloc.free(before);
    var lease = try capture.acquireWriter(&host.runtime, &root.state);
    defer lease.release();
    try root.appendHistoryTurn(.{ .assistant = .{ .user = .{ .text = @constCast("first handoff pass") }, .assistant = @constCast("first answer") } });
    const first_terminal = root.workspace_capture.after_id orelse return error.MissingFirstTerminal;
    try root.appendHistoryTurn(.{ .assistant = .{ .user = .{ .text = @constCast("second handoff pass") }, .assistant = @constCast("final answer") } });
    const final_terminal = root.workspace_capture.after_id orelse return error.MissingFinalTerminal;
    try std.testing.expect(final_terminal > first_terminal);
    try std.testing.expectEqualStrings(before, root.workspace_capture.provenance.before_reference.?);
    lease.release();
    capture.after(&host.runtime, &root.state, &root.workspace_capture, root);
    host.runtime.workspace_capture.wait();
    var tree = try host.state().?.store.?.treeSnapshot(alloc, host.id());
    defer tree.deinit();
    try std.testing.expect(tree.entries[@intCast(first_terminal - 1)].checkpoint == null);
    try std.testing.expect(tree.entries[@intCast(final_terminal - 1)].checkpoint != null);
    var users: usize = 0;
    for (tree.entries) |entry| {
        if (entry.kind != .user) continue;
        if (users == 0) {
            try std.testing.expectEqualStrings(before, entry.before_checkpoint orelse return error.MissingFirstBeforeCheckpoint);
        } else try std.testing.expect(entry.before_checkpoint == null);
        users += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), users);
}

test "SessionHost upload draft admission cancel restore and last owner reclamation survive disconnect and park" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"image lifetime"}, .content = "image lifetime" }});
    defer gateway.deinit();
    var held: HeldProvider = .{};
    held.install(&gateway);
    var cfg = config(home.home, &gateway);
    cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider(), .fallback_model_capabilities_fn = snapshotVisionCapabilities };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    const png = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(snapshot_png));
    defer alloc.free(png);
    try std.base64.standard.Decoder.decode(png, snapshot_png);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(png, &digest, .{});
    const sha256 = std.fmt.bytesToHex(digest, .lower);
    var uploaded = try client.call("_reirin/blob/put", .{ .mime_type = "image/png", .name = "lifetime.png", .size = png.len, .sha256 = &sha256 });
    defer uploaded.deinit();
    const blob_id = uploaded.result().object.get("blob_id").?.string;
    var chunked = try client.call("_reirin/blob/chunk", .{ .blob_id = blob_id, .offset = 0, .data_b64 = snapshot_png });
    defer chunked.deinit();
    var pasted = try client.call("_reirin/clipboard/image", .{ .session_id = client.session_id, .blob_id = blob_id });
    defer pasted.deinit();
    const session = client.session();
    var ready = try session.drafts.?.snapshot(alloc);
    defer ready.deinit();
    var stale = try client.request("_reirin/draft/update", .{ .session_id = client.session_id, .base_revision = 0, .text = "must reject", .attachments = &.{}, .skills = &.{} });
    defer stale.deinit();
    try std.testing.expect(stale.parsed.value.object.get("error") != null);
    const Fault = struct {
        fn syncFile(_: ?*anyopaque, _: std.Io.File) !void {
            return error.BlobAdmissionBeforePublish;
        }
    };
    session.drafts.?.durable_ops = .{ .sync_file = Fault.syncFile };
    var rejected = try client.request("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = ready.draft.revision, .mode = "prompt" });
    defer rejected.deinit();
    session.drafts.?.durable_ops = .{};
    try std.testing.expect(rejected.parsed.value.object.get("error") != null);
    var unchanged = try session.drafts.?.snapshot(alloc);
    defer unchanged.deinit();
    try std.testing.expectEqual(ready.draft.revision, unchanged.draft.revision);
    try std.testing.expectEqualStrings(blob_id, unchanged.draft.attachments[0].blob_id);
    client.host.disconnected(&client.connection);
    {
        var retained = try client.host.registry.blobs.getVerified(alloc, blob_id);
        defer retained.deinit(alloc);
        try std.testing.expectEqualSlices(u8, png, retained.bytes);
    }
    try session.park();
    {
        var reloaded = try client.host.registry.blobs.getVerified(alloc, blob_id);
        defer reloaded.deinit(alloc);
        try std.testing.expectEqualSlices(u8, png, reloaded.bytes);
    }
    var other: RouteClient = .{ .alloc = alloc, .host = client.host, .connection = undefined };
    defer other.clearLines();
    other.connection = .{ .id = 1403, .info = .{ .kind = .desktop, .reirin = true, .locale = "en" }, .ctx = &other, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    client.host.connected(&other.connection);
    defer client.host.disconnected(&other.connection);
    var attached = try other.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer attached.deinit();
    var accepted = try other.call("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = ready.draft.revision, .mode = "prompt" });
    defer accepted.deinit();
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    {
        var admitted = try client.host.registry.blobs.getVerified(alloc, blob_id);
        defer admitted.deinit(alloc);
        try std.testing.expectEqualSlices(u8, png, admitted.bytes);
    }
    var cancelled = try other.call("_reirin/turn/cancel", .{ .session_id = client.session_id });
    defer cancelled.deinit();
    const restored = cancelled.result().object.get("restored_draft").?;
    try std.testing.expectEqualStrings(blob_id, restored.object.get("attachments").?.array.items[0].object.get("blob_id").?.string);
    held.release.set(io_mod.getIo());
    session.backgrounds.join();
    var cleared = try other.call("_reirin/draft/update", .{ .session_id = client.session_id, .base_revision = restored.object.get("revision").?.integer, .text = "", .attachments = &.{}, .skills = &.{} });
    defer cleared.deinit();
    var detached = try other.call("_reirin/session/detach", .{ .session_id = client.session_id });
    defer detached.deinit();
    try session.park();
    try std.testing.expectError(error.BlobNotFound, client.host.registry.blobs.getVerified(alloc, blob_id));
}

/// `reopened` compares a durable reprojection with the live one. The group's
/// identity and per-call duration are live-only; the tool timestamp is durable.
fn expectArchivedBlockIdentity(before: std.json.Value, after: std.json.Value, reopened: bool) !void {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    for (before.object.get("blocks").?.array.items) |original| {
        const kind = original.object.get("kind").?.string;
        if (!std.mem.eql(u8, kind, "user") and !std.mem.eql(u8, kind, "assistant") and !std.mem.eql(u8, kind, "tool")) continue;
        const id = original.object.get("block_id").?.string;
        const restored = for (after.object.get("blocks").?.array.items) |block| {
            if (fieldEquals(block, "block_id", id)) break block;
        } else return error.ArchivedBlockMissing;
        var expected = original;
        var actual = restored;
        if (reopened and std.mem.eql(u8, kind, "tool")) {
            expected = .{ .object = try original.object.clone(arena.allocator()) };
            actual = .{ .object = try restored.object.clone(arena.allocator()) };
            for ([_][]const u8{ "presentation_group_id", "duration_ms" }) |live_only| {
                _ = expected.object.orderedRemove(live_only);
                _ = actual.object.orderedRemove(live_only);
            }
        }
        const original_json = try std.json.Stringify.valueAlloc(alloc, expected, .{});
        defer alloc.free(original_json);
        const restored_json = try std.json.Stringify.valueAlloc(alloc, actual, .{});
        defer alloc.free(restored_json);
        try std.testing.expectEqualStrings(original_json, restored_json);
    }
}

test "SessionHost real compact preserves full archived blocks tool detail and stable identities across park reopen" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const previous_consent = otel.settings();
    otel.configure(.{ .enabled = false });
    defer otel.configure(previous_consent);
    try test_env.writeTempFile(&home.tmp, "workspace/archive-detail.txt", "ARCHIVED_TOOL_FULL_DETAIL");
    const ToolCall = @import("../shared/types.zig").ToolCall;
    const tool_calls = [_]ToolCall{.{ .id = "archive-old-read", .name = "read_file", .arguments_json = "{\"path\":\"archive-detail.txt\"}" }};
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .tool_calls = &tool_calls },
        .{ .content = "ARCHIVE_FIRST_ANSWER" },
        .{ .content = "ARCHIVE_MIDDLE_ANSWER" },
        .{ .content = "ARCHIVE_LATEST_ANSWER" },
        .{ .content = "Earlier archive facts remain available." },
    });
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    // Native durable storage with cooperative execution gives the public pump a
    // deterministic completion boundary through the normal compaction path.
    // FakeGateway replaces only the provider transport boundary.
    cfg.cooperative = true;
    cfg.allow_native_tools = true;
    cfg.max_read_file_bytes = 1024 * 1024;
    cfg.max_read_file_lines = 1000;
    cfg.max_read_file_line_len = 1024;
    // An unknown window caps the compaction request at twice the source target,
    // below the fixed request cost; minimal hosts read the bundle fallback.
    cfg.provider_set.host_bundle.?.fallback_model_capabilities_fn = fixtureCapabilities;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const requests = [_][]const u8{
        "ARCHIVE_FIRST_REQUEST " ++ "older important fact " ** 256,
        "ARCHIVE_MIDDLE_REQUEST " ++ "middle important fact " ** 256,
        "ARCHIVE_LATEST_REQUEST",
    };
    for (requests) |text| {
        const turn_id = (try client.submitText(text, "prompt")).?;
        defer alloc.free(turn_id);
        try client.session().poll();
        var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn_id, .outcome = "completed" });
        defer finished.deinit();
    }
    const before_json = try client.session().snapshot(alloc, .en);
    defer alloc.free(before_json);
    const before = try std.json.parseFromSlice(std.json.Value, alloc, before_json, .{});
    defer before.deinit();
    const tool_id = for (before.value.object.get("blocks").?.array.items) |block| {
        if (fieldEquals(block, "kind", "tool") and fieldEquals(block, "tool_call_id", "archive-old-read")) break block.object.get("block_id").?.string;
    } else return error.MissingArchivedTool;
    var compacted = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/compact" });
    defer compacted.deinit();
    try client.session().poll();
    try std.testing.expect(!client.session().running.load(.acquire));
    try std.testing.expect(client.session().command_services.compact == null);
    const context = client.session().state().?.session_rt.agent.history.items;
    try std.testing.expect(context.len != 0 and context[0] == .compacted_summary);
    for (context) |turn| if (turn == .assistant) try std.testing.expect(!std.mem.eql(u8, requests[0], turn.assistant.user.text));
    try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[4], "ARCHIVE_FIRST_REQUEST") != null);
    const pre_park_json = try client.session().snapshot(alloc, .en);
    defer alloc.free(pre_park_json);
    const pre_park = try std.json.parseFromSlice(std.json.Value, alloc, pre_park_json, .{});
    defer pre_park.deinit();
    try expectArchivedBlockIdentity(before.value, pre_park.value, false);
    const session = client.session();
    var detached = try client.call("_reirin/session/detach", .{ .session_id = client.session_id });
    defer detached.deinit();
    try session.park();
    try std.testing.expect(session.state() == null);
    var reopened = try client.call("_reirin/session/attach", .{ .session_id = client.session_id, .workspace_root = home.root });
    defer reopened.deinit();
    const restored = reopened.result().object.get("snapshot").?;
    try expectArchivedBlockIdentity(pre_park.value, restored, true);
    var detail = try client.call("_reirin/session/block_detail", .{ .session_id = client.session_id, .block_id = tool_id });
    defer detail.deinit();
    const full = detail.result().object.get("output").?.string;
    try std.testing.expect(std.mem.find(u8, full, "ARCHIVED_TOOL_FULL_DETAIL") != null);
    try std.testing.expectEqualStrings("{\"path\":\"archive-detail.txt\"}", detail.result().object.get("raw_input").?.string);
}

test "SessionHost child snapshot image fetch requires its attached registered parent" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const host = try host_mod.Host.create(alloc, .{ .cfg = config(home.home, &gateway) });
    defer host.destroy();
    const parent = try host.registry.create(.{ .workspace_root = home.root });
    const foreign = try host.registry.create(.{ .workspace_root = home.root });
    var child = try seedSnapshotChild(parent, "blob-image-owned-child");
    defer child.deinit(alloc);
    var fixture = std.heap.ArenaAllocator.init(alloc);
    defer fixture.deinit();
    const a = fixture.allocator();
    const png = try a.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(snapshot_png));
    try std.base64.standard.Decoder.decode(png, snapshot_png);
    try home.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/child-image.png", .data = png });
    const source = try std.fs.path.join(a, &.{ home.root, "child-image.png" });
    const images = @import("../images/image_attachments.zig");
    var image = try images.loadImageAttachment(a, source);
    image.id = 1;
    var temp: ?[]u8 = null;
    const image_dir = try @import("../session/session_store.zig").imageSnapshotStorageDir(a, parent.state().?.store.?.sessions_dir, child.active_id, &temp);
    try images.captureImageSnapshot(a, &image, image_dir);
    var captured_images = [_]@import("../shared/types.zig").ImageAttachment{image};
    const turn: @import("../shared/types.zig").HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("CHILD_IMAGE_AUTHORITY"), .images = &captured_images }, .assistant = @constCast("saved child image") } };
    _ = try child.appendEvent(alloc, .{ .history_turn_committed = .{ .conversation_language = .literal("en"), .total_input_tokens = 0, .total_output_tokens = 0, .turn = turn } }, 2);
    try home.tmp.dir.deleteFile(io_mod.getIo(), "workspace/child-image.png");
    var capture: ResponseCapture = .{ .alloc = alloc };
    defer capture.deinit();
    var connection = capture.connection(1804, false);
    connection.info.reirin = true;
    host.connected(&connection);
    try attach(&host.registry, parent, &connection);
    var snapshot = try capture.request(host, &connection, "_reirin/session/child_snapshot", .{ .session_id = parent.id(), .child_session_id = child.active_id });
    defer snapshot.deinit();
    try std.testing.expect(snapshot.value.object.get("error") == null);
    const blocks = snapshot.value.object.get("result").?.object.get("blocks").?.array.items;
    var blob_id: ?[]const u8 = null;
    for (blocks) |block| {
        if (!fieldEquals(block, "kind", "user")) continue;
        const refs = block.object.get("images").?.array.items;
        if (refs.len != 0) blob_id = refs[0].object.get("blob_id").?.string;
    }
    const id = blob_id orelse return error.MissingChildImage;
    var owned = try capture.request(host, &connection, "_reirin/blob/get", .{ .blob_id = id, .offset = 0, .length = png.len });
    defer owned.deinit();
    try std.testing.expect(owned.value.object.get("error") == null);
    try std.testing.expectEqualStrings(snapshot_png, owned.value.object.get("result").?.object.get("data_b64").?.string);
    host.registry.detach(parent.id(), connection.id);
    try attach(&host.registry, foreign, &connection);
    var rejected = try capture.request(host, &connection, "_reirin/blob/get", .{ .blob_id = id, .offset = 0, .length = png.len });
    defer rejected.deinit();
    try std.testing.expect(rejected.value.object.get("error") != null);
}

fn appendSnapshotChunk(alloc: Allocator, downloaded: *std.ArrayList(u8), response: std.json.Value) !bool {
    const encoded = response.object.get("data_b64").?.string;
    const decoder = std.base64.standard.Decoder;
    const size = try decoder.calcSizeForSlice(encoded);
    const start = downloaded.items.len;
    try downloaded.resize(alloc, start + size);
    try decoder.decode(downloaded.items[start..], encoded);
    return response.object.get("eof").?.bool;
}

fn seedTwoHundredSnapshotBlocks(session: *session_host.SessionHost, alloc: Allocator) !void {
    const text = try alloc.alloc(u8, 96 * 1024);
    defer alloc.free(text);
    @memset(text, 'x');
    var turns: [100]@import("../shared/types.zig").HistoryTurn = undefined;
    for (&turns) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("snapshot history prompt") }, .assistant = text } };
    session.mutex.lockUncancelable(io_mod.getIo());
    defer session.mutex.unlock(io_mod.getIo());
    try session.transcript.fromHistory(&turns);
    session.transcript.clearEvents();
    try std.testing.expectEqual(@as(usize, 200), session.transcript.blocks.items.len);
}

test "SessionHost 200 block snapshot streams losslessly while real turn events arrive and replay without gaps" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"EVENT_DURING_SNAPSHOT_FETCH"}, .content = "FETCH_COMPLETED_WITHOUT_BLOCKING_TURN" }});
    defer gateway.deinit();
    var held: HeldProvider = .{};
    held.install(&gateway);
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    client.connection.frame_limit = 16 * 1024 * 1024;
    try seedTwoHundredSnapshotBlocks(client.session(), alloc);
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer attached.deinit();
    const envelope = attached.result().object;
    try std.testing.expectEqualStrings(client.session_id, envelope.get("session_id").?.string);
    try std.testing.expect(envelope.get("snapshot") == null);
    const cutoff: u64 = @intCast(envelope.get("snapshot_seq").?.integer);
    const blob = envelope.get("snapshot_blob").?.object;
    const id = blob.get("blob_id").?.string;
    try std.testing.expectEqualStrings("application/json", blob.get("mime_type").?.string);
    const name = try std.fmt.allocPrint(alloc, "snapshot-{s}-{d}.json", .{ client.session_id, cutoff });
    defer alloc.free(name);
    try std.testing.expectEqualStrings(name, blob.get("name").?.string);
    try std.testing.expect(blob.get("size").?.integer > @import("snapshot_transport.zig").max_inline_snapshot_bytes);
    // Leave a second connection-owned download outstanding to exercise close.
    var abandoned = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer abandoned.deinit();
    const abandoned_id = abandoned.result().object.get("snapshot_blob").?.object.get("blob_id").?.string;
    var expected = try client.host.registry.blobs.getVerified(alloc, id);
    defer expected.deinit(alloc);
    const snapshot = try std.json.parseFromSlice(std.json.Value, alloc, expected.bytes, .{});
    defer snapshot.deinit();
    try std.testing.expectEqual(cutoff, @as(u64, @intCast(snapshot.value.object.get("seq").?.integer)));
    const blocks = snapshot.value.object.get("blocks").?.array.items;
    try std.testing.expectEqual(@as(usize, 200), blocks.len);
    for (blocks, 0..) |block, index| {
        const text = block.object.get("text").?.string;
        if (index % 2 == 0) try std.testing.expectEqualStrings("snapshot history prompt", text) else {
            try std.testing.expectEqual(@as(usize, 96 * 1024), text.len);
            try std.testing.expect(std.mem.allEqual(u8, text, 'x'));
        }
    }
    var downloaded: std.ArrayList(u8) = .empty;
    defer downloaded.deinit(alloc);
    {
        var first = try client.call("_reirin/blob/get", .{ .blob_id = id, .offset = 0, .length = 64 * 1024 });
        defer first.deinit();
        try std.testing.expect(!try appendSnapshotChunk(alloc, &downloaded, first.result()));
    }
    const turn_id = (try client.submitText("Continue while my snapshot is downloading", "prompt")) orelse return error.MissingSnapshotConcurrentTurn;
    defer alloc.free(turn_id);
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    try std.testing.expect(downloaded.items.len < expected.bytes.len);
    held.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn_id, .after = attached.index + 1 });
    defer finished.deinit();
    var idle = try client.wait(.{ .event_type = "status", .after = finished.index + 1 });
    defer idle.deinit();
    try std.testing.expectEqualStrings("idle", idle.params().object.get("status").?.object.get("phase").?.string);
    try std.testing.expect(@as(u64, @intCast(finished.params().object.get("seq").?.integer)) > cutoff);
    // Actual provider events and terminal idle precede the final download GET.
    var eof = false;
    while (!eof) {
        var chunk = try client.call("_reirin/blob/get", .{ .blob_id = id, .offset = downloaded.items.len, .length = 512 * 1024 });
        defer chunk.deinit();
        eof = try appendSnapshotChunk(alloc, &downloaded, chunk.result());
    }
    try std.testing.expectEqualStrings(expected.bytes, downloaded.items);
    try std.testing.expectError(error.BlobNotFound, client.host.registry.blobs.borrow(id));
    // Finalizing the streamed assistant block preserves unrelated earlier turn events,
    // so replaying from the snapshot cutoff delivers every post-snapshot event without gaps.
    const watermark = blk: {
        const session = client.session();
        session.mutex.lockUncancelable(io_mod.getIo());
        defer session.mutex.unlock(io_mod.getIo());
        break :blk session.events.snapshot_watermark;
    };
    const finished_seq: u64 = @intCast(finished.params().object.get("seq").?.integer);
    try std.testing.expect(watermark <= cutoff);
    try std.testing.expect(cutoff < finished_seq);
    var replay = try client.call("_reirin/session/attach", .{ .session_id = client.session_id, .since_seq = cutoff });
    defer replay.deinit();
    const replay_from = replay.result().object.get("replay_from") orelse return error.MissingReplayFrom;
    try std.testing.expectEqual(cutoff + 1, @as(u64, @intCast(replay_from.integer)));
    client.mutex.lockUncancelable(io_mod.getIo());
    {
        defer client.mutex.unlock(io_mod.getIo());
        var live: std.ArrayList([]const u8) = .empty;
        defer live.deinit(alloc);
        var next = cutoff + 1;
        var saw_provider_delta = false;
        for (client.lines.items[attached.index + 1 .. replay.index]) |line| {
            try std.testing.expect(line.len <= client.connection.frame_limit.?);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
            defer parsed.deinit();
            if (!fieldEquals(parsed.value, "method", "_reirin/session/event")) continue;
            if (std.mem.find(u8, line, "EVENT_DURING_SNAPSHOT_FETCH") != null) saw_provider_delta = true;
            const seq: u64 = @intCast(parsed.value.object.get("params").?.object.get("seq").?.integer);
            try std.testing.expectEqual(next, seq);
            next += 1;
            if (seq > cutoff) try live.append(alloc, line);
        }
        try std.testing.expect(live.items.len > 0);
        try std.testing.expect(saw_provider_delta);
        var index: usize = 0;
        for (client.lines.items[replay.index + 1 ..]) |line| {
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
            defer parsed.deinit();
            if (!fieldEquals(parsed.value, "method", "_reirin/session/event")) continue;
            if (index < live.items.len) try std.testing.expectEqualStrings(live.items[index], line);
            index += 1;
        }
        try std.testing.expect(index >= live.items.len);
    }
    // An out-of-range cursor beyond the latest event falls back to a fresh snapshot.
    const beyond_seq = blk: {
        const session = client.session();
        session.mutex.lockUncancelable(io_mod.getIo());
        defer session.mutex.unlock(io_mod.getIo());
        break :blk session.events.last_seq + 1;
    };
    var stale = try client.call("_reirin/session/attach", .{ .session_id = client.session_id, .since_seq = beyond_seq });
    defer stale.deinit();
    try std.testing.expect(stale.result().object.get("replay_from") == null);
    try std.testing.expect(stale.result().object.get("snapshot_blob") != null);
    client.host.disconnected(&client.connection);
    try std.testing.expectError(error.BlobNotFound, client.host.registry.blobs.borrow(abandoned_id));
}

test "SessionHost in process 200 block snapshots remain inline above framed threshold" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    try std.testing.expect(client.connection.frame_limit == null);
    try seedTwoHundredSnapshotBlocks(client.session(), alloc);
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer attached.deinit();
    const result = attached.result().object;
    try std.testing.expectEqualStrings(client.session_id, result.get("session_id").?.string);
    try std.testing.expect(result.get("snapshot_blob") == null);
    try std.testing.expectEqual(@as(usize, 200), result.get("snapshot").?.object.get("blocks").?.array.items.len);
    try std.testing.expect(client.lines.items[attached.index].len > @import("snapshot_transport.zig").max_inline_snapshot_bytes);
    try std.testing.expectEqual(@as(u32, 0), client.host.registry.blobs.blobs.count());
}

test "SessionHost cold attach preserves unavailable saved draft refs while rejecting fabricated replacements" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const cfg = config(home.home, &gateway);
    const id = session_id: {
        const initial = try host_mod.Host.create(alloc, .{ .cfg = cfg });
        defer initial.destroy();
        const created = try initial.registry.create(.{ .workspace_root = home.root });
        break :session_id try alloc.dupe(u8, created.id());
    };
    defer alloc.free(id);
    const directory = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "sessions", id });
    defer alloc.free(directory);
    const drafts = @import("drafts.zig");
    const missing = [_]drafts.BlobRef{.{ .blob_id = "blob-1", .mime_type = "image/png", .size = 42, .name = "preserved.png" }};
    {
        var saved = try drafts.Store.open(alloc, directory);
        defer saved.deinit();
        _ = try saved.update(0, "preserved unavailable attachment", &missing, &.{}, null, null);
    }
    const host = try host_mod.Host.create(alloc, .{ .cfg = cfg });
    defer host.destroy();
    var capture: ResponseCapture = .{ .alloc = alloc };
    defer capture.deinit();
    var connection = capture.connection(1805, false);
    connection.info.reirin = true;
    host.connected(&connection);
    var attached = try capture.request(host, &connection, "_reirin/session/attach", .{ .session_id = id });
    defer attached.deinit();
    try std.testing.expect(attached.value.object.get("error") == null);
    const draft = attached.value.object.get("result").?.object.get("snapshot").?.object.get("draft").?;
    try std.testing.expectEqualStrings("preserved unavailable attachment", draft.object.get("text").?.string);
    try std.testing.expectEqualStrings("blob-1", draft.object.get("attachments").?.array.items[0].object.get("blob_id").?.string);
    var edited = try capture.request(host, &connection, "_reirin/draft/update", .{ .session_id = id, .base_revision = 1, .text = "edited text, same unavailable attachment", .attachments = &missing, .skills = &.{} });
    defer edited.deinit();
    try std.testing.expect(edited.value.object.get("error") == null);
    var rejected = try capture.request(host, &connection, "_reirin/draft/update", .{ .session_id = id, .base_revision = 2, .text = "must reject fabricated replacement", .attachments = &[_]drafts.BlobRef{.{ .blob_id = "blob-2", .mime_type = "image/png", .size = 42 }}, .skills = &.{} });
    defer rejected.deinit();
    try std.testing.expect(rejected.value.object.get("error") != null);
    var unchanged = try host.registry.get(id).?.drafts.?.snapshot(alloc);
    defer unchanged.deinit();
    try std.testing.expectEqual(@as(u64, 2), unchanged.draft.revision);
    try std.testing.expectEqualStrings("edited text, same unavailable attachment", unchanged.draft.text);
    try std.testing.expectEqualStrings("blob-1", unchanged.draft.attachments[0].blob_id);
}

test "SessionHost cancellation status stays cancelling until authoritative terminal" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const Hold = struct {
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,

        fn chunk(raw: *anyopaque, _: stream_provider.ModelRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.entered.set(io_mod.getIo());
            self.release.waitUncancelable(io_mod.getIo());
        }
    };
    var hold: Hold = .{};
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"Held provider response."}, .content = "Held provider response." }});
    defer gateway.deinit();
    gateway.on_content_chunk_ctx = &hold;
    gateway.on_content_chunk = Hold.chunk;
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    defer hold.release.set(io_mod.getIo());
    const turn_id = (try client.submitText("Hold this request while I cancel it.", "prompt")).?;
    defer alloc.free(turn_id);
    try hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    const before_cancel = captured: {
        client.mutex.lockUncancelable(io_mod.getIo());
        defer client.mutex.unlock(io_mod.getIo());
        break :captured client.lines.items.len;
    };
    var cancelled = try client.call("_reirin/turn/cancel", .{ .session_id = client.session_id, .turn_id = turn_id });
    defer cancelled.deinit();
    client.host.poll();
    var pending = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer pending.deinit();
    const status = pending.result().object.get("snapshot").?.object.get("status").?.object;
    try std.testing.expectEqualStrings("cancelling", status.get("phase").?.string);
    try std.testing.expect(status.get("cancel_requested") == null);
    try std.testing.expect(client.session().backgrounds.coordinator.foregroundId() != null);
    var saw_cancelling = false;
    {
        client.mutex.lockUncancelable(io_mod.getIo());
        defer client.mutex.unlock(io_mod.getIo());
        for (client.lines.items[before_cancel..]) |line| {
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
            defer parsed.deinit();
            const params = parsed.value.object.get("params") orelse continue;
            if (!fieldEquals(params, "type", "status")) continue;
            const phase = params.object.get("status").?.object.get("phase").?.string;
            if (std.mem.eql(u8, phase, "cancelling")) saw_cancelling = true;
            if (saw_cancelling) try std.testing.expectEqualStrings("cancelling", phase);
        }
    }
    try std.testing.expect(saw_cancelling);
    hold.release.set(io_mod.getIo());
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn_id, .outcome = "cancelled" });
    defer finished.deinit();
    var settled = try client.wait(.{ .after = finished.index + 1, .event_type = "status" });
    defer settled.deinit();
    try std.testing.expectEqualStrings("idle", settled.params().object.get("status").?.object.get("phase").?.string);
    try std.testing.expectEqual(@as(usize, 1), gateway.index);
}

test "SessionHost publishes a complete nonstreaming assistant before question and continues its root" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const preamble = "PRE_QUESTION_START\n\n## Complete Markdown\n\n" ++ "- a complete **Markdown** row with `inline code`\n" ** 96 ++ "\nPRE_QUESTION_END";
    const continuation = "QUESTION_ROOT_CONTINUED";
    const calls = [_]@import("../shared/types.zig").ToolCall{.{
        .id = "host-question",
        .name = "ask_user_question",
        .arguments_json = "{\"questions\":[{\"question\":\"Which runner?\",\"options\":[{\"label\":\"Node\"},{\"label\":\"Bun\"}]}]}",
    }};
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .chunks = &.{ preamble[0..27], preamble[27..] }, .content = preamble, .tool_calls = &calls },
        .{ .chunks = &.{continuation}, .content = continuation },
    });
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.allow_native_tools = true;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const turn_id = (try client.submitText("Ask which runner to use, then continue.", "prompt")).?;
    defer alloc.free(turn_id);
    var opened = try client.wait(.{ .event_type = "interaction_opened" });
    defer opened.deinit();
    const interaction = opened.params().object.get("interaction").?.object;
    try std.testing.expectEqualStrings("question", interaction.get("kind").?.string);
    try std.testing.expectEqualStrings(turn_id, interaction.get("turn_id").?.string);
    try std.testing.expectEqual(@as(usize, 1), gateway.index);
    var published_final = false;
    {
        client.mutex.lockUncancelable(io_mod.getIo());
        defer client.mutex.unlock(io_mod.getIo());
        for (client.lines.items[0..opened.index]) |line| {
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
            defer parsed.deinit();
            const params = parsed.value.object.get("params") orelse continue;
            if (!fieldEquals(params, "type", "block_updated")) continue;
            const block = params.object.get("block") orelse continue;
            if (!fieldEquals(block, "kind", "assistant") or !fieldEquals(block, "text", preamble)) continue;
            if (block.object.get("streaming").?.bool) continue;
            try std.testing.expectEqual(false, block.object.get("streaming").?.bool);
            published_final = true;
        }
    }
    try std.testing.expect(published_final);
    var answered = try client.call("_reirin/interaction/respond", .{
        .session_id = client.session_id,
        .interaction_id = interaction.get("interaction_id").?.string,
        .value = .{ .answers = .{.{ .id = "0", .selected = .{"1"} }} },
    });
    defer answered.deinit();
    var finished = try client.wait(.{ .after = opened.index + 1, .event_type = "turn_finished", .turn_id = turn_id, .outcome = "completed" });
    defer finished.deinit();
    try std.testing.expectEqual(@as(usize, 2), gateway.index);
    try support.expectGatewayPromptTextCount(&gateway, 1, "\"answer\":\"Bun\"", 1);
    var snapshot = try client.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer snapshot.deinit();
    var continued = false;
    for (snapshot.result().object.get("snapshot").?.object.get("blocks").?.array.items) |block| {
        if (!fieldEquals(block, "kind", "assistant")) continue;
        if (std.mem.indexOf(u8, block.object.get("text").?.string, continuation) != null) continued = true;
    }
    try std.testing.expect(continued);
}

test "authorized child 200 block snapshots share overflow transport without taking its writer" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const host = try host_mod.Host.create(alloc, .{ .cfg = config(home.home, &gateway) });
    defer host.destroy();
    const parent = try host.registry.create(.{ .workspace_root = home.root });
    var child = try seedSnapshotChild(parent, "snapshot-large-child");
    defer child.deinit(alloc);
    const text = try alloc.alloc(u8, 96 * 1024);
    defer alloc.free(text);
    @memset(text, 'c');
    const turn: @import("../shared/types.zig").HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("large child prompt") }, .assistant = text } };
    for (0..100) |index| _ = try child.appendEvent(alloc, .{ .history_turn_committed = .{ .conversation_language = .literal("en"), .total_input_tokens = 0, .total_output_tokens = 0, .turn = turn } }, @intCast(index + 2));
    var capture: ResponseCapture = .{ .alloc = alloc };
    defer capture.deinit();
    var connection = capture.connection(1903, false);
    connection.frame_limit = 16 * 1024 * 1024;
    host.connected(&connection);
    defer host.disconnected(&connection);
    try attach(&host.registry, parent, &connection);
    var response = try capture.request(host, &connection, "_reirin/session/child_snapshot", .{ .session_id = parent.id(), .child_session_id = "snapshot-large-child" });
    defer response.deinit();
    const envelope = response.value.object.get("result").?.object;
    try std.testing.expectEqualStrings("snapshot-large-child", envelope.get("child_session_id").?.string);
    try std.testing.expect(envelope.get("blocks") == null);
    const id = envelope.get("snapshot_blob").?.object.get("blob_id").?.string;
    var downloaded: std.ArrayList(u8) = .empty;
    defer downloaded.deinit(alloc);
    var eof = false;
    while (!eof) {
        var chunk = try capture.request(host, &connection, "_reirin/blob/get", .{ .blob_id = id, .offset = downloaded.items.len, .length = 512 * 1024 });
        defer chunk.deinit();
        eof = try appendSnapshotChunk(alloc, &downloaded, chunk.value.object.get("result").?);
    }
    const snapshot = try std.json.parseFromSlice(std.json.Value, alloc, downloaded.items, .{});
    defer snapshot.deinit();
    try std.testing.expectEqual(envelope.get("snapshot_seq").?.integer, snapshot.value.object.get("seq").?.integer);
    try std.testing.expectEqual(@as(usize, 200), snapshot.value.object.get("blocks").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 0), snapshot.value.object.get("interactions").?.array.items.len);
    try std.testing.expectError(error.BlobNotFound, host.registry.blobs.borrow(id));
    try std.testing.expect(host.registry.get("snapshot-large-child") == null);
    // The original writable child handle remains usable after inspection.
    _ = try child.appendEvent(alloc, .{ .history_turn_committed = .{ .conversation_language = .literal("en"), .total_input_tokens = 0, .total_output_tokens = 0, .turn = turn } }, 103);
    connection.frame_limit = null;
    var inline_response = try capture.request(host, &connection, "_reirin/session/child_snapshot", .{ .session_id = parent.id(), .child_session_id = "snapshot-large-child" });
    defer inline_response.deinit();
    const inline_snapshot = inline_response.value.object.get("result").?.object;
    try std.testing.expect(inline_snapshot.get("snapshot_blob") == null);
    try std.testing.expectEqual(@as(usize, 202), inline_snapshot.get("blocks").?.array.items.len);
}

test "SessionHost interaction file reviews preserve full rows exact inline limit blobs and closure" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    const diff = @import("../output/diff.zig");
    var payload = try std.json.parseFromSlice(std.json.Value, alloc, "{\"choices\":[{\"id\":\"once\"}]}", .{});
    defer payload.deinit();
    var rows = try diff.FileReview.init(alloc, "", "frozen review row\n" ** 20);
    defer rows.deinit(alloc);
    const small_id = try session.interactions.open(.{ .kind = .permission, .title = .{ .literal = "Review file" }, .payload = payload.value, .file_review = &rows });
    var small = try client.call("_reirin/interaction/file_review", .{ .session_id = client.session_id, .interaction_id = small_id });
    defer small.deinit();
    try std.testing.expectEqual(rows.rowCount(), small.result().object.get("lines").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 20), small.result().object.get("additions").?.integer);
    try std.testing.expect(small.result().object.get("review_blob") == null);
    var small_cancelled = try client.call("_reirin/interaction/cancel", .{ .session_id = client.session_id, .interaction_id = small_id });
    defer small_cancelled.deinit();

    const empty_document = try std.json.Stringify.valueAlloc(alloc, .{
        .lines = [_]diff.ReviewLine{.{ .op = .addition, .new_line = 1, .text = "" }},
        .additions = @as(usize, 1),
        .deletions = @as(usize, 0),
    }, .{});
    defer alloc.free(empty_document);
    const inline_limit = 262_144;
    for ([_]usize{ 0, 1 }) |overflow| {
        const text = try alloc.alloc(u8, inline_limit - empty_document.len + overflow);
        defer alloc.free(text);
        @memset(text, 'x');
        var review = try diff.FileReview.init(alloc, "", text);
        defer review.deinit(alloc);
        const interaction_id = try session.interactions.open(.{ .kind = .permission, .title = .{ .literal = "Review threshold" }, .payload = payload.value, .file_review = &review });
        var response = try client.call("_reirin/interaction/file_review", .{ .session_id = client.session_id, .interaction_id = interaction_id });
        defer response.deinit();
        if (overflow == 0) {
            try std.testing.expect(response.result().object.get("review_blob") == null);
            try std.testing.expectEqualStrings(text, response.result().object.get("lines").?.array.items[0].object.get("text").?.string);
        } else {
            try std.testing.expect(response.result().object.get("lines") == null);
            const ref = response.result().object.get("review_blob").?.object;
            try std.testing.expectEqualStrings("application/json", ref.get("mime_type").?.string);
            try std.testing.expectEqual(@as(i64, inline_limit + 1), ref.get("size").?.integer);
            const blob_id = ref.get("blob_id").?.string;
            var chunk = try client.call("_reirin/blob/get", .{ .blob_id = blob_id, .offset = @as(u64, 0), .length = @as(u64, inline_limit + 1) });
            defer chunk.deinit();
            try std.testing.expect(chunk.result().object.get("eof").?.bool);
            const encoded = chunk.result().object.get("data_b64").?.string;
            const bytes = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
            defer alloc.free(bytes);
            try std.base64.standard.Decoder.decode(bytes, encoded);
            var document = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
            defer document.deinit();
            try std.testing.expectEqualStrings(text, document.value.object.get("lines").?.array.items[0].object.get("text").?.string);
            try std.testing.expectError(error.BlobNotFound, client.host.registry.blobs.borrow(blob_id));
        }
        var cancelled = try client.call("_reirin/interaction/cancel", .{ .session_id = client.session_id, .interaction_id = interaction_id });
        defer cancelled.deinit();
        var closed = try client.request("_reirin/interaction/file_review", .{ .session_id = client.session_id, .interaction_id = interaction_id });
        defer closed.deinit();
        const failure = closed.parsed.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("interaction_closed", failure.get("data").?.object.get("code").?.string);
    }
}

fn expectDetailBlobDigest(client: *RouteClient, blob_id: []const u8, size: usize, expected: [32]u8) !void {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var offset: usize = 0;
    while (true) {
        var chunk = try client.call("_reirin/blob/get", .{ .blob_id = blob_id, .offset = offset, .length = 64 * 1024 });
        const result = chunk.result().object;
        const encoded = result.get("data_b64").?.string;
        var page: [64 * 1024]u8 = undefined;
        const count = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
        try std.base64.standard.Decoder.decode(page[0..count], encoded);
        hash.update(page[0..count]);
        offset += count;
        const eof = result.get("eof").?.bool;
        chunk.deinit();
        client.clearLines();
        if (eof) break;
        try std.testing.expect(count != 0);
    }
    var actual: [32]u8 = undefined;
    hash.final(&actual);
    try std.testing.expectEqual(size, offset);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "SessionHost block detail retains borrowed 10 MiB arguments through completion park and reopen" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.host.registry.get(client.session_id).?;
    const types = @import("../shared/types.zig");
    const arguments = try alloc.alloc(u8, 10 * 1024 * 1024);
    var arguments_live = true;
    defer if (arguments_live) alloc.free(arguments);
    @memset(arguments, 'x');
    @memcpy(arguments[0..12], "{\"content\":\"");
    @memcpy(arguments[arguments.len - 2 ..], "\"}");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(arguments, &digest, .{});
    const size = arguments.len;
    const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "large-args" };
    try session.transcript.apply(.{ .begin_prompt = .{ .text = @constCast("retain large arguments"), .presentation_id = "large-detail-origin" } });
    try session.transcript.apply(.{ .tool_lifecycle = .{ .authoritative_started = .{ .id = id, .reconciles_provisional_call_id = null, .tool_name = "write_file", .activity_kind = .edit, .arguments_json = arguments } } });
    const block_id = try alloc.dupe(u8, session.transcript.blocks.items[1].block_id);
    defer alloc.free(block_id);
    var calls = [_]types.ToolCall{.{ .id = id.call_id, .name = "write_file", .arguments_json = arguments }};
    var results = [_]types.PersistedToolResult{.{ .tool_call_id = @constCast(id.call_id), .tool_name = @constCast("write_file"), .status = .success, .output = @constCast("written"), .output_bytes = "written".len, .stored_output_bytes = "written".len }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    // Session metadata requires updated_at >= created_at.
    try commitFixtureTurn(&session.state().?.writable.?, .{ .assistant = .{ .user = .{ .text = @constCast("retain large arguments"), .presentation_id = "large-detail-origin" }, .assistant = @constCast("written"), .execution = .{ .tool_steps = &steps } } }, session.state().?.writable.?.state.created_at_ms + 1);
    @memset(arguments, 'z');
    alloc.free(arguments);
    arguments_live = false;
    try session.transcript.apply(.{ .tool_lifecycle = .{ .terminal = .{ .id = id, .outcome = .{ .kind = .completed, .summary = "Written" }, .result = "written" } } });
    // The writable handle's history is its load-time replay; the committed turn is read back durably.
    var durable = try session.state().?.store.?.loadReadOnly(alloc, client.session_id);
    defer durable.deinit(alloc);
    try session.transcript.apply(.{ .finish_prompt = .{ .turn = durable.history[durable.history.len - 1] } });
    try std.testing.expect(session.transcript.blocks.items[1].args_summary.?.len <= 4096);
    const events = try std.json.Stringify.valueAlloc(alloc, session.transcript.pendingEvents(), .{});
    defer alloc.free(events);
    try std.testing.expect(std.mem.find(u8, events, "\"raw_input\"") == null);
    try std.testing.expect(events.len < 64 * 1024);
    var detail = try client.call("_reirin/session/block_detail", .{ .session_id = client.session_id, .block_id = block_id });
    try std.testing.expect(detail.result().object.get("raw_input") == null);
    const ref = detail.result().object.get("raw_input_blob").?.object;
    try std.testing.expectEqualStrings("application/json", ref.get("mime_type").?.string);
    try std.testing.expectEqual(@as(i64, @intCast(size)), ref.get("size").?.integer);
    const blob_id = try alloc.dupe(u8, ref.get("blob_id").?.string);
    defer alloc.free(blob_id);
    detail.deinit();
    try expectDetailBlobDigest(client, blob_id, size, digest);
    var detached = try client.call("_reirin/session/detach", .{ .session_id = client.session_id });
    detached.deinit();
    try session.park();
    try std.testing.expectError(error.BlobNotFound, client.host.registry.blobs.borrow(blob_id));
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id, .workspace_root = home.root });
    attached.deinit();
    var reopened = try client.call("_reirin/session/block_detail", .{ .session_id = client.session_id, .block_id = block_id });
    const reopened_id = try alloc.dupe(u8, reopened.result().object.get("raw_input_blob").?.object.get("blob_id").?.string);
    defer alloc.free(reopened_id);
    reopened.deinit();
    try expectDetailBlobDigest(client, reopened_id, size, digest);
}

test "SessionHost block detail streams 60 MiB child result sidecar with parent authorization and park cleanup" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const parent = client.host.registry.get(client.session_id).?;
    var child = try seedSnapshotChild(parent, "large-detail-child");
    defer child.deinit(alloc);
    const capability = try child.childCapability();
    const sidecar_handle = "result-read_file-large-detail.txt";
    var file = try capability.createExclusiveFile(alloc, .tool_results, sidecar_handle);
    var page: [64 * 1024]u8 = undefined;
    @memset(&page, 'r');
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    const size = 60 * 1024 * 1024;
    for (0..size / page.len) |_| {
        try file.writeAll(&page);
        hash.update(&page);
    }
    try file.sync();
    file.deinit();
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    const types = @import("../shared/types.zig");
    var calls = [_]types.ToolCall{.{ .id = "large-result", .name = "read_file", .arguments_json = "{\"path\":\"result.txt\"}" }};
    var results = [_]types.PersistedToolResult{.{ .tool_call_id = @constCast("large-result"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast("bounded sidecar preview"), .output_handle = @constCast(sidecar_handle), .output_bytes = size, .stored_output_bytes = size, .truncated = true }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    _ = try child.appendEvent(alloc, .{ .history_turn_committed = .{ .conversation_language = .literal("en"), .total_input_tokens = 0, .total_output_tokens = 0, .turn = .{ .assistant = .{ .user = .{ .text = @constCast("read large result") }, .assistant = @constCast("read"), .execution = .{ .tool_steps = &steps } } } } }, 3);
    var snapshot = try client.call("_reirin/session/child_snapshot", .{ .session_id = client.session_id, .child_session_id = child.active_id });
    var tool_id: ?[]u8 = null;
    for (snapshot.result().object.get("blocks").?.array.items) |block| {
        if (fieldEquals(block, "kind", "tool")) {
            tool_id = try alloc.dupe(u8, block.object.get("block_id").?.string);
            try std.testing.expect(block.object.get("output").?.string.len <= @import("transcript.zig").max_inline_output);
            try std.testing.expect(block.object.get("raw_input") == null);
        }
    }
    snapshot.deinit();
    const block_id = tool_id orelse return error.MissingToolBlock;
    defer alloc.free(block_id);
    var detail = try client.call("_reirin/session/block_detail", .{ .session_id = child.active_id, .block_id = block_id });
    try std.testing.expect(detail.result().object.get("raw_result") == null);
    try std.testing.expect(detail.result().object.get("output") == null);
    const blob_id = try alloc.dupe(u8, detail.result().object.get("raw_result_blob").?.object.get("blob_id").?.string);
    defer alloc.free(blob_id);
    const output_id = try alloc.dupe(u8, detail.result().object.get("output_blob").?.object.get("blob_id").?.string);
    defer alloc.free(output_id);
    detail.deinit();
    try expectDetailBlobDigest(client, blob_id, size, digest);
    try expectDetailBlobDigest(client, output_id, size, digest);
    const other = try client.host.registry.create(.{ .workspace_root = home.root });
    var other_capture: ResponseCapture = .{ .alloc = alloc };
    defer other_capture.deinit();
    var other_connection = other_capture.connection(8844, false);
    client.host.connected(&other_connection);
    try attach(&client.host.registry, other, &other_connection);
    var forbidden = try other_capture.request(client.host, &other_connection, "_reirin/session/block_detail", .{ .session_id = child.active_id, .block_id = block_id });
    defer forbidden.deinit();
    var unknown = try other_capture.request(client.host, &other_connection, "_reirin/session/block_detail", .{ .session_id = "unknown-detail-child", .block_id = block_id });
    defer unknown.deinit();
    const forbidden_error = forbidden.value.object.get("error").?;
    const unknown_error = unknown.value.object.get("error").?;
    try std.testing.expectEqualStrings(forbidden_error.object.get("data").?.object.get("code").?.string, unknown_error.object.get("data").?.object.get("code").?.string);
    try std.testing.expectEqualStrings(forbidden_error.object.get("message").?.string, unknown_error.object.get("message").?.string);
    var detached = try client.call("_reirin/session/detach", .{ .session_id = client.session_id });
    detached.deinit();
    try parent.park();
    try std.testing.expectError(error.BlobNotFound, client.host.registry.blobs.borrow(blob_id));
    try std.testing.expectError(error.BlobNotFound, client.host.registry.blobs.borrow(output_id));
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id, .workspace_root = home.root });
    attached.deinit();
    var reopened = try client.call("_reirin/session/block_detail", .{ .session_id = child.active_id, .block_id = block_id });
    const reopened_id = try alloc.dupe(u8, reopened.result().object.get("raw_result_blob").?.object.get("blob_id").?.string);
    defer alloc.free(reopened_id);
    reopened.deinit();
    try expectDetailBlobDigest(client, reopened_id, size, digest);
}

test "SessionHost child host detach waits for reader and rejects acquisitions after detach" {
    try test_tier.requireSlow();
    const ChildHost = @import("../subagent/tool_host.zig").Runtime;
    const Gate = struct {
        host: *session_host.SessionHost,
        borrowed: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        reader_done: std.Io.Event = .unset,
        retired: std.Io.Event = .unset,
        failure: ?anyerror = null,
        read_after_detach: bool = false,

        fn read(self: *@This(), child: ?*ChildHost) !void {
            const runtime = child orelse return error.MissingChildHost;
            self.borrowed.set(io_mod.getIo());
            try self.release.waitTimeout(io_mod.getIo(), wait_timeout);
            var registry = try runtime.managed.state_store.load(std.testing.allocator);
            defer registry.deinit(std.testing.allocator);
            self.read_after_detach = true;
        }

        fn reader(self: *@This()) void {
            defer self.reader_done.set(io_mod.getIo());
            self.host.withSubagentHost(self, read) catch |err| {
                self.failure = err;
            };
        }

        fn writer(self: *@This()) void {
            self.host.dispatch_mutex.lockUncancelable(io_mod.getIo());
            acp.disableSubagentHost(&self.host.runtime);
            self.host.dispatch_mutex.unlock(io_mod.getIo());
            self.retired.set(io_mod.getIo());
        }

        fn available(_: void, child: ?*ChildHost) bool {
            return child != null;
        }
    };
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const host = try host_mod.Host.create(alloc, .{ .cfg = config(home.home, &gateway) });
    defer host.destroy();
    const parent = try host.registry.create(.{ .workspace_root = home.root });
    var gate: Gate = .{ .host = parent };
    const reader = try io_mod.spawnThread(.{}, Gate.reader, .{&gate});
    defer reader.join();
    defer gate.release.set(io_mod.getIo());
    try gate.borrowed.waitTimeout(io_mod.getIo(), wait_timeout);
    const writer = try io_mod.spawnThread(.{}, Gate.writer, .{&gate});
    defer writer.join();
    defer gate.release.set(io_mod.getIo());
    {
        parent.subagent_host_mutex.lockUncancelable(io_mod.getIo());
        defer parent.subagent_host_mutex.unlock(io_mod.getIo());
        while (parent.runtime.dispatch_subagent_host != null) parent.subagent_host_condition.waitUncancelable(io_mod.getIo(), &parent.subagent_host_mutex);
        try std.testing.expectEqual(@as(usize, 1), parent.subagent_host_borrowers);
    }
    try std.testing.expect(!gate.retired.isSet());
    try std.testing.expect(!parent.withSubagentHost({}, Gate.available));
    gate.release.set(io_mod.getIo());
    try gate.reader_done.waitTimeout(io_mod.getIo(), wait_timeout);
    try gate.retired.waitTimeout(io_mod.getIo(), wait_timeout);
    try std.testing.expect(gate.failure == null);
    try std.testing.expect(gate.read_after_detach);
    try std.testing.expect(!parent.withSubagentHost({}, Gate.available));
}

test "SessionHost idle snapshots retain only sticky recovery and API feedback" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var env = try environment(alloc, home.home, "sticky-status");
    defer env.deinit();
    var cfg = config(home.home, &gateway);
    cfg.cooperative = true;
    const host = try session_host.SessionHost.create(alloc, cfg, .{ .workspace_root = home.root, .environment = &env });
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    const recovery = try std.json.parseFromSliceLeaky(std.json.Value, host.transcript.arena.allocator(), "{\"kind\":\"terminal_provider_error\",\"diagnostic\":\"StreamInterrupted\"}", .{});
    host.transcript.status = .{
        .phase = .running_tool,
        .label = .{ .literal = "stale running label" },
        .target = "stale target",
        .step = 7,
        .elapsed_ms = 5000,
        .elapsed_running = true,
        .provider = "stale provider",
        .route_recovery = recovery,
        .api_status = .{ .literal = "API access denied" },
    };
    const bytes = try host.snapshot(alloc, .en);
    defer alloc.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const status = parsed.value.object.get("status").?.object;
    try std.testing.expectEqualStrings("idle", status.get("phase").?.string);
    try std.testing.expectEqualStrings("terminal_provider_error", status.get("route_recovery").?.object.get("kind").?.string);
    try std.testing.expectEqualStrings("API access denied", status.get("api_status").?.string);
    for ([_][]const u8{ "target", "step", "elapsed_ms", "elapsed_running", "provider" }) |key| try std.testing.expect(!status.contains(key));
    try host.transcript.apply(.{ .begin_prompt = .{ .text = @constCast("new question") } });
    const fresh = try host.snapshot(alloc, .en);
    defer alloc.free(fresh);
    const fresh_parsed = try std.json.parseFromSlice(std.json.Value, alloc, fresh, .{});
    defer fresh_parsed.deinit();
    const fresh_status = fresh_parsed.value.object.get("status").?.object;
    try std.testing.expect(!fresh_status.contains("api_status"));
    try std.testing.expect(!fresh_status.contains("route_recovery"));
}

fn checkUsageQueryScope(scope: @import("../session/usage_report.zig").Scope) !void {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "Measured usage answer.", .usage = .{ .input_tokens = 19, .output_tokens = 7 } }});
    defer gateway.deinit();
    var cfg = config(home.home, &gateway);
    cfg.cooperative = true;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    const turn_id = (try client.submitText("Measure this request.", "prompt")).?;
    defer alloc.free(turn_id);
    try client.session().poll();
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = turn_id, .outcome = "completed" });
    defer finished.deinit();
    try client.session().state().?.session_rt.usage.recordCommittedLines(7, 2);
    var response = try client.call("_reirin/usage/get", .{ .scope = @tagName(scope) });
    defer response.deinit();
    const snapshot = response.result();
    try std.testing.expectEqualStrings("usage", snapshot.object.get("kind").?.string);
    try std.testing.expectEqualStrings(scope.cliValue() orelse "session", snapshot.object.get("period").?.string);
    try std.testing.expectEqual(@as(i64, 1), snapshot.object.get("schema_version").?.integer);
    try std.testing.expect(snapshot.object.get("snapshot") == null);
    try std.testing.expectEqual(@as(i64, 1), snapshot.object.get("history_turns").?.integer);
    const totals = snapshot.object.get("totals").?.object;
    try std.testing.expectEqual(@as(i64, 19), totals.get("input_tokens").?.integer);
    try std.testing.expectEqual(@as(i64, 7), totals.get("output_tokens").?.integer);
    if (scope == .session) {
        const activity = snapshot.object.get("session_activity").?.object;
        try std.testing.expectEqual(@as(i64, 7), activity.get("lines_added").?.integer);
        try std.testing.expectEqual(@as(i64, 2), activity.get("lines_removed").?.integer);
        try std.testing.expect(activity.get("api_duration_complete").? == .bool);
        try std.testing.expect(activity.get("wall_duration_complete").? == .bool);
        var invalid = try client.request("_reirin/usage/get", .{ .session_id = client.session_id, .scope = "future_scope" });
        defer invalid.deinit();
        try std.testing.expectEqualStrings("invalid_params", invalid.parsed.value.object.get("error").?.object.get("data").?.object.get("code").?.string);
    } else {
        try std.testing.expect(snapshot.object.get("session_activity") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
}

test "SessionHost usage query returns measured session totals and activity" {
    try checkUsageQueryScope(.session);
}

test "SessionHost usage query returns measured 24 hour totals" {
    try checkUsageQueryScope(.hours_24);
}

test "SessionHost usage query returns measured 7 day totals" {
    try checkUsageQueryScope(.days_7);
}

test "SessionHost usage query returns measured 30 day totals" {
    try checkUsageQueryScope(.days_30);
}

test "SessionHost usage command presentation follows each requesting client kind" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const desktop = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer desktop.destroy();
    var tui: RouteClient = .{ .alloc = alloc, .host = desktop.host, .connection = undefined, .session_id = desktop.session_id };
    tui.connection = .{ .id = 402, .info = .{ .kind = .tui, .reirin = true, .locale = "en" }, .ctx = &tui, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    desktop.host.connected(&tui.connection);
    defer tui.clearLines();
    defer desktop.host.disconnected(&tui.connection);
    var attached_tui = try tui.call("_reirin/session/attach", .{ .session_id = desktop.session_id });
    defer attached_tui.deinit();
    var acp_client: RouteClient = .{ .alloc = alloc, .host = desktop.host, .connection = undefined, .session_id = desktop.session_id };
    acp_client.connection = .{ .id = 403, .info = .{ .kind = .acp, .reirin = true, .locale = "en" }, .ctx = &acp_client, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    desktop.host.connected(&acp_client.connection);
    defer acp_client.clearLines();
    defer desktop.host.disconnected(&acp_client.connection);
    var attached_acp = try acp_client.call("_reirin/session/attach", .{ .session_id = desktop.session_id });
    defer attached_acp.deinit();
    for ([_]*RouteClient{ &tui, desktop, &acp_client, &tui, desktop }) |requester| {
        for ([_][]const u8{ "/usage", "/cost" }) |line| {
            var response = try requester.call("_reirin/command/execute", .{ .session_id = desktop.session_id, .line = line });
            defer response.deinit();
            const outcome = response.result();
            if (requester.connection.info.kind == .tui) {
                try std.testing.expectEqualStrings("open", outcome.object.get("kind").?.string);
                try std.testing.expectEqualStrings("usage", outcome.object.get("open").?.string);
                try std.testing.expectEqual(@as(usize, 2), outcome.object.count());
            } else {
                try std.testing.expectEqualStrings("snapshot", outcome.object.get("kind").?.string);
                try std.testing.expectEqualStrings("usage", outcome.object.get("snapshot_type").?.string);
                try std.testing.expectEqualStrings("30d", outcome.object.get("snapshot").?.object.get("period").?.string);
                try std.testing.expect(outcome.object.get("text").? == .string);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
}

fn backgroundEventContains(client: *RouteClient, turn_id: []const u8, needle: []const u8) !bool {
    client.mutex.lockUncancelable(io_mod.getIo());
    defer client.mutex.unlock(io_mod.getIo());
    for (client.lines.items) |line| {
        if (std.mem.find(u8, line, needle) == null) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, client.alloc, line, .{});
        defer parsed.deinit();
        if (!fieldEquals(parsed.value, "method", "_reirin/session/event")) continue;
        const params = parsed.value.object.get("params") orelse continue;
        if (!fieldEquals(params, "turn_id", turn_id)) continue;
        if (params.object.get("background")) |value| if (value == .bool and value.bool) return true;
    }
    return false;
}

test "SessionHost background snapshot retains detached prose and edit and scopes live subscriptions" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"held"}, .content = "finished" }});
    defer gateway.deinit();
    var hold: HeldProvider = .{};
    hold.install(&gateway);
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    defer hold.release.set(io_mod.getIo());
    const wire = (try client.submitText("BACKGROUND_PRESENTATION_REQUEST", "prompt")).?;
    defer alloc.free(wire);
    try hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    const session = client.session();
    const root = session.backgrounds.foreground() orelse return error.MissingBackgroundRoot;
    const id: @import("../shared/types.zig").ToolLifecycleId = .{ .turn_id = root.owner.id, .call_id = "background-edit" };
    try root.emitOutput(.{ .assistant_presentation = .{ .text = @constCast("DETACHED_PROSE_BEFORE") } });
    try root.emitOutput(.{ .tool_lifecycle = .{ .authoritative_started = .{ .id = id, .reconciles_provisional_call_id = null, .tool_name = "edit_file", .activity_kind = .edit, .arguments_json = "{\"path\":\"background.txt\"}" } } });
    try root.emitOutput(.{ .tool_lifecycle = .{ .terminal = .{ .id = id, .outcome = .{ .kind = .completed, .summary = "Edited background.txt" }, .result = "edited", .result_memory = .{ .committed_file_presentation = .{ .path = "background.txt", .kind = .edited, .lines = &.{}, .additions = 1, .deletions = 1, .truncated = false, .previous_content = "BEFORE_DETACH\n", .after_content = "AFTER_DETACH\n" } } } } });
    var detached = try client.call("_reirin/turn/background", .{ .session_id = client.session_id });
    defer detached.deinit();
    var observer: RouteClient = .{ .alloc = alloc, .host = client.host, .connection = undefined };
    defer observer.clearLines();
    observer.connection = .{ .id = 402, .info = .{ .kind = .desktop, .reirin = true, .locale = "en" }, .ctx = &observer, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    client.host.connected(&observer.connection);
    defer client.host.disconnected(&observer.connection);
    var observer_attach = try observer.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer observer_attach.deinit();
    const foreground_json = try std.json.Stringify.valueAlloc(alloc, observer_attach.result().object.get("snapshot").?, .{});
    defer alloc.free(foreground_json);
    // Like main, prose shown before detach stays in the foreground under a
    // presentation-only turn; its tools and edits move to the background model.
    try std.testing.expect(std.mem.find(u8, foreground_json, "DETACHED_PROSE_BEFORE") != null);
    try std.testing.expect(std.mem.find(u8, foreground_json, "background-edit") == null);
    try std.testing.expect(std.mem.find(u8, foreground_json, "AFTER_DETACH") == null);
    var snapshot = try client.call("_reirin/session/background_snapshot", .{ .session_id = client.session_id, .turn_id = wire, .subscribe = true });
    defer snapshot.deinit();
    const body = try std.json.Stringify.valueAlloc(alloc, snapshot.result(), .{});
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "DETACHED_PROSE_BEFORE") != null);
    try std.testing.expect(std.mem.find(u8, body, "BEFORE_DETACH") != null);
    try std.testing.expect(std.mem.find(u8, body, "AFTER_DETACH") != null);
    try root.emitOutput(.{ .assistant_presentation = .{ .text = @constCast("BACKGROUND_SUBSCRIBED_DELTA") } });
    try std.testing.expect(try backgroundEventContains(client, wire, "BACKGROUND_SUBSCRIBED_DELTA"));
    try std.testing.expect(!try backgroundEventContains(&observer, wire, "BACKGROUND_SUBSCRIBED_DELTA"));
    var unsubscribed = try client.call("_reirin/session/background_unsubscribe", .{ .session_id = client.session_id, .turn_id = wire });
    defer unsubscribed.deinit();
    try root.emitOutput(.{ .assistant_presentation = .{ .text = @constCast("BACKGROUND_UNSUBSCRIBED_DELTA") } });
    try std.testing.expect(!try backgroundEventContains(client, wire, "BACKGROUND_UNSUBSCRIBED_DELTA"));
    var observer_snapshot = try observer.call("_reirin/session/background_snapshot", .{ .session_id = client.session_id, .turn_id = wire, .subscribe = true });
    defer observer_snapshot.deinit();
    client.host.disconnected(&observer.connection);
    session.mutex.lockUncancelable(io_mod.getIo());
    const remaining = session.background_presentations.subscribers.count();
    session.mutex.unlock(io_mod.getIo());
    try std.testing.expectEqual(@as(u32, 0), remaining);
}

test "SessionHost reported background snapshot still shows the completed transcript" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var detached = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"DETACHED_FINAL_ANSWER"}, .content = "DETACHED_FINAL_ANSWER" }});
    defer detached.deinit();
    var report = support.FakeGateway.init(alloc, &.{.{ .content = "HOST_REPORT_ANSWER" }});
    defer report.deinit();
    var hold: HeldProvider = .{};
    hold.install(&detached);
    const routes = [_]GatewayRoutes.Route{
        .{ .needle = "Report the completed background turns and subagent results to the user.", .gateway = &report },
    };
    var routing: GatewayRoutes = .{ .fallback = &detached, .routes = &routes };
    var cfg = config(home.home, &detached);
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider() };
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer hold.release.set(io_mod.getIo());
    const wire = (try client.submitText("DETACHED_TRANSCRIPT_REQUEST", "prompt")).?;
    defer alloc.free(wire);
    try hold.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    var detached_reply = try client.call("_reirin/turn/background", .{ .session_id = client.session_id });
    defer detached_reply.deinit();
    hold.release.set(io_mod.getIo());
    var completed = try client.wait(.{ .event_type = "turn_finished", .turn_id = wire, .outcome = "completed" });
    defer completed.deinit();
    var report_started = try client.wait(.{ .event_type = "turn_started", .after = completed.index + 1 });
    defer report_started.deinit();
    var report_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = report_started.params().object.get("turn_id").?.string, .outcome = "completed" });
    defer report_finished.deinit();
    try support.expectBodyContains(&report, 0, "DETACHED_FINAL_ANSWER");
    var rows = try client.session().backgrounds.snapshot(alloc);
    defer rows.deinit();
    try std.testing.expectEqual(@as(usize, 1), rows.rows.len);
    try std.testing.expect(rows.rows[0].reported);
    // Reopening must work even after publication evicts the live projection.
    try client.session().publishBackground();
    var listed = try client.wait(.{ .event_type = "background", .after = report_finished.index + 1, .member = .{ .collection = "background", .key = "turn_id", .id = wire, .state = "completed" } });
    defer listed.deinit();

    var snapshot = try client.call("_reirin/session/background_snapshot", .{ .session_id = client.session_id, .turn_id = wire, .subscribe = true });
    defer snapshot.deinit();
    try std.testing.expectEqualStrings(wire, snapshot.result().object.get("turn_id").?.string);
    const blocks = snapshot.result().object.get("blocks").?.array.items;
    var requests: usize = 0;
    var answers: usize = 0;
    for (blocks) |block| {
        if (fieldEquals(block, "kind", "user") and fieldEquals(block, "text", "DETACHED_TRANSCRIPT_REQUEST")) requests += 1;
        if (fieldEquals(block, "kind", "assistant") and fieldEquals(block, "text", "DETACHED_FINAL_ANSWER")) answers += 1;
        try std.testing.expect(!fieldEquals(block, "text", "HOST_REPORT_ANSWER"));
    }
    try std.testing.expectEqual(@as(usize, 1), requests);
    try std.testing.expectEqual(@as(usize, 1), answers);
    // The request has returned; the next listing evicts the reported view.
    // Its retained capability must not belong to the request's arena.
    try client.session().publishBackground();
    var reopened = try client.call("_reirin/session/background_snapshot", .{ .session_id = client.session_id, .turn_id = wire, .subscribe = false });
    defer reopened.deinit();
    try client.session().publishBackground();
}

test "SessionHost preattach usage reads captured profile and retries without a writable session" {
    try test_tier.requireSlow();
    if (@import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "requires POSIX symlinks");
    const alloc = std.testing.allocator;
    inline for (.{ false, true }) |unsafe_profile| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync = io_mod.suppressDurableSyncForTest();
        defer sync.restore();
        try home.tmp.dir.createDir(io_mod.getIo(), "captured", io_mod.private_dir_permissions);
        const captured_home = try io_mod.dirRealpathAlloc(alloc, home.tmp.dir, "captured");
        defer alloc.free(captured_home);
        try test_env.writeTempFile(&home.tmp, "captured/rejected-target", "leave this file unchanged");
        if (unsafe_profile) {
            try home.tmp.dir.symLink(io_mod.getIo(), "rejected-target", "captured/.reirin", .{});
        } else {
            try seedMemoryStartupUsage(alloc, captured_home);
            try home.tmp.dir.symLink(io_mod.getIo(), "../rejected-target", "captured/.reirin/sessions", .{});
        }
        var gateway = support.FakeGateway.init(alloc, &.{});
        defer gateway.deinit();
        var cfg = config(home.home, &gateway);
        cfg.home_override = null;
        const host = try host_mod.Host.create(alloc, .{ .cfg = cfg });
        defer host.destroy();
        var client: RouteClient = .{ .alloc = alloc, .host = host, .connection = undefined };
        defer client.clearLines();
        client.connection = .{ .id = 1801, .info = .{ .kind = .tui, .reirin = true, .locale = "en" }, .ctx = &client, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
        host.connected(&client.connection);
        defer host.disconnected(&client.connection);
        // The daemon transport owns the preamble route; the host receives its params.
        const preamble = try std.json.Stringify.valueAlloc(alloc, .{ .environment = .{ .HOME = captured_home, .PWD = home.root } }, .{});
        defer alloc.free(preamble);
        const configure = try std.json.parseFromSlice(std.json.Value, alloc, preamble, .{});
        defer configure.deinit();
        try host.configureConnection(&client.connection, configure.value);
        var opened = try client.call("_reirin/command/execute", .{ .line = "/cost" });
        defer opened.deinit();
        try std.testing.expectEqualStrings("usage", opened.result().object.get("open").?.string);
        if (unsafe_profile) {
            var unavailable = try client.request("_reirin/usage/get", .{ .scope = "days_30" });
            defer unavailable.deinit();
            try std.testing.expect(unavailable.parsed.value.object.get("error") != null);
            try home.tmp.dir.deleteFile(io_mod.getIo(), "captured/.reirin");
            try seedMemoryStartupUsage(alloc, captured_home);
        }
        inline for (.{ "hours_24", "days_7", "days_30" }) |scope| {
            var response = try client.call("_reirin/usage/get", .{ .scope = scope });
            defer response.deinit();
            const result = response.result();
            try std.testing.expectEqualStrings("usage", result.object.get("kind").?.string);
            try std.testing.expectEqual(@as(i64, 12), result.object.get("totals").?.object.get("total_tokens").?.integer);
            if (!unsafe_profile) try std.testing.expectEqualStrings("incomplete", result.object.get("completeness").?.string);
        }
        var absent_session = try client.request("_reirin/usage/get", .{ .scope = "session" });
        defer absent_session.deinit();
        try std.testing.expectEqualStrings("session_not_found", absent_session.parsed.value.object.get("error").?.object.get("data").?.object.get("code").?.string);
        try std.testing.expectEqual(@as(usize, 0), host.keepAlive().sessions_open);
        try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
        const untouched = try home.tmp.dir.readFileAlloc(io_mod.getIo(), "captured/rejected-target", alloc, .unlimited);
        defer alloc.free(untouched);
        try std.testing.expectEqualStrings("leave this file unchanged", untouched);
    }
}

test "SessionHost deferred model selection preserves held roots and applies before the next root without maintenance" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const Catalog = @import("../providers/model_catalog.zig");
    const CatalogProbe = struct {
        calls: std.atomic.Value(usize) = .init(0),
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        fn fetch(raw: ?*anyopaque, _: Allocator, _: Catalog.FetchInput) Allocator.Error!Catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = self.calls.fetchAdd(1, .acq_rel);
            self.entered.set(io_mod.getIo());
            self.release.waitTimeout(io_mod.getIo(), wait_timeout) catch return .{ .failure = .{ .category = .runtime } };
            return .{ .catalog = .empty };
        }
    };
    // The catalog doesn't advertise this namespaced model. Qualify it with
    // the current or peer provider instead of treating its namespace as one.
    for ([_][]const u8{ "local/provider/next-model", "remote/provider/next-model" }, [_][]const u8{ "local", "remote" }) |selection, provider| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const sync_guard = io_mod.suppressDurableSyncForTest();
        defer sync_guard.restore();
        const profile = "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"none\"}},\"remote\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:2/v1\",\"auth\":{\"type\":\"none\"}}},\"model\":\"local/session-host-acceptance\"}";
        try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", profile);
        var gateway = support.FakeGateway.init(alloc, &.{ .{ .chunks = &.{"HELD_MODEL_ANSWER"}, .content = "HELD_MODEL_ANSWER" }, .{ .content = "NEXT_MODEL_ANSWER" } });
        defer gateway.deinit();
        var held: HeldProvider = .{};
        held.install(&gateway);
        var catalog: CatalogProbe = .{};
        var cfg = config(home.home, &gateway);
        cfg.provider_set.host_settings_json = profile;
        cfg.provider_set.host_bundle.?.model_catalog = .{ .context = &catalog, .fetch_fn = CatalogProbe.fetch, .refresh_interval_ms = 0 };
        const client = try RouteClient.create(alloc, cfg, home.home, home.root);
        defer client.destroy();
        defer held.release.set(io_mod.getIo());
        defer catalog.release.set(io_mod.getIo());
        const host = client.session();
        host.accept_maintenance.store(false, .release);
        var reader: RouteClient = .{ .alloc = alloc, .host = client.host, .connection = undefined, .session_id = client.session_id };
        reader.connection = .{ .id = 995, .info = .{ .kind = .tui, .reirin = true, .locale = "en" }, .ctx = &reader, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
        client.host.connected(&reader.connection);
        defer {
            client.host.disconnected(&reader.connection);
            reader.clearLines();
        }
        var attached = try reader.call("_reirin/session/attach", .{ .session_id = client.session_id });
        attached.deinit();
        const first_id = (try client.submitText("HOLD_ORIGINAL_MODEL", "prompt")).?;
        defer alloc.free(first_id);
        try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
        if (std.mem.eql(u8, provider, "remote")) {
            host.runtime.model_cache = @import("engine/model_cache.zig").Runtime.init(alloc, "");
            const cache = &host.runtime.model_cache.?;
            try cache.adoptSnapshot(.host_managed, "local", &.{.{ .id = @constCast(fixture_model), .model_type = @constCast("language") }});
            try cache.startWarmup(cfg.provider_set.host_bundle.?.model_catalog.?, .host_managed);
            try catalog.entered.waitTimeout(io_mod.getIo(), wait_timeout);
        }
        const root = host.backgrounds.foreground().?;
        const before = host.events.last_seq;
        const reader_after = reader.lines.items.len;
        var picker = try reader.call("_reirin/settings/set", .{ .session_id = client.session_id, .scope = "profile", .id = "model", .value = "local/picker-model" });
        picker.deinit();
        var generic = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/settings model local/intermediate-model" });
        defer generic.deinit();
        try std.testing.expect(fieldEquals(generic.result(), "snapshot_type", "settings"));
        const line = try std.fmt.allocPrint(alloc, "/model {s}", .{selection});
        defer alloc.free(line);
        var typed = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = line });
        defer typed.deinit();
        try std.testing.expect(fieldEquals(typed.result(), "text", "Next turn will use provider/next-model"));
        try std.testing.expectEqualStrings(fixture_model, host.state().?.model);
        try std.testing.expectEqualStrings(fixture_model, root.state.model);
        try std.testing.expectEqualStrings("local", root.state.provider.label());
        try std.testing.expectEqualStrings(fixture_model, host.state().?.writable.?.state.preferences.model);
        try std.testing.expect(!held.cancel_flag.?.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        switch (host.events.replay(before)) {
            .snapshot => return error.ExpectedRetainedEvents,
            .events => |events| for (events) |entry| {
                try std.testing.expect(!fieldEquals(entry.event, "type", "config"));
            },
        }
        var saved = try @import("../config/config_runtime.zig").loadMergedSettingsFromHome(alloc, home.home, home.root);
        defer saved.deinit(alloc);
        try std.testing.expectEqualStrings(provider, saved.provider.?.label());
        try std.testing.expectEqualStrings("provider/next-model", @import("../config/config_runtime.zig").defaultModel(&saved, saved.provider.?).?);
        held.release.set(io_mod.getIo());
        host.backgrounds.join();
        // No Host.poll/command poll between settlement and this submission.
        const next_id = (try client.submitText("USE_SAVED_NEXT_MODEL", "prompt")).?;
        defer alloc.free(next_id);
        var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = next_id, .outcome = "completed" });
        defer finished.deinit();
        host.backgrounds.join();
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        var original = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[0], .{});
        defer original.deinit();
        var next = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[1], .{});
        defer next.deinit();
        try std.testing.expect(fieldEquals(original.value, "model", fixture_model));
        try std.testing.expect(fieldEquals(next.value, "model", "provider/next-model"));
        try std.testing.expectEqualStrings(provider, host.state().?.provider.label());
        try std.testing.expectEqualStrings("provider/next-model", host.state().?.writable.?.state.preferences.model);
        var config_event = try reader.wait(.{ .event_type = "config", .after = reader_after });
        defer config_event.deinit();
        try std.testing.expect(fieldEquals(config_event.params().object.get("config").?, "model", "provider/next-model"));
        var started = try reader.wait(.{ .event_type = "turn_started", .turn_id = next_id, .after = reader_after });
        defer started.deinit();
        try std.testing.expect(config_event.index < started.index);
        try std.testing.expectEqual(@as(usize, if (std.mem.eql(u8, provider, "remote")) 1 else 0), catalog.calls.load(.acquire));
        if (host.runtime.model_cache) |*cache| {
            try std.testing.expect(cache.providerInvalidated());
            var stale = try cache.snapshotCatalog(alloc);
            defer stale.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 0), stale.catalog.items.len);
            try std.testing.expect(cache.metadataForModel(fixture_model) == null);
            try std.testing.expect(!catalog.release.isSet());
            catalog.release.set(io_mod.getIo());
        }
    }
}

test "SessionHost deferred model provider switch preserves held background capabilities through its next provider request" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const Catalog = @import("../providers/model_catalog.zig");
    const Metadata = struct {
        fn fallback(_: []const u8) @import("../config/model_capabilities.zig").Capabilities {
            return .{ .supports_tool_use = true };
        }
        fn fetch(_: ?*anyopaque, _: Allocator, _: Catalog.FetchInput) Allocator.Error!Catalog.ProviderResult {
            return .{ .catalog = .empty };
        }
        fn seed(host: *session_host.SessionHost) !void {
            var entries: std.ArrayList(Catalog.ModelCatalogEntry) = .empty;
            errdefer Catalog.freeModelCatalog(host.alloc, &entries);
            const id = try host.alloc.dupe(u8, fixture_model);
            errdefer host.alloc.free(id);
            const model_type = try host.alloc.dupe(u8, "language");
            errdefer host.alloc.free(model_type);
            try entries.append(host.alloc, .{ .id = id, .model_type = model_type, .has_tool_use = true, .supports_fast_mode = true, .fast_mode_known = true, .context_window = 234_567 });
            host.runtime.capability_resolver.adoptOwnedCatalog(host.alloc, .{ .fetch_fn = fetch, .provider_id = host.state().?.provider }, .host_managed, &entries);
        }
    };
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const profile = "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"none\"}},\"remote\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:2/v1\",\"auth\":{\"type\":\"none\"}}},\"model\":\"local/session-host-acceptance\"}";
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", profile);
    try test_env.writeTempFile(&home.tmp, "workspace/root-capabilities.txt", "original background capability proof");
    const read = [_]@import("../shared/types.zig").ToolCall{.{ .id = "capability-read", .name = "read_file", .arguments_json = "{\"path\":\"root-capabilities.txt\"}" }};
    var original = support.FakeGateway.init(alloc, &.{ .{ .chunks = &.{"OLD_BACKGROUND_FIRST_RESPONSE"}, .tool_calls = &read }, .{ .content = "OLD_BACKGROUND_FINISHED" } });
    defer original.deinit();
    var next = support.FakeGateway.init(alloc, &.{.{ .content = "NEW_PROVIDER_FINISHED" }});
    defer next.deinit();
    var held: HeldProvider = .{};
    held.install(&original);
    const routes = [_]GatewayRoutes.Route{.{ .needle = "NEW_FOREGROUND_MODEL_TASK", .gateway = &next }};
    var routing: GatewayRoutes = .{ .fallback = &original, .routes = &routes };
    var cfg = config(home.home, &original);
    cfg.provider_set.host_settings_json = profile;
    cfg.provider_set.host_bundle = .{ .agent_stream = routing.provider(), .fallback_model_capabilities_fn = Metadata.fallback };
    cfg.allow_native_tools = true;
    cfg.max_read_file_bytes = 4096;
    cfg.max_read_file_lines = 100;
    cfg.max_read_file_line_len = 1024;
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    defer held.release.set(io_mod.getIo());
    const host = client.session();
    host.accept_maintenance.store(false, .release);
    try Metadata.seed(host);
    var fast = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/fast" });
    fast.deinit();
    try std.testing.expect(host.state().?.fast_mode);
    const old_id = (try client.submitText("OLD_BACKGROUND_MODEL_TASK", "prompt")).?;
    defer alloc.free(old_id);
    try held.entered.waitTimeout(io_mod.getIo(), wait_timeout);
    const old_root = host.backgrounds.foreground().?;
    const admitted = old_root.model_capabilities;
    try std.testing.expect(admitted.supports_fast_mode);
    try std.testing.expectEqual(@as(?u32, 234_567), admitted.context_window);
    var detached = try client.call("_reirin/turn/background", .{ .session_id = client.session_id });
    detached.deinit();
    var changed = try client.call("_reirin/command/execute", .{ .session_id = client.session_id, .line = "/model remote/provider/next-model" });
    changed.deinit();
    try std.testing.expectEqualStrings("remote", host.state().?.provider.label());
    try std.testing.expectEqualStrings("local", old_root.state.provider.label());
    try std.testing.expectEqualStrings(fixture_model, old_root.state.model);
    try std.testing.expectEqualDeep(admitted, old_root.model_capabilities);
    try std.testing.expectEqual(@as(usize, 0), host.runtime.capability_resolver.catalog.items.len);
    const new_id = (try client.submitText("NEW_FOREGROUND_MODEL_TASK", "prompt")).?;
    defer alloc.free(new_id);
    var next_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = new_id, .outcome = "completed" });
    defer next_finished.deinit();
    try std.testing.expect(!held.release.isSet());
    try std.testing.expectEqual(@as(usize, 1), next.request_controls.items.len);
    try std.testing.expect(!next.request_controls.items[0].fast);
    try std.testing.expectEqualDeep(admitted, old_root.model_capabilities);
    try std.testing.expect(!held.cancel_flag.?.load(.acquire));
    held.release.set(io_mod.getIo());
    var old_finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = old_id, .outcome = "completed" });
    defer old_finished.deinit();
    host.backgrounds.join();
    try std.testing.expectEqual(@as(usize, 2), original.request_controls.items.len);
    for (original.request_controls.items) |control| try std.testing.expect(control.fast);
    for (original.request_bodies.items) |body| {
        var request = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer request.deinit();
        try std.testing.expect(fieldEquals(request.value, "model", fixture_model));
    }
}

const visual_root = @import("../visual/root.zig");
const tool_dispatch_mod = @import("../tooling/tool_dispatch.zig");

fn createVisual(session: *session_host.SessionHost, args_json: []const u8) ![]u8 {
    const alloc = std.testing.allocator;
    const result = try tool_dispatch_mod.dispatchToolCall(.{ .allocator = alloc, .visual_host = session.visualHostBridge() }, @import("../../builtins/tools.zig").registry, .{ .id = "visual-call", .name = "visual", .arguments_json = args_json });
    errdefer result.deinit(alloc);
    if (result.status != .success) {
        std.debug.print("visual tool failed: {s}\n", .{result.body});
        return error.TestUnexpectedResult;
    }
    return result.body;
}

test "SessionHost visual RPCs dispatch query and raster through the registry and persist state" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", provider_settings);
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();

    const created = try createVisual(session,
        \\{"action":"create","visual_id":"days","title":"Days","summary":"three days","mode":"interactive",
        \\ "scene":{"type":"stack","id":"root","children":[
        \\   {"type":"chart","id":"c","kind":"bar","series":[{"name":"n","points":[{"x":"mon","y":3},{"x":"tue","y":5}]}]},
        \\   {"type":"controls","id":"ctl","items":[{"kind":"toggle","id":"live","label":"Live","value":false,"action":{"kind":"dispatch","event":"toggle"}}]}]},
        \\ "data_sources":[{"name":"rows","kind":"inline","data":[{"day":"mon","n":3,"kind":"a"},{"day":"tue","n":5,"kind":"b"},{"day":"wed","n":2,"kind":"a"}]}]}
    );
    defer alloc.free(created);
    try std.testing.expectEqualStrings("<visual ok=\"true\" id=\"days\" rev=\"1\">\nthree days\n</visual>", created);
    var added = try client.wait(.{ .event_type = "block_added" });
    defer added.deinit();
    try std.testing.expect(fieldEquals(added.params().object.get("block").?, "kind", "visual"));

    // Declarative control dispatch folds the value into scene and state.
    var dispatched = try client.call("_reirin/visual/dispatch", .{ .session_id = client.session_id, .visual_id = "days", .event = "toggle", .payload = .{ .control_id = "live", .value = true }, .base_rev = @as(u64, 1) });
    defer dispatched.deinit();
    try std.testing.expectEqual(@as(i64, 2), dispatched.result().object.get("state_rev").?.integer);
    try std.testing.expect(dispatched.result().object.get("state").?.object.get("live").?.bool);
    var initial = try client.wait(.{ .event_type = "visual_state_changed", .after = added.index });
    defer initial.deinit();
    try std.testing.expectEqual(@as(i64, 1), initial.params().object.get("state_rev").?.integer);
    var changed = try client.wait(.{ .event_type = "visual_state_changed", .after = initial.index + 1 });
    defer changed.deinit();
    try std.testing.expectEqual(@as(i64, 2), changed.params().object.get("state_rev").?.integer);
    // A stale base revision is rejected without changing the visual.
    var stale = try client.request("_reirin/visual/dispatch", .{ .session_id = client.session_id, .visual_id = "days", .event = "toggle", .payload = .{ .control_id = "live", .value = false }, .base_rev = @as(u64, 1) });
    defer stale.deinit();
    try std.testing.expect(stale.parsed.value.object.get("error") != null);
    try std.testing.expectEqual(@as(u64, 2), session.visuals.get("days").?.state_rev);

    var filtered = try client.call("_reirin/visual/query", .{ .session_id = client.session_id, .visual_id = "days", .source = "rows", .filter_field = "kind", .filter_op = "eq", .filter_value = "a", .sort_by = "n", .sort_dir = "desc", .limit = @as(u64, 1) });
    defer filtered.deinit();
    try std.testing.expectEqual(@as(i64, 2), filtered.result().object.get("total").?.integer);
    const rows = filtered.result().object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expect(fieldEquals(rows[0], "day", "mon"));
    var grouped = try client.call("_reirin/visual/query", .{ .session_id = client.session_id, .visual_id = "days", .source = "rows", .group_by = "kind", .offset = @as(u64, 1) });
    defer grouped.deinit();
    // Groups page by count (a:2, b:1); offset 1 leaves only "b".
    try std.testing.expectEqual(@as(i64, 2), grouped.result().object.get("total").?.integer);
    const groups = grouped.result().object.get("groups").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), groups.len);
    try std.testing.expect(fieldEquals(groups[0], "key", "b"));
    try std.testing.expectEqual(@as(i64, 1), groups[0].object.get("count").?.integer);

    for ([_][]const u8{ "png", "sixel", "kitty" }) |encoding| {
        var rastered = try client.call("_reirin/visual/raster", .{ .session_id = client.session_id, .visual_id = "days", .node_id = "c", .width_px = @as(u32, 64), .height_px = @as(u32, 48), .theme = "dark", .encoding = encoding });
        defer rastered.deinit();
        const encoded = rastered.result().object.get("data_base64").?.string;
        const bytes = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
        defer alloc.free(bytes);
        try std.base64.standard.Decoder.decode(bytes, encoded);
        const prefix: []const u8 = if (std.mem.eql(u8, encoding, "png")) "\x89PNG" else if (std.mem.eql(u8, encoding, "sixel")) "\x1bP" else "\x1b_G";
        try std.testing.expect(std.mem.startsWith(u8, bytes, prefix));
    }

    // visuals.json restores the store and its transcript block after reopening.
    var detached = try client.call("_reirin/session/detach", .{ .session_id = client.session_id, .close = true });
    detached.deinit();
    var attached = try client.call("_reirin/session/attach", .{ .session_id = client.session_id, .workspace_root = home.root });
    defer attached.deinit();
    var restored = false;
    for (attached.result().object.get("snapshot").?.object.get("blocks").?.array.items) |block| {
        if (!fieldEquals(block, "kind", "visual")) continue;
        try std.testing.expect(fieldEquals(block, "visual_id", "days"));
        try std.testing.expectEqual(@as(i64, 2), block.object.get("state_rev").?.integer);
        try std.testing.expect(block.object.get("state").?.object.get("live").?.bool);
        restored = true;
    }
    try std.testing.expect(restored);
}

test "SessionHost visual dispatch runs a scripted L4 reducer" {
    try test_tier.requireSlow();
    if (comptime !visual_root.sandbox.supported) return test_tier.skip(.platform_unsupported, "QuickJS-ng is not linked on this target");
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", provider_settings);
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const created = try createVisual(client.session(),
        \\{"action":"create","visual_id":"fsm","title":"Steps","mode":"interactive","data_sources":[{"name":"n","kind":"inline","data":[{"v":1},{"v":2}]}],
        \\ "script":"function init(ctx) { return { step: 0 }; }\nfunction reduce(state, event, ctx) { return event.type === 'step' ? { step: state.step + 1 } : state; }\nfunction view(state, ctx) { const q = ctx.query('n', {}); return { type: 'text', id: 't', text: 'step ' + state.step + ' of ' + q.total }; }"}
    );
    defer alloc.free(created);
    for ([_]i64{ 1, 2 }) |step| {
        var dispatched = try client.call("_reirin/visual/dispatch", .{ .session_id = client.session_id, .visual_id = "fsm", .event = "step" });
        defer dispatched.deinit();
        try std.testing.expectEqual(step, dispatched.result().object.get("state").?.object.get("step").?.integer);
        const expected = try std.fmt.allocPrint(alloc, "step {d} of 2", .{step});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, dispatched.result().object.get("scene").?.object.get("text").?.string);
    }
}

test "SessionHost turn submit visual_action keeps the composer draft and labels the user card" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", provider_settings);
    var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "INSPECTED" }});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    var updated = try client.call("_reirin/draft/update", .{ .session_id = client.session_id, .base_revision = @as(u64, 0), .text = "UNSENT_COMPOSER_TEXT", .attachments = &.{}, .skills = &.{} });
    defer updated.deinit();
    const revision = updated.result().object.get("revision").?.integer;
    const action = .{ .visual_id = "arch-map", .state_rev = @as(u64, 3), .action_id = "inspect_node", .label = "Inspect registry.zig", .payload = .{ .node = "registry" } };

    var conflict = try client.request("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = revision + 1, .mode = "prompt", .visual_action = action });
    defer conflict.deinit();
    try std.testing.expect(fieldEquals(conflict.parsed.value.object.get("error").?.object.get("data").?, "code", "draft_conflict"));
    var invalid = try client.request("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = revision, .mode = "prompt", .visual_action = .{ .visual_id = "arch-map", .state_rev = @as(u64, 3), .action_id = "", .label = "x" } });
    defer invalid.deinit();
    try std.testing.expect(invalid.parsed.value.object.get("error") != null);

    var submitted = try client.call("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = revision, .mode = "prompt", .visual_action = action });
    defer submitted.deinit();
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = submitted.result().object.get("turn_id").?.string, .outcome = "completed" });
    defer finished.deinit();
    try support.expectBodyContains(&gateway, 0, "[Visual Action] Inspect registry.zig");
    try support.expectBodyContains(&gateway, 0, "inspect_node");

    const session = client.session();
    var draft = try session.drafts.?.snapshot(alloc);
    defer draft.deinit();
    try std.testing.expectEqualStrings("UNSENT_COMPOSER_TEXT", draft.draft.text);
    try std.testing.expectEqual(@as(u64, @intCast(revision)), draft.draft.revision);
    const snapshot = try session.snapshot(alloc, .en);
    defer alloc.free(snapshot);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, snapshot, .{});
    defer parsed.deinit();
    var cards: usize = 0;
    for (parsed.value.object.get("blocks").?.array.items) |block| {
        if (!fieldEquals(block, "kind", "user")) continue;
        try std.testing.expect(fieldEquals(block, "text", "Inspect registry.zig"));
        try std.testing.expect(fieldEquals(block.object.get("visual_action").?, "action_id", "inspect_node"));
        cards += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), cards);
}

test "SessionHost blocking visual opens a visual interaction and masks secret fields" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", provider_settings);
    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();
    const session = client.session();
    const Tool = struct {
        session: *session_host.SessionHost,
        body: ?[]u8 = null,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.body = createVisual(self.session,
                \\{"action":"create","visual_id":"login","title":"Connect","mode":"blocking",
                \\ "scene":{"type":"controls","id":"form","items":[{"kind":"text_input","id":"token","label":"Token","secret":true},{"kind":"button","id":"go","label":"Connect","action":{"kind":"submit","action_id":"connect","label":"Connect"}}]}}
            ) catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    var tool: Tool = .{ .session = session };
    const thread = try io_mod.spawnThread(.{}, Tool.run, .{&tool});
    var opened = try client.wait(.{ .event_type = "interaction_opened" });
    defer opened.deinit();
    const interaction = opened.params().object.get("interaction").?;
    try std.testing.expect(fieldEquals(interaction, "kind", "visual"));
    try std.testing.expect(fieldEquals(interaction, "visual_id", "login"));
    try std.testing.expect(fieldEquals(interaction, "block_id", "visual-login"));
    try std.testing.expectEqual(@as(i64, 1), interaction.object.get("state_rev").?.integer);
    try std.testing.expectEqualStrings("token", interaction.object.get("secret_fields").?.array.items[0].string);
    var responded = try client.call("_reirin/interaction/respond", .{ .session_id = client.session_id, .interaction_id = interaction.object.get("interaction_id").?.string, .value = .{ .action_id = "connect", .label = "Connect", .values = .{ .token = "SUPER_SECRET_TOKEN" } } });
    defer responded.deinit();
    thread.join();
    if (tool.failure) |err| return err;
    const body = tool.body.?;
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "SUPER_SECRET_TOKEN") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"action_id\":\"connect\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "[secret provided]") != null);
    const shown = try session.snapshot(alloc, .en);
    defer alloc.free(shown);
    try std.testing.expect(std.mem.find(u8, shown, "SUPER_SECRET_TOKEN") == null);
}

test "SessionHost streams inline visuals interleaved with prose, propagates shared state, and drives tick_ms animations" {
    try test_tier.requireSlow();
    if (comptime !visual_root.sandbox.supported) return test_tier.skip(.platform_unsupported, "QuickJS-ng is not linked on this target");
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", provider_settings);

    const chunks = [_][]const u8{
        "Section 01 intro.\n<reirin-",
        "visual id=\"sec-02\" title=\"Counter\" mode=\"interactive\">\n",
        "{\"script\":\"function init(ctx){ctx.setShared('count',1);return {};}",
        "function reduce(s,e,ctx){if(e.type==='inc')ctx.setShared('count',(ctx.getShared('count')||0)+1);return s;}",
        "function view(s,ctx){return {type:'text',id:'v',text:'C='+(ctx.shared.count||0)};}\"}\n</reirin-",
        "visual>\nMiddle prose.\n<reirin-visual id=\"sec-08\" title=\"Mirror\" mode=\"interactive\">\n",
        "{\"script\":\"function init(ctx){return {};}function reduce(s,e,ctx){if(e.type==='add5')ctx.setShared('count',(ctx.getShared('count')||0)+5);return s;}",
        "function view(s,ctx){return {type:'text',id:'m',text:'M='+(ctx.shared.count||0)};}\"}\n</reirin-visual>\n",
        "Final prose.",
    };
    const full_reply = try std.mem.concat(alloc, u8, &chunks);
    defer alloc.free(full_reply);
    var gateway = support.FakeGateway.init(alloc, &.{.{
        .chunks = &chunks,
        .content = full_reply,
    }});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();

    var updated = try client.call("_reirin/draft/update", .{ .session_id = client.session_id, .base_revision = @as(u64, 0), .text = "Show live visuals", .attachments = &.{}, .skills = &.{} });
    defer updated.deinit();
    const revision = updated.result().object.get("revision").?.integer;
    var submitted = try client.call("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = revision, .mode = "prompt" });
    defer submitted.deinit();
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = submitted.result().object.get("turn_id").?.string, .outcome = "completed" });
    defer finished.deinit();

    const session = client.session();
    const snap_json = try session.snapshot(alloc, .en);
    defer alloc.free(snap_json);
    const snap = try std.json.parseFromSlice(std.json.Value, alloc, snap_json, .{});
    defer snap.deinit();

    // Verify zero raw tag or JS leakage in assistant blocks and interleaved order.
    var saw_sec02 = false;
    var saw_sec08 = false;
    var assistant_count: usize = 0;
    for (snap.value.object.get("blocks").?.array.items) |block| {
        const kind = block.object.get("kind").?.string;
        if (std.mem.eql(u8, kind, "assistant")) {
            assistant_count += 1;
            const text = block.object.get("text").?.string;
            try std.testing.expect(std.mem.find(u8, text, "reirin-visual") == null);
            try std.testing.expect(std.mem.find(u8, text, "setShared") == null);
        } else if (std.mem.eql(u8, kind, "visual")) {
            const vid = block.object.get("visual_id").?.string;
            if (std.mem.eql(u8, vid, "sec-02")) saw_sec02 = true;
            if (std.mem.eql(u8, vid, "sec-08")) saw_sec08 = true;
        }
    }
    try std.testing.expect(saw_sec02 and saw_sec08);
    try std.testing.expect(assistant_count >= 2);

    // Cross-visual shared state: dispatch on sec-08 updates sec-02 automatically!
    var d1 = try client.call("_reirin/visual/dispatch", .{ .session_id = client.session_id, .visual_id = "sec-08", .event = "add5" });
    defer d1.deinit();
    try std.testing.expectEqualStrings("M=6", d1.result().object.get("scene").?.object.get("text").?.string);
    try std.testing.expect(std.mem.find(u8, session.visuals.get("sec-02").?.scene_json, "\"C=6\"") != null);

    // Active tick_ms animation loop advances on pollVisualTicks and pauses cleanly.
    const anim = try createVisual(session,
        \\{"action":"create","visual_id":"wave","title":"Wave","mode":"interactive","tick_ms":50,
        \\ "script":"function init(){return {frame:0,playing:true};}function reduce(s,e){if(e.type==='tick')return {...s,frame:s.frame+1};if(e.type==='pause')return {...s,playing:false};return s;}function view(s){return {type:'progress',id:'p',label:'Frame',value:s.frame,max:100};}"}
    );
    defer alloc.free(anim);
    const base_ms: i64 = blk: {
        session.mutex.lockUncancelable(io_mod.getIo());
        defer session.mutex.unlock(io_mod.getIo());
        break :blk @max(session.visuals.get("wave").?.next_tick_ms, 1_000_000);
    };
    try session.pollVisualTicks(base_ms);
    try session.pollVisualTicks(base_ms + 60);
    {
        session.mutex.lockUncancelable(io_mod.getIo());
        defer session.mutex.unlock(io_mod.getIo());
        const wave_rec = session.visuals.get("wave").?;
        try std.testing.expect(wave_rec.state_rev >= 2);
        try std.testing.expect(std.mem.find(u8, wave_rec.scene_json, "\"value\":0") == null);
    }
    var paused = try client.call("_reirin/visual/dispatch", .{ .session_id = client.session_id, .visual_id = "wave", .event = "pause" });
    defer paused.deinit();
    const rev_paused = blk: {
        session.mutex.lockUncancelable(io_mod.getIo());
        defer session.mutex.unlock(io_mod.getIo());
        break :blk session.visuals.get("wave").?.state_rev;
    };
    try session.pollVisualTicks(base_ms + 200);
    {
        session.mutex.lockUncancelable(io_mod.getIo());
        defer session.mutex.unlock(io_mod.getIo());
        try std.testing.expectEqual(rev_paused, session.visuals.get("wave").?.state_rev);
    }
}

test "SessionHost streams visual tool_input_delta, preserves mid-stream slider/tabs/collapse state, and upgrades in place on create" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", provider_settings);

    const chunk1 =
        \\{"action":"create","visual_id":"stream-tool","title":"Live Tool","mode":"interactive","scene":{"type":"stack","id":"root","children":[
        \\{"type":"controls","id":"ctl","items":[{"kind":"slider","id":"gain","label":"Gain","min":0,"max":10,"value":2}]},
        \\{"type":"tabs","id":"charts","active":"a","tabs":[{"id":"a","label":"A","content":{"type":"text","text":"Tab A"}},{"id":"b","label":"B","content":{"type":"text","text":"Tab B"}}]},
        \\{"type":"collapse","id":"acc","title":"Details","open":false,"content":{"type":"progress","id":"pg","label":"Load","value":50,"max":100}}
    ;
    const chunk2 =
        \\,{"type":"math","id":"eq","latex":"f(x)=ax^2+bx+c"}]}}
    ;
    const full_args = chunk1 ++ chunk2;

    const ToolCall = @import("../shared/types.zig").ToolCall;
    const tool_call = ToolCall{
        .id = "call_vis_1",
        .name = "visual",
        .arguments_json = full_args,
    };

    const MidStreamHook = struct {
        client: *RouteClient = undefined,
        interacted: bool = false,
        saw_streaming_flag: bool = false,

        fn onChunk(raw: *anyopaque, chunk_idx: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (chunk_idx != 0 or self.interacted) return;
            const session = self.client.session();
            {
                session.mutex.lockUncancelable(io_mod.getIo());
                defer session.mutex.unlock(io_mod.getIo());
                if (session.visuals.get("stream-tool")) |rec| {
                    self.saw_streaming_flag = rec.streaming;
                }
            }
            // User interacts with slider, tabs, AND collapse while chunk2 has not arrived yet!
            var d_slider = try self.client.call("_reirin/visual/dispatch", .{
                .session_id = self.client.session_id,
                .visual_id = "stream-tool",
                .event = "change",
                .payload = .{ .control_id = "gain", .value = 9 },
            });
            defer d_slider.deinit();
            var d_tab = try self.client.call("_reirin/visual/dispatch", .{
                .session_id = self.client.session_id,
                .visual_id = "stream-tool",
                .event = "tab_select",
                .payload = .{ .node_id = "charts", .value = "b" },
            });
            defer d_tab.deinit();
            var d_col = try self.client.call("_reirin/visual/dispatch", .{
                .session_id = self.client.session_id,
                .visual_id = "stream-tool",
                .event = "collapse_toggle",
                .payload = .{ .node_id = "acc", .value = true },
            });
            defer d_col.deinit();
            self.interacted = true;
        }
    };

    var hook: MidStreamHook = .{};
    var gateway = support.FakeGateway.init(alloc, &.{
        .{
            .chunks = &.{"Streaming tool visual now:"},
            .content = "Streaming tool visual now:",
            .streamed_tool_starts = &.{tool_call},
            .streamed_tool_input_chunks = &.{ chunk1, chunk2 },
            .tool_calls = &.{tool_call},
        },
        .{
            .chunks = &.{"Done."},
            .content = "Done.",
        },
    });
    defer gateway.deinit();
    gateway.on_tool_input_chunk_ctx = &hook;
    gateway.on_tool_input_chunk = MidStreamHook.onChunk;

    var cfg = config(home.home, &gateway);
    cfg.minimal_kernel = false;
    cfg.allow_native_tools = true;
    cfg.provider_set.host_bundle = nativeHostBundle(&gateway);
    const client = try RouteClient.create(alloc, cfg, home.home, home.root);
    defer client.destroy();
    hook.client = client;

    var updated = try client.call("_reirin/draft/update", .{ .session_id = client.session_id, .base_revision = @as(u64, 0), .text = "Build visual", .attachments = &.{}, .skills = &.{} });
    defer updated.deinit();
    const revision = updated.result().object.get("revision").?.integer;
    var submitted = try client.call("_reirin/turn/submit", .{ .session_id = client.session_id, .draft_revision = revision, .mode = "prompt" });
    defer submitted.deinit();
    var finished = try client.wait(.{ .event_type = "turn_finished", .turn_id = submitted.result().object.get("turn_id").?.string, .outcome = "completed" });
    defer finished.deinit();

    try std.testing.expectEqual(true, hook.interacted);
    try std.testing.expectEqual(true, hook.saw_streaming_flag);

    // Confirm the real `visual` tool executed through SessionHost.executeVisualTool
    // and upgraded in place without DuplicateVisual!
    try std.testing.expect(gateway.request_bodies.items.len >= 2);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[1], "stream-tool") != null);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[1], "DuplicateVisual") == null);

    const session = client.session();
    const rec = session.visuals.get("stream-tool").?;
    try std.testing.expectEqual(false, rec.streaming);
    // All three mid-stream user interactions survived chunk 2 AND final visual.create upgrade!
    try std.testing.expect(std.mem.find(u8, rec.scene_json, "\"value\":9") != null);
    try std.testing.expect(std.mem.find(u8, rec.scene_json, "\"active\":\"b\"") != null);
    try std.testing.expect(std.mem.find(u8, rec.scene_json, "\"open\":true") != null);
    // And the late chunk2 math node was added cleanly.
    try std.testing.expect(std.mem.find(u8, rec.scene_json, "ax^2") != null);
}

test "SessionHost visualTickerMain ticks concurrently with dispatches, stops cleanly on park, and resumes on reopen and attach" {
    try test_tier.requireSlow();
    if (comptime !visual_root.sandbox.supported) return test_tier.skip(.platform_unsupported, "QuickJS-ng is not linked on this target");
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", provider_settings);

    var gateway = support.FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    const client = try RouteClient.create(alloc, config(home.home, &gateway), home.home, home.root);
    defer client.destroy();

    const session = client.session();
    const created = try createVisual(session,
        \\{"action":"create","visual_id":"live-wave","title":"Live Wave","mode":"interactive","tick_ms":50,
        \\ "script":"function init(){return {frame:0,clicks:0,playing:true};}function reduce(s,e){if(e.type==='tick')return {...s,frame:s.frame+1};if(e.type==='bump')return {...s,clicks:s.clicks+1};return s;}function view(s){return {type:'text',id:'t',text:'f='+s.frame+',c='+s.clicks};}"}
    );
    defer alloc.free(created);

    // Drive live dispatches (without base_rev) concurrently with real visualTickerMain thread.
    var cursor: usize = 0;
    for (0..4) |_| {
        var resp = try client.call("_reirin/visual/dispatch", .{
            .session_id = client.session_id,
            .visual_id = "live-wave",
            .event = "bump",
        });
        defer resp.deinit();
    }

    // Wait event-driven via RouteClient for real ticker thread to emit block_updated with tick_count >= 1.
    var saw_tick_before_park = false;
    while (!saw_tick_before_park) {
        var ev = try client.wait(.{ .event_type = "block_updated", .after = cursor });
        cursor = ev.index + 1;
        ev.deinit();
        session.mutex.lockUncancelable(io_mod.getIo());
        const tc = session.visuals.get("live-wave").?.tick_count;
        const scene_has_clicks = std.mem.find(u8, session.visuals.get("live-wave").?.scene_json, ",c=4") != null;
        session.mutex.unlock(io_mod.getIo());
        if (tc >= 1 and scene_has_clicks) saw_tick_before_park = true;
    }
    try std.testing.expect(saw_tick_before_park);

    // Detach and park -> visualTickerMain must stop and join cleanly.
    client.host.disconnected(&client.connection);
    try session.park();
    try std.testing.expect(session.visual_ticker_thread == null);

    // Reopen via a fresh client attach -> attach() must restart visualTickerMain automatically!
    var other: RouteClient = .{ .alloc = alloc, .host = client.host, .connection = undefined };
    defer other.clearLines();
    other.connection = .{ .id = 2401, .info = .{ .kind = .desktop, .reirin = true, .locale = "en" }, .ctx = &other, .send_fn = RouteClient.receive, .prepare_fn = RouteClient.prepare, .close_fn = RouteClient.close };
    client.host.connected(&other.connection);
    defer client.host.disconnected(&other.connection);
    var attached = try other.call("_reirin/session/attach", .{ .session_id = client.session_id });
    defer attached.deinit();

    const rev_after_reopen = blk: {
        session.mutex.lockUncancelable(io_mod.getIo());
        defer session.mutex.unlock(io_mod.getIo());
        break :blk session.visuals.get("live-wave").?.state_rev;
    };

    var other_cursor: usize = 0;
    var ticked_after_reopen = false;
    while (!ticked_after_reopen) {
        var ev = try other.wait(.{ .event_type = "block_updated", .after = other_cursor });
        other_cursor = ev.index + 1;
        ev.deinit();
        session.mutex.lockUncancelable(io_mod.getIo());
        const rev_now = session.visuals.get("live-wave").?.state_rev;
        session.mutex.unlock(io_mod.getIo());
        if (rev_now > rev_after_reopen) ticked_after_reopen = true;
    }
    try std.testing.expect(ticked_after_reopen);
}
