const std = @import("std");
const http_proxy = @import("http_proxy");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const test_tier = @import("test_tier");
const http_transport = @import("http_transport.zig");
const sse = @import("sse.zig");
const mcp_auth = @import("mcp_auth.zig");
const mcp_contract = @import("mcp_contract.zig");
const operation_control = @import("operation_control.zig");
const protocol_negotiation = @import("protocol_negotiation.zig");
const streamable_http = @import("streamable_http.zig");
const protocol_messages = @import("protocol_messages.zig");

const Allocator = std.mem.Allocator;
const max_sse_events: usize = 1024;
const close_timeout_ms: i64 = 250;

pub const Version = protocol_negotiation.LegacyVersion;

const supported_versions = [_]Version{
    .v2025_11_25,
    .v2025_06_18,
    .v2025_03_26,
};
pub const preferred_version = supported_versions[0];

fn parseVersion(value: []const u8) ?Version {
    const version = Version.parse(value) orelse return null;
    return if (std.mem.findScalar(Version, &supported_versions, version) != null) version else null;
}

fn sendsProtocolHeader(version: Version) bool {
    return version != .v2025_03_26;
}

fn allowsPollingClose(version: Version) bool {
    return version == .v2025_11_25;
}

pub const Control = struct {
    telemetry_ctx: telemetry.Context = .{},
    telemetry_server: []const u8 = "",
    deadline: std.Io.Clock.Timestamp,
    deadline_gate: ?*operation_control.DeadlineGate = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool) = null,

    pub fn cancellation(self: Control) operation_control.CancellationSources {
        return .{
            .caller = self.cancel_flag,
            .runtime = self.lifecycle_cancel_flag,
        };
    }
};

const ServerRequestSink = mcp_contract.ServerRequestSink;
const ResponseObserver = mcp_contract.ResponseObserver;

pub const Initialized = struct {
    client: *Client,
    response_body: []u8,

    pub fn deinitResponse(self: *Initialized, alloc: Allocator) void {
        mem_utils.free(alloc, self.response_body);
        self.response_body = undefined;
    }
};

const InitializeOptions = struct {
    url: []const u8,
    static_headers: []const mcp_contract.McpHttpHeader,
    request_body: []const u8,
    request_id: u64,
    max_response_bytes: usize,
    max_event_bytes: usize,
    control: Control,
    auth_challenge: ?*?[]u8 = null,
};

pub const RequestOptions = struct {
    request_id: u64,
    request_body: []const u8,
    max_response_bytes: usize,
    max_event_bytes: usize,
    progress: ?mcp_contract.ProgressSink = null,
    response_observer: ?ResponseObserver = null,
    server_requests: ?ServerRequestSink = null,
    notifications: ?mcp_contract.NotificationSink = null,
    control: Control,
    committed: ?*std.atomic.Value(bool) = null,
    precommit: ?*mcp_contract.TransportPrecommit = null,
};

pub const Client = struct {
    telemetry_ctx: telemetry.Context = .{},
    telemetry_server: []const u8 = "",
    owner_allocator: Allocator,
    url: []const u8,
    static_headers: []const mcp_contract.McpHttpHeader,
    version: Version,
    session_id: ?[]u8,
    stopping: std.atomic.Value(bool) = .init(false),
    lifecycle_mutex: std.Io.Mutex = .init,
    lifecycle_cond: std.Io.Condition = .init,
    active_users: usize = 0,
    retiring: bool = false,
    session_retired: std.atomic.Value(bool) = .init(false),
    auth_mutex: std.Io.Mutex = .init,
    auth_challenge: ?[]u8 = null,

    pub fn deinit(self: *Client) void {
        self.retire();
        self.terminateSession();
        self.destroy();
    }

    /// Teardown for process exit and cancelled connections: skips the session
    /// DELETE round trip. The server expires sessions its client abandons.
    pub fn deinitWithoutSessionTermination(self: *Client) void {
        self.retire();
        self.destroy();
    }

    fn retire(self: *Client) void {
        self.lifecycle_mutex.lockUncancelable(io_mod.getIo());
        self.retiring = true;
        self.stopping.store(true, .release);
        self.lifecycle_cond.broadcast(io_mod.getIo());
        while (self.active_users != 0) {
            self.lifecycle_cond.waitUncancelable(io_mod.getIo(), &self.lifecycle_mutex);
        }
        self.lifecycle_mutex.unlock(io_mod.getIo());
    }

    fn destroy(self: *Client) void {
        if (self.session_id) |value| self.owner_allocator.free(value);
        if (self.auth_challenge) |value| self.owner_allocator.free(value);
        const alloc = self.owner_allocator;
        alloc.destroy(self);
    }

    pub fn acquireUse(self: *Client) bool {
        self.lifecycle_mutex.lockUncancelable(io_mod.getIo());
        defer self.lifecycle_mutex.unlock(io_mod.getIo());
        if (self.retiring or self.stopping.load(.acquire)) return false;
        self.active_users += 1;
        return true;
    }

    pub fn releaseUse(self: *Client) void {
        self.lifecycle_mutex.lockUncancelable(io_mod.getIo());
        std.debug.assert(self.active_users > 0);
        self.active_users -= 1;
        if (self.active_users == 0) self.lifecycle_cond.broadcast(io_mod.getIo());
        self.lifecycle_mutex.unlock(io_mod.getIo());
    }

    /// Stops new work and records that the server rejected this session id.
    /// The id stays owned by the client because requests already in flight are
    /// still sending it as a header, so only `deinit` may free it: it drains
    /// `active_users` and runs after the subscription listener is joined.
    pub fn retireExpiredSession(self: *Client) void {
        self.session_retired.store(true, .release);
        self.stopping.store(true, .release);
    }

    pub fn request(self: *Client, alloc: Allocator, options: RequestOptions) ![]u8 {
        const parent = if (std.meta.eql(options.control.telemetry_ctx, telemetry.Context{})) self.telemetry_ctx else options.control.telemetry_ctx;
        var span = telemetry.startSpan("reirin.mcp.request", parent, .client);
        defer span.end();
        span.attr("reirin.mcp.server", if (options.control.telemetry_server.len == 0) self.telemetry_server else options.control.telemetry_server);
        span.attr("reirin.mcp.transport", "http");
        span.attr("reirin.mcp.method", protocol_messages.requestMethod(options.request_body));
        errdefer |err| {
            span.fail(@errorName(err));
            telemetry.log(.err, "mcp", span.context(), "legacy HTTP request failed request_id={d} err={s}", .{ options.request_id, @errorName(err) });
        }
        if (self.stopping.load(.acquire)) return error.McpConnectionClosed;
        var response = try runBounded(alloc, .{
            .method = .POST,
            .url = self.url,
            .static_headers = self.static_headers,
            .version = self.version,
            .session_id = self.session_id,
            .request_body = options.request_body,
            .request_id = options.request_id,
            .max_response_bytes = options.max_response_bytes,
            .max_event_bytes = options.max_event_bytes,
            .progress = options.progress,
            .response_observer = options.response_observer,
            .server_requests = options.server_requests,
            .notifications = options.notifications,
            .control = options.control,
            .committed = options.committed,
            .precommit = options.precommit,
            .auth_client = self,
        });
        defer response.deinit(alloc);
        if (response.authentication_rejected) {
            try self.rememberAuthChallenge(response.www_authenticate);
            return error.McpAuthenticationRequired;
        }
        if (protocol_messages.responseHasError(response.body)) span.fail("McpProtocolError");
        return mem_utils.dupe(alloc, response.body);
    }

    pub fn sendNotification(
        self: *Client,
        alloc: Allocator,
        body: []const u8,
        control: Control,
    ) !void {
        if (self.stopping.load(.acquire)) return error.McpConnectionClosed;
        var response = try runBounded(alloc, .{
            .method = .POST,
            .url = self.url,
            .static_headers = self.static_headers,
            .version = self.version,
            .session_id = self.session_id,
            .request_body = body,
            .expected_notification = true,
            .max_response_bytes = 1,
            .max_event_bytes = 1,
            .control = control,
            .auth_client = self,
        });
        defer response.deinit(alloc);
        if (response.authentication_rejected) {
            try self.rememberAuthChallenge(response.www_authenticate);
            return error.McpAuthenticationRequired;
        }
    }

    pub fn listenNotifications(
        self: *Client,
        alloc: Allocator,
        max_event_bytes: usize,
        notifications: mcp_contract.NotificationSink,
        control: Control,
    ) !void {
        const parent = if (std.meta.eql(control.telemetry_ctx, telemetry.Context{})) self.telemetry_ctx else control.telemetry_ctx;
        var span = telemetry.startSpan("reirin.mcp.request", parent, .client);
        defer span.end();
        span.attr("reirin.mcp.server", if (control.telemetry_server.len == 0) self.telemetry_server else control.telemetry_server);
        span.attr("reirin.mcp.transport", "http");
        span.attr("reirin.mcp.method", "notifications/listen");
        errdefer |err| {
            span.fail(@errorName(err));
            telemetry.log(.err, "mcp", span.context(), "legacy HTTP notification listener failed err={s}", .{@errorName(err)});
        }
        if (self.stopping.load(.acquire)) return error.McpConnectionClosed;
        var response = try runBounded(alloc, .{
            .method = .GET,
            .url = self.url,
            .static_headers = self.static_headers,
            .version = self.version,
            .session_id = self.session_id,
            .max_response_bytes = 1,
            .max_event_bytes = max_event_bytes,
            .notifications = notifications,
            .control = control,
            .auth_client = self,
        });
        response.deinit(alloc);
    }

    pub fn copyAuthChallenge(self: *Client, alloc: Allocator) !?[]u8 {
        self.auth_mutex.lockUncancelable(io_mod.getIo());
        defer self.auth_mutex.unlock(io_mod.getIo());
        return if (self.auth_challenge) |value| try mem_utils.dupe(alloc, value) else null;
    }

    fn rememberAuthChallenge(self: *Client, value: ?[]const u8) !void {
        const replacement = if (value) |header|
            try self.owner_allocator.dupe(u8, header)
        else
            null;
        self.auth_mutex.lockUncancelable(io_mod.getIo());
        defer self.auth_mutex.unlock(io_mod.getIo());
        if (self.auth_challenge) |previous| self.owner_allocator.free(previous);
        self.auth_challenge = replacement;
    }

    /// Whether teardown should still send the session DELETE. Split out so a
    /// test can assert both directions; `terminateSession` swallows every
    /// transport error, so the skip is otherwise unobservable.
    fn shouldTerminateSession(self: *const Client) bool {
        if (self.session_id == null) return false;
        // The server answered 404 for this session id, so a DELETE would very
        // likely 404 as well. Skip it rather than spend a request.
        return !self.session_retired.load(.acquire);
    }

    fn terminateSession(self: *Client) void {
        if (!self.shouldTerminateSession()) return;
        const deadline = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)
            .addDuration(.{
            .clock = .awake,
            .raw = .fromMilliseconds(close_timeout_ms),
        });
        var response = runBounded(self.owner_allocator, .{
            .method = .DELETE,
            .url = self.url,
            .static_headers = self.static_headers,
            .version = self.version,
            .session_id = self.session_id,
            .max_response_bytes = 1,
            .max_event_bytes = 1,
            .control = .{ .deadline = deadline },
        }) catch |err| {
            telemetry.log(
                .err,
                "mcp",
                .{},
                "legacy HTTP session cleanup failed version={s} err={s}",
                .{ self.version.string(), @errorName(err) },
            );
            return;
        };
        response.deinit(self.owner_allocator);
    }
};

pub fn initialize(alloc: Allocator, options: InitializeOptions) !Initialized {
    var span = telemetry.startSpan("reirin.mcp.request", options.control.telemetry_ctx, .client);
    defer span.end();
    span.attr("reirin.mcp.server", options.control.telemetry_server);
    span.attr("reirin.mcp.transport", "http");
    span.attr("reirin.mcp.method", "initialize");
    errdefer |err| {
        span.fail(@errorName(err));
        telemetry.log(.err, "mcp", span.context(), "legacy HTTP initialization failed err={s}", .{@errorName(err)});
    }
    try streamable_http.validateEndpoint(options.url);
    var response = try runBounded(alloc, .{
        .method = .POST,
        .url = options.url,
        .static_headers = options.static_headers,
        .request_body = options.request_body,
        .request_id = options.request_id,
        .capture_session = true,
        .max_response_bytes = options.max_response_bytes,
        .max_event_bytes = options.max_event_bytes,
        .control = options.control,
    });
    errdefer response.deinit(alloc);
    try transferInitializeAuthChallenge(options.auth_challenge, &response);

    const version = try initializedVersion(alloc, response.body);
    if (response.session_id) |session_id| {
        try validateSessionId(session_id);
    }

    const client = try alloc.create(Client);
    errdefer alloc.destroy(client);
    client.* = .{
        .telemetry_ctx = options.control.telemetry_ctx,
        .telemetry_server = options.control.telemetry_server,
        .owner_allocator = alloc,
        .url = options.url,
        .static_headers = options.static_headers,
        .version = version,
        .session_id = response.session_id,
    };
    response.session_id = null;
    const body = response.body;
    response.body = &.{};
    response.deinit(alloc);
    return .{
        .client = client,
        .response_body = body,
    };
}

fn transferInitializeAuthChallenge(
    out: ?*?[]u8,
    response: *OperationResponse,
) !void {
    if (!response.authentication_rejected) return;
    if (out) |destination| {
        destination.* = response.www_authenticate;
        response.www_authenticate = null;
    }
    return error.McpAuthenticationRequired;
}

pub fn validateSessionId(value: []const u8) !void {
    if (value.len == 0 or value.len > 1024) return error.InvalidMcpSessionId;
    for (value) |byte| {
        if (byte < 0x21 or byte > 0x7e) return error.InvalidMcpSessionId;
    }
}

fn initializedVersion(alloc: Allocator, body: []const u8) !Version {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch
        return error.McpInvalidJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.McpInvalidResult;
    const result = parsed.value.object.get("result") orelse
        return error.McpNoResult;
    if (result != .object) return error.McpInvalidResult;
    const protocol_version = result.object.get("protocolVersion") orelse
        return error.McpUnsupportedProtocolVersion;
    if (protocol_version != .string) return error.McpUnsupportedProtocolVersion;
    return parseVersion(protocol_version.string) orelse
        error.McpUnsupportedProtocolVersion;
}

const OperationOptions = struct {
    method: std.http.Method,
    url: []const u8,
    static_headers: []const mcp_contract.McpHttpHeader,
    version: ?Version = null,
    session_id: ?[]const u8 = null,
    last_event_id: ?[]const u8 = null,
    request_body: []const u8 = "",
    request_id: ?u64 = null,
    capture_session: bool = false,
    expected_notification: bool = false,
    max_response_bytes: usize,
    max_event_bytes: usize,
    progress: ?mcp_contract.ProgressSink = null,
    response_observer: ?ResponseObserver = null,
    server_requests: ?ServerRequestSink = null,
    notifications: ?mcp_contract.NotificationSink = null,
    control: Control,
    committed: ?*std.atomic.Value(bool) = null,
    precommit: ?*mcp_contract.TransportPrecommit = null,
    auth_client: ?*Client = null,
};

const OperationResponse = struct {
    body: []u8,
    session_id: ?[]u8 = null,
    authentication_rejected: bool = false,
    www_authenticate: ?[]u8 = null,

    pub fn deinit(self: *OperationResponse, alloc: Allocator) void {
        if (self.body.len > 0) mem_utils.free(alloc, self.body);
        if (self.session_id) |value| mem_utils.free(alloc, value);
        if (self.www_authenticate) |value| mem_utils.free(alloc, value);
        self.* = undefined;
    }
};

fn runBounded(alloc: Allocator, options: OperationOptions) !OperationResponse {
    try streamable_http.validateEndpoint(options.url);
    try streamable_http.validateStaticHeaders(options.static_headers);
    if (options.max_response_bytes == 0 or options.max_event_bytes == 0) {
        return error.InvalidResponseLimit;
    }
    if (options.session_id) |session_id| try validateSessionId(session_id);

    const cancellation = options.control.cancellation();
    if (cancellation.cancelled()) return error.Cancelled;
    if (controlExpired(options.control)) {
        return error.McpRequestTimedOut;
    }
    return streamable_http.raceOperation(
        OperationResponse,
        runCore,
        alloc,
        options,
        cancellation,
        waitForControlDeadline,
        options.control,
    );
}

fn runCore(alloc: Allocator, options: OperationOptions) !OperationResponse {
    return switch (options.method) {
        .POST => postCore(alloc, options),
        .GET => notificationGetCore(alloc, options),
        .DELETE => deleteCore(alloc, options),
        else => error.UnsupportedHttpMethod,
    };
}

fn notificationGetCore(alloc: Allocator, options: OperationOptions) !OperationResponse {
    const sink = options.notifications orelse return error.MissingNotificationSink;
    var last_event_id: ?[]u8 = null;
    defer if (last_event_id) |value| mem_utils.free(alloc, value);

    while (true) {
        var next_options = options;
        next_options.last_event_id = last_event_id;
        const resumed = try notificationGetOnceCore(alloc, next_options, sink);
        if (last_event_id) |value| mem_utils.free(alloc, value);
        last_event_id = resumed.last_event_id;
        if (resumed.retry_ms > 0) try waitRetryDelay(options.control, resumed.retry_ms);
    }
}

/// Sleeps for a server-requested reconnect delay, never past the operation
/// deadline, and fails when the deadline has already passed.
fn waitRetryDelay(control: Control, retry_ms: u32) !void {
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    if (controlExpired(control)) return error.McpRequestTimedOut;
    const delay_deadline = now.addDuration(.{
        .clock = .awake,
        .raw = .fromMilliseconds(retry_ms),
    });
    const deadline = controlDeadline(control);
    const wake = if (std.Io.Clock.Timestamp.compare(
        delay_deadline,
        .lt,
        deadline,
    )) delay_deadline else deadline;
    try wake.wait(io_mod.getIo());
}

const NotificationResume = struct {
    last_event_id: ?[]u8,
    retry_ms: u32,
};

fn notificationGetOnceCore(
    alloc: Allocator,
    options: OperationOptions,
    sink: mcp_contract.NotificationSink,
) !NotificationResume {
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(alloc);
    try appendHeaders(alloc, &headers, options, false);

    const uri = std.Uri.parse(options.url) catch return error.InvalidEndpoint;
    var client: http_proxy.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    var request = try client.request(.GET, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{ .accept_encoding = .omit },
        .extra_headers = headers.items,
    });
    defer request.deinit();
    try request.sendBodiless();
    var response = try request.receiveHead(&.{});
    if (response.head.status.class() == .redirect) return error.RedirectNotAllowed;
    if (try authenticationRejection(alloc, response.head)) |rejection_value| {
        var rejection = rejection_value;
        defer rejection.deinit(alloc);
        if (options.auth_client) |auth_client| {
            try auth_client.rememberAuthChallenge(rejection.www_authenticate);
        }
        return error.McpAuthenticationRequired;
    }
    if (response.head.status == .method_not_allowed) {
        return error.McpNotificationListenerUnsupported;
    }
    if (response.head.status == .not_found and options.session_id != null) {
        return error.McpSessionExpired;
    }
    if (response.head.status != .ok) return error.UnexpectedHttpStatus;
    if (response.head.content_encoding != .identity) {
        return error.UnsupportedContentEncoding;
    }
    const content_type = response.head.content_type orelse
        return error.MissingContentType;
    if (http_transport.parseMediaType(content_type) != .sse) return error.UnsupportedContentType;

    var transfer_buffer: [16 * 1024]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    const result = try readNotificationStream(
        alloc,
        reader,
        options.max_event_bytes,
        sink,
    );
    request.connection.?.closing = true;
    return result;
}

fn readNotificationStream(
    alloc: Allocator,
    reader: *std.Io.Reader,
    max_event_bytes: usize,
    sink: mcp_contract.NotificationSink,
) !NotificationResume {
    var parser = sse.Parser.init(alloc, .full, 0, max_event_bytes, 0);
    defer parser.deinit();
    var events: std.ArrayList(sse.Event) = .empty;
    defer {
        for (events.items) |*event| event.deinit(alloc);
        events.deinit(alloc);
    }
    var last_event_id: ?[]u8 = null;
    errdefer if (last_event_id) |value| mem_utils.free(alloc, value);
    var retry_ms: u32 = 0;

    while (true) {
        const chunk = try http_transport.nextSseChunk(reader) orelse {
            try parser.finish();
            return .{
                .last_event_id = last_event_id,
                .retry_ms = retry_ms,
            };
        };
        try parser.feed(chunk, &events);
        reader.toss(chunk.len);
        for (events.items) |*event| {
            if (event.id) |id| try replaceEventId(alloc, &last_event_id, id);
            if (event.retry_ms) |value| retry_ms = value;
            if (event.data.len > 0) try routeNotification(alloc, event.data, sink);
        }
        for (events.items) |*event| event.deinit(alloc);
        events.clearRetainingCapacity();
    }
}

fn routeNotification(
    alloc: Allocator,
    data: []const u8,
    sink: mcp_contract.NotificationSink,
) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch
        return error.InvalidSseEvent;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSseEvent;
    const jsonrpc = parsed.value.object.get("jsonrpc") orelse
        return error.InvalidSseEvent;
    if (jsonrpc != .string or !std.mem.eql(u8, jsonrpc.string, "2.0")) {
        return error.InvalidSseEvent;
    }
    if (parsed.value.object.contains("id")) return;
    const method = parsed.value.object.get("method") orelse
        return error.InvalidSseEvent;
    if (method != .string) return error.InvalidSseEvent;
    sink.callback(sink.context, parsed.value);
}

fn postCore(alloc: Allocator, options: OperationOptions) !OperationResponse {
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(alloc);
    try appendHeaders(alloc, &headers, options, true);

    const uri = std.Uri.parse(options.url) catch return error.InvalidEndpoint;
    var client: http_proxy.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    var request = try client.request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .omit,
        },
        .extra_headers = headers.items,
    });
    defer request.deinit();
    defer if (options.precommit) |precommit| precommit.release();
    if (options.precommit) |precommit| try precommit.acquire();
    try request.sendBodyComplete(@constCast(options.request_body));
    if (options.committed) |committed| committed.store(true, .release);
    if (options.precommit) |precommit| precommit.release();

    var response = request.receiveHead(&.{}) catch |err| switch (err) {
        error.HttpContentEncodingUnsupported => return error.UnsupportedContentEncoding,
        else => |e| return e,
    };
    if (response.head.status.class() == .redirect) return error.RedirectNotAllowed;
    if (try authenticationRejection(alloc, response.head)) |rejection| {
        return rejection;
    }
    if (options.expected_notification) {
        if (response.head.status != .accepted) return error.UnexpectedHttpStatus;
        return .{ .body = &.{} };
    }
    if (response.head.status == .not_found and options.session_id != null) {
        return error.McpSessionExpired;
    }
    if (response.head.status != .ok) return error.UnexpectedHttpStatus;
    if (response.head.content_encoding != .identity) {
        return error.UnsupportedContentEncoding;
    }

    const session_id = if (options.capture_session)
        if (findHeaderValue(response.head, "mcp-session-id")) |value|
            try mem_utils.dupe(alloc, value)
        else
            null
    else
        null;
    errdefer if (session_id) |value| mem_utils.free(alloc, value);

    const request_id = options.request_id orelse return error.MissingRequestId;
    const content_type = response.head.content_type orelse
        return error.MissingContentType;
    const media_type = http_transport.parseMediaType(content_type) orelse
        return error.UnsupportedContentType;
    if (media_type == .sse) {
        // Legacy POST streams may remain open after this request's final
        // response or fail while routing an interleaved event. Never let
        // Request.deinit drain the long-lived stream on either path.
        request.connection.?.closing = true;
    }
    var transfer_buffer: [16 * 1024]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    const body = switch (media_type) {
        .json => try readJsonResponse(
            alloc,
            reader,
            request_id,
            options.max_response_bytes,
        ),
        .sse => try readSseWithResumption(
            alloc,
            reader,
            options,
            request_id,
        ),
    };
    errdefer mem_utils.free(alloc, body);
    if (options.response_observer) |observer| {
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{
            .parse_numbers = false,
        }) catch return error.McpInvalidJson;
        defer parsed.deinit();
        try observer.callback(observer.context, alloc, parsed.value);
    }
    return .{ .body = body, .session_id = session_id };
}

fn authenticationRejection(
    alloc: Allocator,
    head: http_proxy.Client.Response.Head,
) !?OperationResponse {
    const authenticate = try mcp_auth.collectAuthenticateHeader(alloc, head);
    defer if (authenticate) |value| mem_utils.free(alloc, value);
    if (head.status != .unauthorized and
        (head.status != .forbidden or authenticate == null))
    {
        return null;
    }
    return .{
        .body = &.{},
        .authentication_rejected = true,
        .www_authenticate = if (authenticate) |value|
            try mem_utils.dupe(alloc, value)
        else
            null,
    };
}

fn resumeOnceCore(
    alloc: Allocator,
    options: OperationOptions,
    request_id: u64,
    last_event_id: []const u8,
) !StreamResult {
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(alloc);
    var resume_options = options;
    resume_options.last_event_id = last_event_id;
    try appendHeaders(alloc, &headers, resume_options, false);

    const uri = std.Uri.parse(options.url) catch return error.InvalidEndpoint;
    var client: http_proxy.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    var request = try client.request(.GET, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{ .accept_encoding = .omit },
        .extra_headers = headers.items,
    });
    defer request.deinit();
    try request.sendBodiless();
    var response = request.receiveHead(&.{}) catch |err| switch (err) {
        error.HttpContentEncodingUnsupported => return error.UnsupportedContentEncoding,
        else => |e| return e,
    };
    if (response.head.status.class() == .redirect) return error.RedirectNotAllowed;
    if (try authenticationRejection(alloc, response.head)) |rejection_value| {
        var rejection = rejection_value;
        defer rejection.deinit(alloc);
        if (options.auth_client) |auth_client| {
            try auth_client.rememberAuthChallenge(rejection.www_authenticate);
        }
        return error.McpAuthenticationRequired;
    }
    if (response.head.status == .not_found and options.session_id != null) {
        return error.McpSessionExpired;
    }
    if (response.head.status != .ok) return error.UnexpectedHttpStatus;
    if (response.head.content_encoding != .identity) {
        return error.UnsupportedContentEncoding;
    }
    const content_type = response.head.content_type orelse
        return error.MissingContentType;
    if (http_transport.parseMediaType(content_type) != .sse) return error.UnsupportedContentType;

    // Resumption GET streams may remain open after delivering this request's
    // final response or fail while routing an interleaved event.
    request.connection.?.closing = true;
    var transfer_buffer: [16 * 1024]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    const result = try readSseStream(alloc, reader, options, request_id);
    return result;
}

fn deleteCore(alloc: Allocator, options: OperationOptions) !OperationResponse {
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(alloc);
    try appendHeaders(alloc, &headers, options, false);

    const uri = std.Uri.parse(options.url) catch return error.InvalidEndpoint;
    var client: http_proxy.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();
    var request = try client.request(.DELETE, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{ .accept_encoding = .omit },
        .extra_headers = headers.items,
    });
    defer request.deinit();
    try request.sendBodiless();
    var response = try request.receiveHead(&.{});
    if (response.head.status.class() == .redirect) return error.RedirectNotAllowed;
    switch (response.head.status) {
        .ok, .no_content, .method_not_allowed => {},
        else => return error.UnexpectedHttpStatus,
    }
    return .{ .body = &.{} };
}

fn appendHeaders(
    alloc: Allocator,
    headers: *std.ArrayList(std.http.Header),
    options: OperationOptions,
    accepts_json: bool,
) !void {
    try headers.append(alloc, .{
        .name = "Accept",
        .value = if (accepts_json)
            "application/json, text/event-stream"
        else
            "text/event-stream",
    });
    if (options.version) |version| {
        if (sendsProtocolHeader(version)) {
            try headers.append(alloc, .{
                .name = "MCP-Protocol-Version",
                .value = version.string(),
            });
        }
    }
    if (options.session_id) |session_id| {
        try headers.append(alloc, .{
            .name = "MCP-Session-Id",
            .value = session_id,
        });
    }
    if (options.last_event_id) |last_event_id| {
        try streamable_http.validateHeaderValue(last_event_id);
        try headers.append(alloc, .{
            .name = "Last-Event-ID",
            .value = last_event_id,
        });
    }
    for (options.static_headers) |header| {
        try headers.append(alloc, .{ .name = header.name, .value = header.value });
    }
}

fn readJsonResponse(
    alloc: Allocator,
    reader: *std.Io.Reader,
    request_id: u64,
    max_response_bytes: usize,
) ![]u8 {
    const body = try http_transport.readBoundedBody(alloc, reader, max_response_bytes);
    errdefer mem_utils.free(alloc, body);
    try validateFinalResponse(alloc, body, request_id);
    return body;
}

const StreamResult = union(enum) {
    final: []u8,
    resumable: struct {
        last_event_id: []u8,
        retry_ms: u32,
    },
};

fn readSseWithResumption(
    alloc: Allocator,
    initial_reader: *std.Io.Reader,
    options: OperationOptions,
    request_id: u64,
) ![]u8 {
    var stream = try readSseStream(alloc, initial_reader, options, request_id);
    while (true) switch (stream) {
        .final => |body| return body,
        .resumable => |resume_state| {
            if (resume_state.retry_ms > 0) {
                waitRetryDelay(options.control, resume_state.retry_ms) catch |err| {
                    mem_utils.free(alloc, resume_state.last_event_id);
                    return err;
                };
            }
            const last_event_id = resume_state.last_event_id;
            stream = resumeOnceCore(
                alloc,
                options,
                request_id,
                last_event_id,
            ) catch |err| {
                mem_utils.free(alloc, last_event_id);
                return err;
            };
            mem_utils.free(alloc, last_event_id);
        },
    };
}

fn readSseStream(
    alloc: Allocator,
    reader: *std.Io.Reader,
    options: OperationOptions,
    request_id: u64,
) !StreamResult {
    var parser = sse.Parser.init(
        alloc,
        .full,
        options.max_response_bytes,
        options.max_event_bytes,
        max_sse_events,
    );
    defer parser.deinit();
    var events: std.ArrayList(sse.Event) = .empty;
    defer {
        for (events.items) |*event| event.deinit(alloc);
        events.deinit(alloc);
    }
    var last_event_id: ?[]u8 = null;
    defer if (last_event_id) |value| mem_utils.free(alloc, value);
    var retry_ms: u32 = 0;
    var saw_polling_priming = false;

    while (true) {
        const chunk = try http_transport.nextSseChunk(reader) orelse {
            try parser.finish();
            const version = options.version orelse
                return error.MissingLegacyVersion;
            if (closeIsResumable(
                version,
                last_event_id,
                saw_polling_priming,
            )) {
                const owned_id = try alloc.dupe(
                    u8,
                    last_event_id orelse "",
                );
                return .{ .resumable = .{
                    .last_event_id = owned_id,
                    .retry_ms = retry_ms,
                } };
            }
            return error.MissingFinalResponse;
        };
        try parser.feed(chunk, &events);
        reader.toss(chunk.len);
        for (events.items) |*event| {
            if (event.id) |id| {
                try replaceEventId(alloc, &last_event_id, id);
                if (id.len == 0 and event.data.len == 0) {
                    saw_polling_priming = true;
                }
            }
            if (event.retry_ms) |value| retry_ms = value;
            switch (try classifyEvent(
                alloc,
                event.data,
                request_id,
                options.progress,
            )) {
                .notification => if (options.notifications) |sink| {
                    try routeNotification(alloc, event.data, sink);
                },
                .progress, .empty => {},
                .server_request => {
                    const sink = options.server_requests orelse return error.UnsupportedServerRequest;
                    if (sink.prepare_callback) |prepare| {
                        try prepare(sink.context, alloc, event.data);
                    }
                    try sink.callback(sink.context, alloc, event.data);
                },
                .final => {
                    try validateFinalResponse(alloc, event.data, request_id);
                    return .{ .final = try mem_utils.dupe(alloc, event.data) };
                },
            }
        }
        for (events.items) |*event| event.deinit(alloc);
        events.clearRetainingCapacity();
    }
}

fn replaceEventId(
    alloc: Allocator,
    target: *?[]u8,
    value: []const u8,
) !void {
    const replacement = try mem_utils.dupe(alloc, value);
    if (target.*) |old| mem_utils.free(alloc, old);
    target.* = replacement;
}

fn closeIsResumable(
    version: Version,
    last_event_id: ?[]const u8,
    saw_polling_priming: bool,
) bool {
    if (last_event_id) |value| {
        if (value.len > 0) return true;
    }
    return allowsPollingClose(version) and saw_polling_priming;
}

const EventOutcome = enum { empty, notification, progress, server_request, final };

fn classifyEvent(
    alloc: Allocator,
    data: []const u8,
    request_id: u64,
    progress_sink: ?mcp_contract.ProgressSink,
) !EventOutcome {
    if (data.len == 0) return .empty;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch
        return error.InvalidSseEvent;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSseEvent;
    const jsonrpc = parsed.value.object.get("jsonrpc") orelse
        return error.InvalidSseEvent;
    if (jsonrpc != .string or !std.mem.eql(u8, jsonrpc.string, "2.0")) {
        return error.InvalidSseEvent;
    }

    if (parsed.value.object.get("id")) |id_value| {
        if (parsed.value.object.get("method")) |method| {
            if (method != .string or method.string.len == 0) return error.InvalidSseEvent;
            return .server_request;
        }
        if (id_value != .integer or id_value.integer < 0 or
            @as(u64, @intCast(id_value.integer)) != request_id)
        {
            return error.MismatchedResponseId;
        }
        if (parsed.value.object.contains("result") or
            parsed.value.object.contains("error"))
        {
            return .final;
        }
        return error.UnsupportedServerRequest;
    }

    const method = parsed.value.object.get("method") orelse
        return error.InvalidSseEvent;
    if (method != .string) return error.InvalidSseEvent;
    if (!std.mem.eql(u8, method.string, "notifications/progress")) {
        return .notification;
    }
    const params = parsed.value.object.get("params") orelse return .notification;
    if (params != .object) return .notification;
    const token = params.object.get("progressToken") orelse return .notification;
    if (token != .integer or token.integer < 0 or
        @as(u64, @intCast(token.integer)) != request_id)
    {
        return .notification;
    }
    if (!http_transport.deliverProgress(params.object, progress_sink)) return .notification;
    return .progress;
}

fn validateFinalResponse(
    alloc: Allocator,
    body: []const u8,
    request_id: u64,
) !void {
    streamable_http.checkFinalResponse(alloc, body, request_id, false) catch |err| return switch (err) {
        error.InvalidEnvelope => error.McpInvalidJson,
        error.MismatchedResponseId => error.MismatchedResponseId,
    };
}

fn findHeaderValue(
    head: http_proxy.Client.Response.Head,
    name: []const u8,
) ?[]const u8 {
    var iterator = head.iterateHeaders();
    while (iterator.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) {
            return std.mem.trim(u8, header.value, " \t\r\n");
        }
    }
    return null;
}

fn waitForControlDeadline(control: Control) anyerror!void {
    if (control.deadline_gate == null) return operation_control.waitForDeadline(control.deadline);
    while (!controlExpired(control)) {
        try io_mod.getIo().sleep(.fromMilliseconds(5), .awake);
    }
}

fn controlExpired(control: Control) bool {
    const gate = control.deadline_gate orelse {
        return operation_control.deadlineExpired(io_mod.getIo(), control.deadline);
    };
    return gate.expired(operation_control.awakeMillis(io_mod.getIo()));
}

fn controlDeadline(control: Control) std.Io.Clock.Timestamp {
    const gate = control.deadline_gate orelse return control.deadline;
    return .{
        .clock = .awake,
        .raw = std.Io.Timestamp.fromNanoseconds(
            @as(i96, gate.currentDeadlineMs()) * std.time.ns_per_ms,
        ),
    };
}

test "legacy Streamable HTTP polling close is scoped to 2025-11-25" {
    inline for ([_]Version{
        .v2025_11_25,
        .v2025_06_18,
        .v2025_03_26,
    }) |version| {
        try std.testing.expect(closeIsResumable(version, "event-1", false));
    }
    try std.testing.expect(closeIsResumable(.v2025_11_25, "", true));
    try std.testing.expect(!closeIsResumable(.v2025_06_18, "", true));
    try std.testing.expect(!closeIsResumable(.v2025_03_26, "", true));
    try std.testing.expect(!closeIsResumable(.v2025_11_25, null, false));
}

test "legacy Streamable HTTP initialization selects only committed versions" {
    try std.testing.expectEqual(
        Version.v2025_06_18,
        try initializedVersion(
            std.testing.allocator,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-06-18\"}}",
        ),
    );
    try std.testing.expectError(
        error.McpUnsupportedProtocolVersion,
        initializedVersion(
            std.testing.allocator,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2024-11-05\"}}",
        ),
    );
}

test "legacy Streamable HTTP validates protocol session IDs" {
    try validateSessionId("session-123");
    try std.testing.expectError(error.InvalidMcpSessionId, validateSessionId(""));
    try std.testing.expectError(
        error.InvalidMcpSessionId,
        validateSessionId("contains space"),
    );
    try std.testing.expectError(
        error.InvalidMcpSessionId,
        validateSessionId("contains\nnewline"),
    );
}

test "legacy Streamable HTTP preserves initialize authentication challenge" {
    const alloc = std.testing.allocator;
    var challenge: ?[]u8 = null;
    defer if (challenge) |value| alloc.free(value);
    var response = OperationResponse{
        .body = &.{},
        .authentication_rejected = true,
        .www_authenticate = try alloc.dupe(
            u8,
            "Bearer scope=\"tools.call\"",
        ),
    };
    defer response.deinit(alloc);

    try std.testing.expectError(
        error.McpAuthenticationRequired,
        transferInitializeAuthChallenge(&challenge, &response),
    );
    try std.testing.expectEqualStrings(
        "Bearer scope=\"tools.call\"",
        challenge.?,
    );
    try std.testing.expect(response.www_authenticate == null);
}

test "legacy Streamable HTTP classifies final progress and server requests" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(
        EventOutcome.final,
        try classifyEvent(
            alloc,
            "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{}}",
            7,
            null,
        ),
    );
    try std.testing.expectEqual(
        EventOutcome.notification,
        try classifyEvent(
            alloc,
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{}}",
            7,
            null,
        ),
    );
    try std.testing.expectEqual(
        EventOutcome.server_request,
        try classifyEvent(
            alloc,
            "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"roots/list\",\"params\":{}}",
            7,
            null,
        ),
    );
}

test "legacy Streamable HTTP maps final response envelope failures" {
    const alloc = std.testing.allocator;
    try validateFinalResponse(alloc, "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{}}", 7);
    const cases = [_]struct { body: []const u8, expected: anyerror }{
        .{ .body = "not json", .expected = error.McpInvalidJson },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":7}", .expected = error.McpInvalidJson },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"error\":{}}", .expected = error.McpInvalidJson },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":-1,\"result\":{}}", .expected = error.MismatchedResponseId },
        // Only modern discovery tolerates a null id on an error reply.
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{}}", .expected = error.MismatchedResponseId },
    };
    for (cases) |case| {
        errdefer std.debug.print("body={s}\n", .{case.body});
        try std.testing.expectError(case.expected, validateFinalResponse(alloc, case.body, 7));
    }
}

test "legacy Streamable HTTP rejects unsafe resumption header values" {
    const alloc = std.testing.allocator;
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(alloc);
    try std.testing.expectError(
        error.InvalidHeaderValue,
        appendHeaders(alloc, &headers, .{
            .method = .GET,
            .url = "",
            .static_headers = &.{},
            .last_event_id = "unsafe\x01id",
            .max_response_bytes = 1,
            .max_event_bytes = 1,
            .control = undefined,
        }, false),
    );
}

fn testClientWithSession(alloc: Allocator, session_id: []const u8) !*Client {
    const client = try alloc.create(Client);
    errdefer alloc.destroy(client);
    client.* = .{
        .owner_allocator = alloc,
        .url = "http://127.0.0.1:1/mcp",
        .static_headers = &.{},
        .version = .v2025_03_26,
        .session_id = try mem_utils.dupe(alloc, session_id),
    };
    return client;
}

test "retiring an expired session rejects new leases while preserving in-flight session IDs" {
    const alloc = std.testing.allocator;
    const client = try testClientWithSession(alloc, "session-abc");
    try std.testing.expect(client.shouldTerminateSession());
    try std.testing.expect(client.acquireUse());
    const in_flight = client.session_id.?;

    client.retireExpiredSession();

    try std.testing.expect(!client.acquireUse());
    try std.testing.expect(!client.shouldTerminateSession());
    try std.testing.expectEqualStrings("session-abc", client.session_id.?);
    try std.testing.expectEqualStrings("session-abc", in_flight);

    client.releaseUse();
    client.deinit();
}

/// Holds a use lease until teardown has entered its drain, then checks the
/// session ID while the lease still prevents the client from being freed.
const LeaseProbe = struct {
    client: *Client,
    released: *std.atomic.Value(bool),
    id_stayed_valid: *std.atomic.Value(bool),

    fn run(self: LeaseProbe) void {
        const io = io_mod.getIo();
        self.client.lifecycle_mutex.lockUncancelable(io);
        while (!self.client.retiring) {
            self.client.lifecycle_cond.waitUncancelable(io, &self.client.lifecycle_mutex);
        }
        const valid = if (self.client.session_id) |id|
            std.mem.eql(u8, id, "session-drain")
        else
            false;
        self.id_stayed_valid.store(valid, .release);
        self.released.store(true, .release);
        self.client.lifecycle_mutex.unlock(io);
        self.client.releaseUse();
    }
};

test "deinit waits for an in-flight lease before it frees the session id" {
    const alloc = std.testing.allocator;
    const client = try testClientWithSession(alloc, "session-drain");

    var released: std.atomic.Value(bool) = .init(false);
    var id_stayed_valid: std.atomic.Value(bool) = .init(true);

    try std.testing.expect(client.acquireUse());
    const probe = try std.Thread.spawn(.{}, LeaseProbe.run, .{LeaseProbe{
        .client = client,
        .released = &released,
        .id_stayed_valid = &id_stayed_valid,
    }});
    defer probe.join();

    client.retireExpiredSession();
    client.deinit();

    // deinit must not have returned until the probe gave the lease back, and
    // the id it was reading must have stayed valid for that whole window.
    try std.testing.expect(released.load(.acquire));
    try std.testing.expect(id_stayed_valid.load(.acquire));
}

fn listenerHasPendingConnection(listener: *const std.Io.net.Server) !bool {
    var fds = [_]std.posix.pollfd{.{
        .fd = listener.socket.handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    return try std.posix.poll(&fds, 0) > 0;
}

test "process-exit teardown skips the session DELETE that discard teardown sends" {
    try test_tier.requireSlow();
    const os_tag = @import("builtin").os.tag;
    if (os_tag == .windows or os_tag == .wasi) {
        return test_tier.skip(.platform_unsupported, "session teardown probe requires POSIX poll");
    }
    const alloc = std.testing.allocator;
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer listener.deinit(std.testing.io);
    const url = try std.fmt.allocPrint(
        alloc,
        "http://127.0.0.1:{d}/mcp",
        .{listener.socket.address.getPort()},
    );
    defer alloc.free(url);

    const exiting = try testClientWithSession(alloc, "session-exit");
    exiting.url = url;
    exiting.deinitWithoutSessionTermination();
    try std.testing.expect(!try listenerHasPendingConnection(&listener));

    // Nothing accepts, so this DELETE connects and then waits out its bound.
    const discarded = try testClientWithSession(alloc, "session-discard");
    discarded.url = url;
    discarded.deinit();
    try std.testing.expect(try listenerHasPendingConnection(&listener));
}
