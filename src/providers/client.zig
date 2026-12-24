const std = @import("std");
const http_proxy = @import("http_proxy");
const build_options = @import("build_options");
const agent_stream_provider = @import("../core/agent/stream_provider.zig");
const telemetry = @import("../core/telemetry/telemetry.zig");
const io_mod = @import("../core/shared/io.zig");
const mem_utils = @import("../core/shared/mem_utils.zig");
const types = @import("../core/shared/types.zig");
const atomic_value = @import("../core/mcp/atomic_value.zig");
const json_comparison = @import("../core/shared/json_comparison.zig");
const sse = @import("sse.zig");

pub fn isRetryableGatewayError(err: anyerror) bool {
    return err == error.HttpConnectionClosing or
        err == error.ConnectionResetByPeer or
        err == error.ConnectionTimedOut;
}

pub fn networkFailureEvidence(
    err: anyerror,
    delivery: DeliveryCertainty.State,
) ?agent_stream_provider.NetworkFailureEvidence {
    const cause: agent_stream_provider.NetworkFailureCause = if (err == error.SystemResumed)
        .system_resumed
    else if (err == error.StreamStalled)
        .stream_stalled
    else if (isConnectivityFailure(err))
        .connectivity_lost
    else if (isRetryableAgentNetworkError(err))
        .transport_interrupted
    else
        return null;
    return .{ .cause = cause, .delivery = delivery };
}

/// Errors that prove the network path itself is down: nothing reached a
/// server, so no request was sent and no generation exists. Distinct from
/// connected-but-failed errors (reset mid-stream, closed connection), which
/// carry delivery ambiguity and belong to the retry class.
pub fn isConnectivityFailure(err: anyerror) bool {
    return err == error.UnknownHostName or
        err == error.NameServerFailure or
        err == error.NoAddressReturned or
        err == error.DetectingNetworkConfigurationFailed or
        err == error.AddressUnavailable or
        err == error.ConnectionRefused or
        err == error.ConnectionTimedOut or
        err == error.HostUnreachable or
        err == error.NetworkUnreachable or
        err == error.NetworkDown;
}

fn isRetryableAgentNetworkError(err: anyerror) bool {
    return err == error.ConnectionSetupTimedOut or
        err == error.UnknownHostName or
        err == error.NameServerFailure or
        err == error.NoAddressReturned or
        err == error.DetectingNetworkConfigurationFailed or
        err == error.AddressUnavailable or
        err == error.ConnectionPending or
        err == error.ConnectionRefused or
        err == error.HostUnreachable or
        err == error.NetworkUnreachable or
        err == error.NetworkDown or
        err == error.SocketUnconnected or
        err == error.TlsConnectionTruncated or
        err == error.Timeout or
        err == error.ResponseHeadTimeout or
        err == error.WouldBlock or
        err == error.WriteFailed or
        err == error.ReadFailed or
        isRetryableGatewayError(err);
}

test "native network failure evidence covers setup send read and resume failures" {
    const Cases = struct {
        err: anyerror,
        cause: agent_stream_provider.NetworkFailureCause = .transport_interrupted,
    };
    const cases = [_]Cases{
        .{ .err = error.ConnectionSetupTimedOut },
        .{ .err = error.UnknownHostName, .cause = .connectivity_lost },
        .{ .err = error.NameServerFailure, .cause = .connectivity_lost },
        .{ .err = error.NoAddressReturned, .cause = .connectivity_lost },
        .{ .err = error.DetectingNetworkConfigurationFailed, .cause = .connectivity_lost },
        .{ .err = error.AddressUnavailable, .cause = .connectivity_lost },
        .{ .err = error.ConnectionPending },
        .{ .err = error.ConnectionRefused, .cause = .connectivity_lost },
        .{ .err = error.ConnectionResetByPeer },
        .{ .err = error.ConnectionTimedOut, .cause = .connectivity_lost },
        .{ .err = error.HostUnreachable, .cause = .connectivity_lost },
        .{ .err = error.NetworkUnreachable, .cause = .connectivity_lost },
        .{ .err = error.NetworkDown, .cause = .connectivity_lost },
        .{ .err = error.SocketUnconnected },
        .{ .err = error.TlsConnectionTruncated },
        .{ .err = error.Timeout },
        .{ .err = error.ResponseHeadTimeout },
        .{ .err = error.WouldBlock },
        .{ .err = error.HttpConnectionClosing },
        .{ .err = error.WriteFailed },
        .{ .err = error.ReadFailed },
        .{ .err = error.StreamStalled, .cause = .stream_stalled },
        .{ .err = error.SystemResumed, .cause = .system_resumed },
    };

    for (cases) |case| {
        const evidence = networkFailureEvidence(
            case.err,
            .possibly_sent,
        ) orelse return error.TestExpectedNetworkFailureEvidence;
        try std.testing.expectEqual(case.cause, evidence.cause);
        try std.testing.expectEqual(
            DeliveryCertainty.State.possibly_sent,
            evidence.delivery,
        );
    }

    const pre_send = networkFailureEvidence(
        error.ConnectionRefused,
        .definitely_unsent,
    ).?;
    try std.testing.expectEqual(
        DeliveryCertainty.State.definitely_unsent,
        pre_send.delivery,
    );
}

test "native network failure evidence excludes opaque and configuration failures" {
    const excluded = [_]anyerror{
        error.JsHostStreamFailed,
        error.OutOfMemory,
        error.AccessDenied,
        error.UnsupportedUriScheme,
        error.TlsInitializationFailed,
        error.ProtocolUnsupportedBySystem,
        error.ResolvConfParseFailed,
        error.InvalidDnsARecord,
    };

    for (excluded) |err| {
        try std.testing.expectEqual(
            @as(?agent_stream_provider.NetworkFailureEvidence, null),
            networkFailureEvidence(err, .definitely_unsent),
        );
    }
}

pub const StreamCallback = agent_stream_provider.StreamCallback;
pub const ToolStartCallback = agent_stream_provider.ToolStartCallback;

/// Adapts reducer callbacks onto an agent `EventSink` passed as the callback context.
pub const EventSinkBridge = struct {
    fn sink(raw: *anyopaque) *agent_stream_provider.EventSink {
        return @ptrCast(@alignCast(raw));
    }

    pub fn content(raw: *anyopaque, chunk: []const u8) !void {
        try sink(raw).emit(.{ .content_delta = chunk });
    }

    pub fn reasoning(raw: *anyopaque, chunk: []const u8) !void {
        try sink(raw).emit(.{ .reasoning_delta = chunk });
    }

    pub fn toolInput(raw: *anyopaque, chunk: []const u8) !void {
        try sink(raw).emit(.{ .tool_input_delta = chunk });
    }

    pub fn toolStart(raw: *anyopaque, id: []const u8, name: []const u8, label: ?[]const u8, arguments_json: ?[]const u8) !void {
        try sink(raw).emit(.{ .tool_started = .{ .id = id, .name = name, .label = label, .arguments_json = arguments_json } });
    }
};

const provider_failure_detail_max_bytes: usize = 600;
const max_sse_event_line_bytes: usize = 32 * 1024 * 1024;
/// Identifies reirin on every AI Gateway request; the zig std.http default
/// (`zig/<version> (std.http)`) is never sent to the gateway.
pub const user_agent = "reirin/" ++ build_options.version;
var resolved_model_trace_emitted = std.atomic.Value(bool).init(false);

pub const StreamResult = struct {
    status: std.http.Status,
    completion: types.ModelCompletion = .{},
    err_body: ?[]u8 = null,
    retry_after_seconds: ?u64 = null,

    /// Frees all owned response buffers allocated for this stream result.
    pub fn deinit(self: *StreamResult, alloc: std.mem.Allocator) void {
        if (self.err_body) |body| mem_utils.free(alloc, body);
        deinitGatewayCompletion(alloc, &self.completion);
        const status = self.status;
        self.* = .{ .status = status };
    }
};

/// Monotonic request-delivery evidence. It becomes possibly sent before the
/// first body write so any later transport failure is treated as potentially billed.
pub const DeliveryCertainty = agent_stream_provider.DeliveryCertainty;

/// Post-head idle watchdog for agent-owned model streams. A response whose
/// head arrived and then produces no body bytes for `limit_ms` is treated as
/// dead. Thinking models can legitimately stay silent for minutes before
/// their first SSE event, so the bound is generous; head silence keeps its
/// own shorter transport bound. Written by the body reader, read by the
/// cancel watcher thread; wasm32-safe via the portable atomic wrapper.
pub const StreamIdleWatch = struct {
    limit_ms: i64,
    /// Last body progress on the awake clock in ms; 0 while unarmed.
    last_progress_ms: atomic_value.Value(i64) = .init(0),
    stalled: std.atomic.Value(bool) = .init(false),

    pub fn init(limit_ms: i64) StreamIdleWatch {
        return .{ .limit_ms = limit_ms };
    }

    pub fn markProgress(self: *StreamIdleWatch) void {
        self.last_progress_ms.store(awakeMillis(), .seq_cst);
    }

    fn expired(self: *const StreamIdleWatch, now_ms: i64) bool {
        const last = self.last_progress_ms.load(.seq_cst);
        return last != 0 and now_ms - last >= self.limit_ms;
    }

    /// True once the watcher ended the exchange for idleness.
    pub fn didStall(self: *const StreamIdleWatch) bool {
        return self.stalled.load(.seq_cst);
    }
};

fn awakeMillis() i64 {
    const now_ns = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake).raw.toNanoseconds();
    return @intCast(@divFloor(now_ns, std.time.ns_per_ms));
}

/// Body reader that records progress on a `StreamIdleWatch` whenever the
/// underlying response yields bytes. Data streams straight from the response
/// reader into this reader's buffer; nothing is copied twice.
pub const ProgressReader = struct {
    inner: *std.Io.Reader,
    watch: *StreamIdleWatch,
    interface: std.Io.Reader,

    pub fn init(inner: *std.Io.Reader, watch: *StreamIdleWatch, buffer: []u8) ProgressReader {
        return .{
            .inner = inner,
            .watch = watch,
            .interface = .{
                .vtable = &.{ .stream = stream },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *ProgressReader = @fieldParentPtr("interface", r);
        const n = try self.inner.stream(w, limit);
        if (n > 0) self.watch.markProgress();
        return n;
    }
};

test "stream idle watch fires at the bound and not before" {
    var watch = StreamIdleWatch.init(600_000);
    // Unarmed (no head yet) never expires.
    try std.testing.expect(!watch.expired(std.math.maxInt(i64) / 2));
    watch.last_progress_ms.store(1_000, .seq_cst);
    try std.testing.expect(!watch.expired(1_000 + 599_999));
    try std.testing.expect(watch.expired(1_000 + 600_000));
}

pub fn runBoundedHttpOperation(
    comptime Result: type,
    alloc: std.mem.Allocator,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    operation: anytype,
    comptime quiet: bool,
) !Result {
    if (cancel_flag.load(.seq_cst)) {
        telemetry.log(if (quiet) .debug else .info, "stream", .{}, "bounded termination cause=cancellation phase=admission", .{});
        return error.Cancelled;
    }
    std.debug.assert(deadline.clock == .awake);

    const zio = io_mod.getIo();
    const now = std.Io.Clock.Timestamp.now(zio, .awake);
    if (!std.Io.Clock.Timestamp.compare(now, .lt, deadline)) {
        telemetry.log(if (quiet) .debug else .err, "stream", .{}, "bounded termination cause=deadline phase=admission", .{});
        return error.Timeout;
    }

    const Event = union(enum) {
        request: anyerror!Result,
        cancelled: anyerror!void,
        deadline: anyerror!void,
    };
    const Operation = @TypeOf(operation);
    const Runner = struct {
        fn run(value: Operation) anyerror!Result {
            return value.run();
        }
    };
    const Cleanup = struct {
        fn drain(result_alloc: std.mem.Allocator, select: *std.Io.Select(Event)) void {
            while (select.cancel()) |item| switch (item) {
                .request => |request_result| {
                    var late_result = request_result catch continue;
                    late_result.deinit(result_alloc);
                },
                .cancelled, .deadline => {},
            };
        }
    };

    var select_buffer: [3]Event = undefined;
    var select: std.Io.Select(Event) = .init(zio, &select_buffer);
    io_mod.selectConcurrent(&select, .cancelled, waitForBoundedCancellation, .{cancel_flag}) catch |err| {
        return err;
    };
    io_mod.selectConcurrent(&select, .deadline, waitForBoundedDeadline, .{deadline}) catch |err| {
        select.cancelDiscard();
        return err;
    };
    io_mod.selectConcurrent(&select, .request, Runner.run, .{operation}) catch |err| {
        select.cancelDiscard();
        return err;
    };

    const event = select.await() catch |err| {
        Cleanup.drain(alloc, &select);
        return err;
    };
    switch (event) {
        .request => |request_result| {
            Cleanup.drain(alloc, &select);
            if (cancel_flag.load(.seq_cst)) {
                telemetry.log(if (quiet) .debug else .info, "stream", .{}, "bounded termination cause=cancellation phase=request_result", .{});
                var owned_result = request_result catch return error.Cancelled;
                owned_result.deinit(alloc);
                return error.Cancelled;
            }
            return request_result;
        },
        .cancelled => |cancel_result| {
            cancel_result catch |err| {
                Cleanup.drain(alloc, &select);
                return err;
            };
            Cleanup.drain(alloc, &select);
            telemetry.log(if (quiet) .debug else .info, "stream", .{}, "bounded termination cause=cancellation phase=control", .{});
            return error.Cancelled;
        },
        .deadline => |deadline_result| {
            deadline_result catch |err| {
                Cleanup.drain(alloc, &select);
                return err;
            };
            Cleanup.drain(alloc, &select);
            if (cancel_flag.load(.seq_cst)) {
                telemetry.log(if (quiet) .debug else .info, "stream", .{}, "bounded termination cause=cancellation phase=deadline_cleanup", .{});
                return error.Cancelled;
            }
            telemetry.log(if (quiet) .debug else .err, "stream", .{}, "bounded termination cause=deadline phase=control", .{});
            return error.Timeout;
        },
    }
}

fn waitForBoundedCancellation(cancel_flag: *std.atomic.Value(bool)) anyerror!void {
    while (!cancel_flag.load(.seq_cst)) {
        try io_mod.getIo().sleep(.fromMilliseconds(5), .awake);
    }
}

fn waitForBoundedDeadline(deadline: std.Io.Clock.Timestamp) anyerror!void {
    try deadline.wait(io_mod.getIo());
}

const GatewayCancelWatcher = struct {
    fn run(
        done: *std.atomic.Value(bool),
        triggered: *std.atomic.Value(bool),
        cancel_flag: *std.atomic.Value(bool),
        deadline: ?std.Io.Clock.Timestamp,
        idle: ?*StreamIdleWatch,
        stream: std.Io.net.Stream,
    ) void {
        while (!done.load(.seq_cst)) {
            // Cancellation is checked first so it always wins over a
            // simultaneous deadline or idle expiry.
            if (cancel_flag.load(.seq_cst)) {
                triggered.store(true, .seq_cst);
                stream.shutdown(io_mod.getIo(), .both) catch {};
                return;
            }
            if (deadline) |limit| {
                const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
                if (!std.Io.Clock.Timestamp.compare(now, .lt, limit)) {
                    triggered.store(true, .seq_cst);
                    stream.shutdown(io_mod.getIo(), .both) catch {};
                    return;
                }
            }
            if (idle) |watch| if (watch.expired(awakeMillis())) {
                watch.stalled.store(true, .seq_cst);
                triggered.store(true, .seq_cst);
                stream.shutdown(io_mod.getIo(), .both) catch {};
                return;
            };
            io_mod.sleep(10 * std.time.ns_per_ms) catch |err| {
                telemetry.log(.err, "stream", .{}, "cancel watcher sleep failed err={s}", .{@errorName(err)});
                cancel_flag.store(true, .seq_cst);
                triggered.store(true, .seq_cst);
                stream.shutdown(io_mod.getIo(), .both) catch {};
                return;
            };
        }
    }
};

/// One shared concrete opener result so every backend reuses the same
/// bounded-operation instantiation instead of specializing per file.
pub const OpenedPost = struct {
    request: ?http_proxy.Client.Request,

    pub fn deinit(self: *OpenedPost, _: std.mem.Allocator) void {
        if (self.request) |*request| request.deinit();
        self.request = null;
    }

    pub fn take(self: *OpenedPost) http_proxy.Client.Request {
        const request = self.request.?;
        self.request = null;
        return request;
    }
};

pub const PostOperation = struct {
    client: *http_proxy.Client,
    uri: std.Uri,
    authorization: ?[]const u8,
    extra_headers: []const std.http.Header = &.{},
    keep_alive: bool = true,
    reuse_connection: bool = true,
    last_tls_error: ?[]const u8 = null,

    pub fn run(self: *PostOperation) !OpenedPost {
        self.last_tls_error = null;
        var headers: http_proxy.Client.Request.Headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .omit,
            .user_agent = .{ .override = user_agent },
        };
        if (self.authorization) |value| headers.authorization = .{ .override = value };
        return .{ .request = try self.client.request(.POST, self.uri, .{
            .headers = headers,
            .extra_headers = self.extra_headers,
            .keep_alive = self.keep_alive,
            .reuse_connection = self.reuse_connection,
            .redirect_behavior = .unhandled,
            .tls_error = &self.last_tls_error,
        }) };
    }
};

pub fn openBoundedPost(
    alloc: std.mem.Allocator,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
    operation: *PostOperation,
) !OpenedPost {
    return runBoundedHttpOperation(OpenedPost, alloc, cancel_flag, deadline, operation, false);
}

/// Shuts the connection down on cancellation, on an optional absolute
/// deadline, or when an optional `idle` watch expires.
pub const CancelWatch = struct {
    done: std.atomic.Value(bool) = .init(false),
    triggered: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    idle: ?*StreamIdleWatch = null,

    pub fn start(self: *CancelWatch, cancel: *std.atomic.Value(bool), deadline: ?std.Io.Clock.Timestamp, connection: std.Io.net.Stream) !void {
        self.done.store(false, .seq_cst);
        self.triggered.store(false, .seq_cst);
        self.thread = try io_mod.spawnThread(.{}, GatewayCancelWatcher.run, .{ &self.done, &self.triggered, cancel, deadline, self.idle, connection });
    }

    pub fn stop(self: *CancelWatch) void {
        self.done.store(true, .seq_cst);
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    pub fn didTrigger(self: *const CancelWatch) bool {
        return self.triggered.load(.seq_cst);
    }
};

fn traceResolvedModelOnce(requested_model: []const u8, source: []const u8, resolved_model: []const u8, trace_ctx: telemetry.Context) void {
    if (resolved_model_trace_emitted.swap(true, .acq_rel)) return;

    telemetry.event(
        .info,
        "gateway",
        "resolved_model",
        trace_ctx,
        "requested_model={s} source={s} resolved_model={s}",
        .{ requested_model, source, resolved_model },
    );
}

const StreamedToolInputState = enum {
    open,
    ended,
    finalized,
};

const GatewayReplayBuilder = struct {
    const max_bytes = types.ProviderReplay.max_bytes;
    const Kind = enum { text, reasoning, tool_call };
    const Part = struct {
        kind: Kind,
        id: []u8,
        text: std.ArrayList(u8) = .empty,
        offset: usize = 0,
        length: usize = 0,
        metadata: ?[]u8 = null,
        has_provider_metadata: bool = false,
        ended: bool = false,

        fn deinit(self: *Part, alloc: std.mem.Allocator) void {
            mem_utils.free(alloc, self.id);
            self.text.deinit(alloc);
            if (self.metadata) |value| mem_utils.free(alloc, value);
        }
    };

    alloc: std.mem.Allocator,
    parts: std.ArrayList(Part) = .empty,
    retained_bytes: usize = 0,
    needed: bool = false,

    fn deinit(self: *GatewayReplayBuilder) void {
        for (self.parts.items) |*part| part.deinit(self.alloc);
        self.parts.deinit(self.alloc);
    }

    fn reserve(self: *GatewayReplayBuilder, bytes: usize) !void {
        if (bytes > max_bytes - self.retained_bytes) return error.ProviderStateTooLarge;
        self.retained_bytes += bytes;
    }

    fn findPart(parts: []const Part, kind: Kind, id: []const u8, starts_segment: bool) ?usize {
        for (0..parts.len) |offset| {
            const index = if (kind == .tool_call) offset else parts.len - 1 - offset;
            const part = parts[index];
            if (part.kind != kind or !std.mem.eql(u8, part.id, id)) continue;
            // Provider continuations can restart a text or reasoning ID within one response.
            if (kind != .tool_call and starts_segment and part.ended) return null;
            return index;
        }
        return null;
    }

    fn observe(self: *GatewayReplayBuilder, root: std.json.Value, content_offset: usize) !void {
        const event = root.object.get("type").?.string;
        const kind: Kind = if (std.mem.startsWith(u8, event, "reasoning-"))
            .reasoning
        else if (std.mem.startsWith(u8, event, "text-"))
            .text
        else if (std.mem.startsWith(u8, event, "tool-input-") or std.mem.eql(u8, event, "tool-call"))
            .tool_call
        else
            return;
        if (kind == .reasoning and !std.mem.eql(u8, event, "reasoning-start") and
            !std.mem.eql(u8, event, "reasoning-delta") and !std.mem.eql(u8, event, "reasoning-end")) return;
        const id_value = root.object.get(if (std.mem.eql(u8, event, "tool-call")) "toolCallId" else "id");
        const id: []const u8 = if (id_value) |value| if (value == .string) value.string else "" else "";
        // Canonical admission owns rejection of malformed tool identities.
        if (kind == .tool_call and types.ConversationIdentity.invalidReason(id) != null) return;
        if (id.len > types.ConversationIdentity.max_bytes) return error.ProviderStateTooLarge;
        var index = findPart(self.parts.items, kind, id, std.mem.eql(u8, event, "text-start") or
            std.mem.eql(u8, event, "reasoning-start"));
        if (index == null) {
            try self.reserve(@sizeOf(Part) + id.len);
            const owned_id = try mem_utils.dupe(self.alloc, id);
            errdefer mem_utils.free(self.alloc, owned_id);
            try self.parts.append(self.alloc, .{ .kind = kind, .id = owned_id, .offset = content_offset });
            index = self.parts.items.len - 1;
        }
        const part = &self.parts.items[index.?];
        if (kind == .reasoning) self.needed = true;
        if (std.mem.endsWith(u8, event, "-delta") and kind != .tool_call) {
            const delta = root.object.get("delta") orelse return;
            if (delta != .string) return error.InvalidProviderState;
            if (part.ended) return error.InvalidProviderState;
            if (kind == .reasoning) {
                try self.reserve(delta.string.len);
                try part.text.appendSlice(self.alloc, delta.string);
            } else {
                const end = std.math.add(usize, part.offset, part.length) catch return error.ProviderStateTooLarge;
                if (content_offset != end) return error.InvalidProviderState;
                part.length = std.math.add(usize, part.length, delta.string.len) catch return error.ProviderStateTooLarge;
            }
        }
        if (std.mem.endsWith(u8, event, "-end") or std.mem.eql(u8, event, "tool-call")) part.ended = true;
        if (root.object.get("providerMetadata")) |metadata| {
            if (metadata != .object) return error.InvalidProviderState;
            for (metadata.object.values()) |options| if (options != .object) return error.InvalidProviderState;
            for (metadata.object.keys()) |key| {
                if (!std.mem.eql(u8, key, "gateway")) {
                    self.needed = true;
                    part.has_provider_metadata = true;
                }
            }
            if (part.has_provider_metadata and id.len == 0) return error.InvalidProviderState;
            const merged = try mergeReplayMetadata(self.alloc, part.metadata, metadata);
            errdefer mem_utils.free(self.alloc, merged);
            const previous_len = if (part.metadata) |previous| previous.len else 0;
            if (merged.len > previous_len) try self.reserve(merged.len - previous_len);
            if (merged.len < previous_len) self.retained_bytes -= previous_len - merged.len;
            if (part.metadata) |previous| mem_utils.free(self.alloc, previous);
            part.metadata = merged;
        }
    }

    fn finish(self: *GatewayReplayBuilder, content: []const u8, calls: []const types.ToolCall) !?[]u8 {
        if (!self.needed) return null;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        errdefer mem_utils.deinitWriter(&out);
        try out.writer.writeByte('[');
        var emitted = false;
        parts: for (self.parts.items, 0..) |part, index| {
            var metadata: ?[]const u8 = part.metadata;
            var merged_metadata: ?[]u8 = null;
            defer if (merged_metadata) |owned| mem_utils.free(self.alloc, owned);
            var canonical_call: ?types.ToolCall = null;
            if (part.kind == .tool_call) {
                for (calls) |call| {
                    if (partMatchesCall(part, call)) {
                        canonical_call = call;
                        break;
                    }
                }
                const call = canonical_call orelse {
                    if (part.has_provider_metadata) return error.InvalidProviderState;
                    continue;
                };
                for (self.parts.items[0..index]) |prior| {
                    if (partMatchesCall(prior, call)) continue :parts;
                }
                for (self.parts.items[index + 1 ..]) |later| {
                    if (!partMatchesCall(later, call)) continue;
                    const next = later.metadata orelse continue;
                    const parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, next, .{});
                    defer parsed.deinit();
                    const merged = try mergeReplayMetadata(self.alloc, metadata, parsed.value);
                    if (merged_metadata) |owned| mem_utils.free(self.alloc, owned);
                    merged_metadata = merged;
                    metadata = merged;
                }
            }
            if (emitted) try out.writer.writeByte(',');
            switch (part.kind) {
                .reasoning => {
                    if (!part.ended and part.metadata != null) return error.InvalidProviderState;
                    try out.writer.writeAll("{\"type\":\"reasoning\",\"text\":");
                    try std.json.Stringify.value(part.text.items, .{}, &out.writer);
                },
                .text => {
                    if (part.offset > content.len or part.length > content.len - part.offset) return error.InvalidProviderState;
                    try out.writer.print("{{\"type\":\"text\",\"offset\":{d},\"length\":{d}", .{ part.offset, part.length });
                },
                .tool_call => {
                    try out.writer.writeAll("{\"type\":\"tool-call\",\"toolCallId\":");
                    try std.json.Stringify.value(canonical_call.?.id, .{}, &out.writer);
                },
            }
            if (metadata) |value| {
                try out.writer.writeAll(",\"providerOptions\":");
                try out.writer.writeAll(value);
            }
            try out.writer.writeByte('}');
            emitted = true;
            if (out.written().len > max_bytes) return error.ProviderStateTooLarge;
        }
        try out.writer.writeByte(']');
        if (out.written().len > max_bytes) return error.ProviderStateTooLarge;
        return try out.toOwnedSlice();
    }

    fn partMatchesCall(part: Part, call: types.ToolCall) bool {
        return part.kind == .tool_call and (std.mem.eql(u8, part.id, call.id) or
            if (call.provisional_id) |id| std.mem.eql(u8, part.id, id) else false);
    }
};

fn mergeReplayMetadata(alloc: std.mem.Allocator, previous: ?[]const u8, next: std.json.Value) ![]u8 {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch);
    const arena = scratch.allocator();
    var merged = if (previous) |bytes|
        try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{})
    else
        std.json.Value{ .object = .empty };
    try mergeReplayObject(arena, &merged, next);
    return stringifyJsonValueOwned(alloc, merged);
}

fn mergeReplayObject(alloc: std.mem.Allocator, target: *std.json.Value, next: std.json.Value) !void {
    const Merge = struct { target: *std.json.Value, source: std.json.Value };
    var pending: std.ArrayList(Merge) = .empty;
    defer pending.deinit(alloc);
    try pending.append(alloc, .{ .target = target, .source = next });
    while (pending.pop()) |entry| {
        if (entry.target.* != .object or entry.source != .object) {
            entry.target.* = entry.source;
            continue;
        }
        const capacity = std.math.add(usize, entry.target.object.count(), entry.source.object.count()) catch return error.ProviderStateTooLarge;
        try entry.target.object.ensureTotalCapacity(alloc, capacity);
        var fields = entry.source.object.iterator();
        while (fields.next()) |field| {
            const slot = entry.target.object.getOrPutAssumeCapacity(field.key_ptr.*);
            if (slot.found_existing) {
                try pending.append(alloc, .{ .target = slot.value_ptr, .source = field.value_ptr.* });
            } else {
                slot.value_ptr.* = field.value_ptr.*;
            }
        }
    }
}

const SseStreamedToolInput = struct {
    id: std.ArrayList(u8),
    name: std.ArrayList(u8),
    arguments: std.ArrayList(u8),
    state: StreamedToolInputState = .open,
    label_sent: bool = false,

    fn deinit(self: *SseStreamedToolInput, alloc: std.mem.Allocator) void {
        self.id.deinit(alloc);
        self.name.deinit(alloc);
        self.arguments.deinit(alloc);
        self.* = undefined;
    }
};

const ProviderResultState = enum {
    none,
    preliminary,
    final,
};

const SseToolCallAccumulator = struct {
    id: std.ArrayList(u8),
    name: std.ArrayList(u8),
    arguments: std.ArrayList(u8),
    provisional_id: std.ArrayList(u8) = .empty,
    argument_integrity: types.ToolArgumentIntegrity = .valid,
    argument_diagnostic: ?types.ToolArgumentDiagnostic = null,
    provider_result: ?[]u8 = null,
    provider_result_state: ProviderResultState = .none,
    final_identity: types.FinalToolIdentity = .valid,
    provenance: types.ToolExecutionProvenance = .reirin_local,

    fn deinit(self: *SseToolCallAccumulator, alloc: std.mem.Allocator) void {
        self.id.deinit(alloc);
        self.name.deinit(alloc);
        self.arguments.deinit(alloc);
        self.provisional_id.deinit(alloc);
        if (self.provider_result) |result| mem_utils.free(alloc, result);
        self.* = undefined;
    }
};

const ResolvedModelTrace = struct {
    requested_model: []const u8,
    ctx: telemetry.Context,
};

const StreamStateAnomaly = enum {
    invalid_start,
    conflicting_start,
    late_start,
    unmatched_or_late_delta,
    unmatched_or_duplicate_end,
};

fn traceStreamStateAnomaly(reason: StreamStateAnomaly) void {
    telemetry.event(.warn, "sse", "stream_state_anomaly", .{}, "reason={s}", .{@tagName(reason)});
}

fn canonicalSseEventType(event_type: []const u8) []const u8 {
    inline for (.{
        "response-metadata",
        "text-start",
        "text-delta",
        "text-end",
        "reasoning-start",
        "reasoning-delta",
        "reasoning-end",
        "tool-input-start",
        "tool-input-delta",
        "tool-input-end",
        "tool-call",
        "tool-result",
        "source",
        "file",
        "raw",
        "error",
        "start",
        "start-step",
        "finish-step",
        "finish",
    }) |known| {
        if (std.mem.eql(u8, event_type, known)) return known;
    }
    return "unknown";
}

fn traceParsedSseEvent(_: std.mem.Allocator, root: std.json.Value, json_bytes: usize) void {
    const event_type = if (root == .object)
        if (root.object.get("type")) |type_value|
            if (type_value == .string)
                canonicalSseEventType(type_value.string)
            else
                "invalid"
        else
            "invalid"
    else
        "invalid";

    telemetry.log(.debug, "sse", .{}, "event type={s} bytes={d}", .{ event_type, json_bytes });
}

fn traceMalformedSseEvent(json_bytes: usize) void {
    telemetry.log(.err, "sse", .{}, "event type=invalid bytes={d}", .{json_bytes});
}

fn setProviderResultFailure(
    failure: *?types.ProviderResultIdentityFailure,
    value: types.ProviderResultIdentityFailure,
) void {
    if (failure.* == null) failure.* = value;
}

fn findStreamedToolInput(records: []const SseStreamedToolInput, id: []const u8) ?usize {
    for (records, 0..) |record, i| {
        if (std.mem.eql(u8, record.id.items, id)) return i;
    }
    return null;
}

fn findEquivalentEndedStreamedToolInput(
    alloc: std.mem.Allocator,
    records: []const SseStreamedToolInput,
    final_name: []const u8,
    final_arguments: []const u8,
) std.mem.Allocator.Error!?usize {
    if (final_name.len == 0) return null;

    for (records, 0..) |record, i| {
        if (record.state != .ended) continue;
        if (!std.mem.eql(u8, record.name.items, final_name)) continue;
        if (try json_comparison.serializedEqual(alloc, record.arguments.items, final_arguments)) return i;
    }
    return null;
}

fn initStreamedToolInput(
    alloc: std.mem.Allocator,
    id: []const u8,
    name: []const u8,
) !SseStreamedToolInput {
    var record: SseStreamedToolInput = .{
        .id = .empty,
        .name = .empty,
        .arguments = .empty,
    };
    errdefer record.deinit(alloc);
    try record.id.appendSlice(alloc, id);
    try record.name.appendSlice(alloc, name);
    return record;
}

fn streamedToolInputId(
    root: std.json.Value,
    anomaly: StreamStateAnomaly,
) ?[]const u8 {
    const id_value = root.object.get("id") orelse {
        traceStreamStateAnomaly(anomaly);
        return null;
    };
    if (id_value != .string or id_value.string.len == 0) {
        traceStreamStateAnomaly(anomaly);
        return null;
    }
    return id_value.string;
}

const ToolArgumentSource = enum {
    final_string,
    streamed_fallback,
};

const FinalToolInputState = enum {
    absent,
    valid,
    malformed,
};

const ClassifiedToolArguments = struct {
    integrity: types.ToolArgumentIntegrity,
    diagnostic: ?types.ToolArgumentDiagnostic = null,
};

fn appendSerializedToolArguments(
    alloc: std.mem.Allocator,
    destination: *std.ArrayList(u8),
    serialized: []const u8,
    call_id: []const u8,
    tool_name: []const u8,
    source: ToolArgumentSource,
) !ClassifiedToolArguments {
    const integrity = try types.ToolArgumentIntegrity.classifySerialized(alloc, serialized);
    if (integrity == .valid) {
        try destination.appendSlice(alloc, serialized);
        return .{ .integrity = .valid };
    }

    // The raw bytes are replaced below; keep what the model needs to repair them.
    const diagnostic = try types.ToolArgumentDiagnostic.diagnose(alloc, serialized);
    try destination.appendSlice(alloc, "{}");
    telemetry.event(
        .warn,
        "sse",
        "tool_argument_integrity",
        .{},
        "call_id={s} tool_name={s} source={s} bytes={d} failure=malformed_json diagnosis={s} error_offset={?d}",
        .{ call_id, tool_name, @tagName(source), serialized.len, @tagName(diagnostic.failure), diagnostic.error_offset },
    );
    return .{ .integrity = .malformed_json, .diagnostic = diagnostic };
}

fn appendSupportedFinalInput(
    alloc: std.mem.Allocator,
    destination: *std.ArrayList(u8),
    input: std.json.Value,
    call_id: []const u8,
    tool_name: []const u8,
) !ClassifiedToolArguments {
    switch (input) {
        .string => |value| {
            return try appendSerializedToolArguments(
                alloc,
                destination,
                value,
                call_id,
                tool_name,
                .final_string,
            );
        },
        .object, .array => {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinitWriter(&out);
            std.json.Stringify.value(input, .{}, &out.writer) catch return error.OutOfMemory;
            try destination.appendSlice(alloc, out.written());
            return .{ .integrity = .valid };
        },
        else => {
            try destination.appendSlice(alloc, "{}");
            telemetry.event(
                .warn,
                "sse",
                "tool_argument_integrity",
                .{},
                "call_id={s} tool_name={s} source=final_value input_kind={s} failure=malformed_json",
                .{ call_id, tool_name, @tagName(input) },
            );
            return .{ .integrity = .malformed_json };
        },
    }
}

fn stringifyJsonValueOwned(alloc: std.mem.Allocator, value: std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    std.json.Stringify.value(value, .{}, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn deinitGatewayCompletion(alloc: std.mem.Allocator, completion: *types.ModelCompletion) void {
    if (completion.content) |content| mem_utils.free(alloc, content);
    if (completion.generation_id) |id| mem_utils.free(alloc, id);
    if (completion.resolved_provider) |provider| mem_utils.free(alloc, @constCast(provider));
    if (completion.billing) |billing| mem_utils.free(alloc, @constCast(billing.model));
    for (completion.tool_calls) |call| types.freeToolCall(alloc, call);
    if (completion.tool_calls.len > 0) mem_utils.free(alloc, completion.tool_calls);
    if (completion.provider_failure_detail) |detail| mem_utils.free(alloc, @constCast(detail));
    if (completion.provider_state_json) |state| mem_utils.free(alloc, state);
    completion.* = .{};
}

fn clippedDupe(alloc: std.mem.Allocator, text: []const u8, max_bytes: usize) ![]u8 {
    const trimmed = std.mem.trim(u8, text, " \r\n\t");
    const clipped = trimmed[0..@min(trimmed.len, max_bytes)];
    return try mem_utils.dupe(alloc, clipped);
}

fn replaceProviderFailureDetail(alloc: std.mem.Allocator, current: *?[]u8, text: []const u8) !void {
    if (text.len == 0) return;
    const owned = try clippedDupe(alloc, text, provider_failure_detail_max_bytes);
    if (owned.len == 0) {
        mem_utils.free(alloc, owned);
        return;
    }
    if (current.*) |old| mem_utils.free(alloc, old);
    current.* = owned;
}

fn replaceProviderFailureMessage(
    alloc: std.mem.Allocator,
    current: *?[]u8,
    text: []const u8,
) !void {
    const combined = try std.fmt.allocPrint(alloc, "provider_error: {s}", .{text});
    defer mem_utils.free(alloc, combined);
    try replaceProviderFailureDetail(alloc, current, combined);
}

fn jsonValueString(value: std.json.Value) ?[]const u8 {
    return if (value == .string and value.string.len > 0) value.string else null;
}

fn isGatewayStreamTimeoutCode(value: std.json.Value) bool {
    const text = jsonValueString(value) orelse return false;
    return std.mem.eql(u8, text, "gateway_stream_timeout");
}

fn objectHasGatewayStreamTimeout(object: std.json.ObjectMap) bool {
    if (object.get("code")) |value| {
        if (isGatewayStreamTimeoutCode(value)) return true;
    }
    if (object.get("type")) |value| {
        if (isGatewayStreamTimeoutCode(value)) return true;
    }
    return false;
}

fn providerFailureCause(root: std.json.Value) ?types.ProviderFailureCause {
    if (root != .object) return null;
    const object = root.object;
    if (objectHasGatewayStreamTimeout(object)) return .gateway_stream_timeout;

    inline for (.{ "error", "providerError" }) |key| {
        if (object.get(key)) |value| {
            if (value == .object and objectHasGatewayStreamTimeout(value.object)) {
                return .gateway_stream_timeout;
            }
        }
    }
    if (object.get("finishReason")) |value| {
        if (value == .object) {
            if (value.object.get("raw")) |raw| {
                if (isGatewayStreamTimeoutCode(raw)) return .gateway_stream_timeout;
            }
        }
    }
    return null;
}

fn captureProviderFailureObject(
    alloc: std.mem.Allocator,
    current: *?[]u8,
    object: std.json.ObjectMap,
    include_type: bool,
) !bool {
    const code = if (object.get("code")) |value|
        jsonValueString(value)
    else if (include_type)
        if (object.get("type")) |value| jsonValueString(value) else null
    else
        null;
    const message = if (object.get("message")) |value| jsonValueString(value) else null;
    if (code) |code_text| {
        if (message) |message_text| {
            const combined = try std.fmt.allocPrint(alloc, "{s}: {s}", .{ code_text, message_text });
            defer mem_utils.free(alloc, combined);
            try replaceProviderFailureDetail(alloc, current, combined);
            return true;
        }
    }

    const message_keys = [_][]const u8{ "message", "detail", "details", "reason" };
    for (&message_keys) |key| {
        if (object.get(key)) |value| {
            if (jsonValueString(value)) |text| {
                try replaceProviderFailureMessage(alloc, current, text);
                return true;
            }
        }
    }
    if (code) |code_text| {
        try replaceProviderFailureDetail(alloc, current, code_text);
        return true;
    }
    return false;
}

fn captureProviderFailureDetail(alloc: std.mem.Allocator, current: *?[]u8, root: std.json.Value) !void {
    if (root != .object or current.* != null) return;
    if (try captureProviderFailureObject(alloc, current, root.object, false)) return;
    if (root.object.get("error")) |value| {
        if (jsonValueString(value)) |text| {
            try replaceProviderFailureMessage(alloc, current, text);
            return;
        }
        if (value == .object) {
            if (try captureProviderFailureObject(alloc, current, value.object, true)) return;
            const rendered = try stringifyJsonValueOwned(alloc, value);
            defer mem_utils.free(alloc, rendered);
            try replaceProviderFailureDetail(alloc, current, rendered);
            return;
        }
    }
    if (root.object.get("providerError")) |value| {
        if (jsonValueString(value)) |text| {
            try replaceProviderFailureMessage(alloc, current, text);
            return;
        }
        if (value == .object) {
            if (try captureProviderFailureObject(alloc, current, value.object, true)) return;
        }
        const rendered = try stringifyJsonValueOwned(alloc, value);
        defer mem_utils.free(alloc, rendered);
        try replaceProviderFailureDetail(alloc, current, rendered);
    }
}

fn materializeToolCalls(
    alloc: std.mem.Allocator,
    accumulators: []const SseToolCallAccumulator,
) ![]const types.ToolCall {
    if (accumulators.len == 0) return &.{};

    const calls = try alloc.alloc(types.ToolCall, accumulators.len);
    var initialized: usize = 0;
    errdefer {
        for (calls[0..initialized]) |call| types.freeToolCall(alloc, call);
        mem_utils.free(alloc, calls);
    }

    for (accumulators, 0..) |acc, i| {
        const id = try mem_utils.dupe(alloc, acc.id.items);
        errdefer mem_utils.free(alloc, id);
        const name = try mem_utils.dupe(alloc, acc.name.items);
        errdefer mem_utils.free(alloc, name);
        const arguments = try mem_utils.dupe(alloc, acc.arguments.items);
        errdefer mem_utils.free(alloc, arguments);
        const provisional_id = if (acc.provisional_id.items.len > 0)
            try mem_utils.dupe(alloc, acc.provisional_id.items)
        else
            null;
        errdefer if (provisional_id) |value| mem_utils.free(alloc, value);
        const provider_result = if (acc.provider_result_state == .final)
            if (acc.provider_result) |result| try mem_utils.dupe(alloc, result) else null
        else
            null;
        errdefer if (provider_result) |result| mem_utils.free(alloc, result);

        calls[i] = .{
            .id = id,
            .name = name,
            .arguments_json = arguments,
            .argument_integrity = acc.argument_integrity,
            .argument_diagnostic = acc.argument_diagnostic,
            .provisional_id = provisional_id,
            .provider_result = provider_result,
            .final_identity = acc.final_identity,
            .provenance = acc.provenance,
        };
        initialized += 1;
    }

    return calls;
}

fn extractFirstJsonStringValue(args: []const u8) ?[]const u8 {
    const colon = std.mem.findScalar(u8, args, ':') orelse return null;
    var i = colon + 1;
    while (i < args.len and args[i] == ' ') : (i += 1) {}
    if (i >= args.len or args[i] != '"') return null;
    i += 1;
    const start = i;
    while (i < args.len) : (i += 1) {
        if (args[i] == '\\') {
            i += 1;
            continue;
        }
        if (args[i] == '"') return args[start..i];
    }
    return null;
}

fn finish_reason_label(finish_reason: ?types.ProviderFinishReason) []const u8 {
    return if (finish_reason) |reason| reason.label() else "(none)";
}

fn traceSseTermination(trace: ?ResolvedModelTrace, cause: []const u8, finish_reason: ?types.ProviderFinishReason) void {
    telemetry.log(if (std.mem.eql(u8, cause, "valid_finish") or std.mem.eql(u8, cause, "cancellation")) .info else .err, "stream", if (trace) |resolved| resolved.ctx else .{}, "termination cause={s} finish_reason={s}", .{
        cause,
        finish_reason_label(finish_reason),
    });
    if (trace) |resolved| {
        telemetry.event(if (std.mem.eql(u8, cause, "valid_finish") or std.mem.eql(u8, cause, "cancellation")) .info else .err, "gateway", "sse_termination", resolved.ctx, "cause={s} finish_reason={s}", .{
            cause,
            finish_reason_label(finish_reason),
        });
    }
}

const SseFinishEvent = struct {
    finish_reason: types.ProviderFinishReason,
    usage: types.Usage = .{},
};

const SseFinishParseError = error{
    InvalidProviderFinishReason,
    UnknownProviderFinishReason,
};

fn parseSseFinishEvent(
    alloc: std.mem.Allocator,
    root: std.json.Value,
    provider_failure_detail: *?[]u8,
) !SseFinishEvent {
    const finish_reason = try parseSseFinishReason(root);
    if (finish_reason == .provider_error) {
        try captureProviderFailureDetail(alloc, provider_failure_detail, root);
    }
    return .{
        .finish_reason = finish_reason,
        .usage = parseSseUsage(root),
    };
}

fn parseSseFinishReason(root: std.json.Value) SseFinishParseError!types.ProviderFinishReason {
    if (root != .object) return error.InvalidProviderFinishReason;
    const finish_reason_value = root.object.get("finishReason") orelse
        return error.InvalidProviderFinishReason;
    if (finish_reason_value != .object) return error.InvalidProviderFinishReason;
    const unified_value = finish_reason_value.object.get("unified") orelse
        return error.InvalidProviderFinishReason;
    if (unified_value != .string) return error.InvalidProviderFinishReason;
    return types.ProviderFinishReason.parse_unified(unified_value.string) orelse
        error.UnknownProviderFinishReason;
}

fn parseSseUsage(root: std.json.Value) types.Usage {
    if (root != .object) return .{};
    const usage_value = root.object.get("usage") orelse return .{};
    if (usage_value != .object) return .{};
    return .{
        .input_tokens = parseSseTokenTotal(usage_value, "inputTokens"),
        .output_tokens = parseSseTokenTotal(usage_value, "outputTokens"),
        .reasoning_tokens = parseSseTokenDetail(usage_value, "outputTokens", "reasoning"),
    };
}

fn parseSseTokenDetail(usage_value: std.json.Value, section: []const u8, key: []const u8) ?u64 {
    const section_value = usage_value.object.get(section) orelse return null;
    if (section_value != .object) return null;
    const detail = section_value.object.get(key) orelse return null;
    if (detail != .integer or detail.integer < 0) return null;
    return @intCast(detail.integer);
}

fn parseSseTokenTotal(usage_value: std.json.Value, key: []const u8) ?u64 {
    if (usage_value != .object) return null;
    const token_value = usage_value.object.get(key) orelse return null;
    if (token_value != .object) return null;
    const total_value = token_value.object.get("total") orelse return null;
    if (total_value != .integer or total_value.integer < 0) return null;
    return @intCast(total_value.integer);
}

const SseBillingParseError = std.mem.Allocator.Error || error{InvalidSseBilling};

fn parseSseBilling(
    alloc: std.mem.Allocator,
    root: std.json.Value,
    created_at_ms: ?i64,
    tools: []const SseToolCallAccumulator,
) SseBillingParseError!types.ProviderBilling {
    const timestamp = created_at_ms orelse return error.InvalidSseBilling;
    const usage = if (root == .object)
        root.object.get("usage") orelse return error.InvalidSseBilling
    else
        return error.InvalidSseBilling;
    if (usage != .object) return error.InvalidSseBilling;
    const input = usage.object.get("inputTokens") orelse
        return error.InvalidSseBilling;
    const output = usage.object.get("outputTokens") orelse
        return error.InvalidSseBilling;
    if (input != .object or output != .object) return error.InvalidSseBilling;

    const provider_metadata = root.object.get("providerMetadata") orelse
        return error.InvalidSseBilling;
    if (provider_metadata != .object) return error.InvalidSseBilling;
    const gateway = provider_metadata.object.get("gateway") orelse
        return error.InvalidSseBilling;
    if (gateway != .object) return error.InvalidSseBilling;
    const routing = gateway.object.get("routing") orelse
        return error.InvalidSseBilling;
    if (routing != .object) return error.InvalidSseBilling;
    const model_value = routing.object.get("canonicalSlug") orelse
        return error.InvalidSseBilling;
    if (model_value != .string or
        model_value.string.len == 0 or
        model_value.string.len > 1024)
    {
        return error.InvalidSseBilling;
    }
    for (model_value.string) |byte| {
        if (byte < 0x21 or byte > 0x7e) return error.InvalidSseBilling;
    }

    const cost_value = gateway.object.get("cost") orelse
        return error.InvalidSseBilling;
    if (cost_value != .string) return error.InvalidSseBilling;
    const total_cost = std.fmt.parseFloat(f64, cost_value.string) catch
        return error.InvalidSseBilling;
    if (!std.math.isFinite(total_cost) or total_cost < 0) {
        return error.InvalidSseBilling;
    }

    var billable_web_search_calls: u64 = 0;
    for (tools) |tool| {
        if (tool.provenance != .provider_executed) continue;
        if (!std.mem.eql(u8, tool.name.items, "web_search") and
            !std.mem.endsWith(u8, tool.name.items, "_search"))
        {
            continue;
        }
        billable_web_search_calls = std.math.add(
            u64,
            billable_web_search_calls,
            1,
        ) catch return error.InvalidSseBilling;
    }

    const input_tokens = try parseBillingInteger(input.object.get("total"));
    const output_tokens = try parseBillingInteger(output.object.get("total"));
    const cache_read_tokens = try parseOptionalBillingInteger(
        input.object.get("cacheRead"),
    );
    const cache_write_tokens = try parseOptionalBillingInteger(
        input.object.get("cacheWrite"),
    );
    const reasoning_tokens = try parseOptionalNullableBillingInteger(
        output.object.get("reasoning"),
    );
    if (cache_read_tokens > input_tokens or
        cache_write_tokens > input_tokens or
        (reasoning_tokens != null and reasoning_tokens.? > output_tokens))
    {
        return error.InvalidSseBilling;
    }

    return .{
        .created_at_ms = timestamp,
        .model = try mem_utils.dupe(alloc, model_value.string),
        .total_cost = total_cost,
        .input_tokens = input_tokens,
        .output_tokens = output_tokens,
        .cache_read_tokens = cache_read_tokens,
        .cache_write_tokens = cache_write_tokens,
        .reasoning_tokens = reasoning_tokens,
        .billable_web_search_calls = billable_web_search_calls,
    };
}

fn parseBillingInteger(value: ?std.json.Value) error{InvalidSseBilling}!u64 {
    const actual = value orelse return error.InvalidSseBilling;
    if (actual != .integer or actual.integer < 0) {
        return error.InvalidSseBilling;
    }
    return @intCast(actual.integer);
}

fn parseOptionalBillingInteger(
    value: ?std.json.Value,
) error{InvalidSseBilling}!u64 {
    return if (value) |actual| try parseBillingInteger(actual) else 0;
}

fn parseOptionalNullableBillingInteger(
    value: ?std.json.Value,
) error{InvalidSseBilling}!?u64 {
    return if (value) |actual|
        if (actual == .null) null else try parseBillingInteger(actual)
    else
        null;
}

/// Extracts the gateway's resolved provider slug from finish routing
/// metadata. Display-only: absent or malformed routing never fails the
/// stream, it just leaves the completion without routing detail.
fn parseSseResolvedProvider(alloc: std.mem.Allocator, root: std.json.Value) ?[]const u8 {
    if (root != .object) return null;
    const provider_metadata = root.object.get("providerMetadata") orelse return null;
    if (provider_metadata != .object) return null;
    const gateway = provider_metadata.object.get("gateway") orelse return null;
    if (gateway != .object) return null;
    const routing = gateway.object.get("routing") orelse return null;
    if (routing != .object) return null;
    const provider_value = routing.object.get("finalProvider") orelse
        routing.object.get("resolvedProvider") orelse return null;
    if (provider_value != .string or provider_value.string.len == 0 or
        provider_value.string.len > 128) return null;
    for (provider_value.string) |byte| {
        if (byte < 0x21 or byte > 0x7e) return null;
    }
    return mem_utils.dupe(alloc, provider_value.string) catch |err| {
        telemetry.log(.warn, "sse", .{}, "resolved provider metadata copy failed err={s}", .{@errorName(err)});
        return null;
    };
}

fn captureGenerationMetadata(
    alloc: std.mem.Allocator,
    root: std.json.Value,
    generation_id: *?[]u8,
    invalid: *bool,
) !void {
    if (root != .object) return;
    const provider_metadata = root.object.get("providerMetadata") orelse return;
    if (provider_metadata != .object) {
        invalid.* = true;
        return;
    }
    const gateway = provider_metadata.object.get("gateway") orelse return;
    if (gateway != .object) {
        invalid.* = true;
        return;
    }
    const generation_value = gateway.object.get("generationId") orelse return;
    if (generation_value != .string or !types.validGatewayGenerationId(generation_value.string)) {
        invalid.* = true;
        return;
    }
    if (generation_id.*) |existing| {
        if (!std.mem.eql(u8, existing, generation_value.string)) invalid.* = true;
        return;
    }
    generation_id.* = try mem_utils.dupe(alloc, generation_value.string);
}

fn consumeSseStream(
    alloc: std.mem.Allocator,
    reader: *std.Io.Reader,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    cancel_flag: *std.atomic.Value(bool),
) !types.ModelCompletion {
    return consumeSseStreamTraced(alloc, reader, callback_ctx, on_content_chunk, on_tool_start, null, null, cancel_flag, null, null, null);
}

fn consumeSseStreamTraced(
    alloc: std.mem.Allocator,
    reader: *std.Io.Reader,
    callback_ctx: *anyopaque,
    on_content_chunk: StreamCallback,
    on_tool_start: ?ToolStartCallback,
    on_reasoning_chunk: ?StreamCallback,
    on_tool_input_chunk: ?StreamCallback,
    cancel_flag: *std.atomic.Value(bool),
    resolved_model_trace: ?ResolvedModelTrace,
    expected_provider_tool_name: ?[]const u8,
    content_capture_limit: ?usize,
) !types.ModelCompletion {
    var content_buf: std.ArrayList(u8) = .empty;
    defer content_buf.deinit(alloc);
    var replay = GatewayReplayBuilder{ .alloc = alloc };
    defer replay.deinit();
    // Reuse event storage instead of pinning old response buffers in the caller's arena.
    var event_arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(event_arena);

    var streamed_tool_inputs: std.ArrayList(SseStreamedToolInput) = .empty;
    defer {
        for (streamed_tool_inputs.items) |*record| record.deinit(alloc);
        streamed_tool_inputs.deinit(alloc);
    }

    var tool_accumulators: std.ArrayList(SseToolCallAccumulator) = .empty;
    defer {
        for (tool_accumulators.items) |*acc| acc.deinit(alloc);
        tool_accumulators.deinit(alloc);
    }

    var finish_reason_holder: ?types.ProviderFinishReason = null;
    var finish_usage: types.Usage = .{};
    var finish_resolved_provider: ?[]const u8 = null;
    defer if (finish_resolved_provider) |provider| mem_utils.free(alloc, @constCast(provider));
    var finish_billing: ?types.ProviderBilling = null;
    defer if (finish_billing) |billing| mem_utils.free(alloc, @constCast(billing.model));
    var generation_id: ?[]u8 = null;
    defer if (generation_id) |id| mem_utils.free(alloc, id);
    var resolved_model: ?[]u8 = null;
    defer if (resolved_model) |model| mem_utils.free(alloc, model);
    var response_timestamp_ms: ?i64 = null;
    var response_timestamp_invalid = false;
    var generation_metadata_invalid = false;
    var provider_result_identity_failure: ?types.ProviderResultIdentityFailure = null;
    var provider_failure_cause: ?types.ProviderFailureCause = null;
    var provider_failure_detail: ?[]u8 = null;
    defer if (provider_failure_detail) |detail| mem_utils.free(alloc, detail);
    var data_event_count: usize = 0;

    var event_reader = sse.Reader{ .max_event_bytes = max_sse_event_line_bytes };
    defer event_reader.deinit(alloc);

    while (true) {
        if (cancel_flag.load(.seq_cst)) {
            traceSseTermination(resolved_model_trace, "cancellation", finish_reason_holder);
            break;
        }

        const payload = event_reader.next(alloc, reader, cancel_flag) catch |err| switch (err) {
            error.EventTooLarge => return error.GatewaySseEventTooLarge,
            error.Cancelled => {
                traceSseTermination(resolved_model_trace, "cancellation", finish_reason_holder);
                break;
            },
            error.ReadFailed => {
                if (cancel_flag.load(.seq_cst)) {
                    traceSseTermination(resolved_model_trace, "cancellation", finish_reason_holder);
                    break;
                }
                traceSseTermination(resolved_model_trace, "read_failure", finish_reason_holder);
                return error.ReadFailed;
            },
            else => return err,
        };
        const json_text = payload orelse {
            traceSseTermination(resolved_model_trace, "eof_without_finish", finish_reason_holder);
            break;
        };
        if (std.mem.eql(u8, json_text, "[DONE]")) {
            traceSseTermination(resolved_model_trace, "done_without_finish", finish_reason_holder);
            break;
        }
        data_event_count += 1;

        defer _ = event_arena.reset(.retain_capacity);
        const root = std.json.parseFromSliceLeaky(std.json.Value, event_arena.allocator(), json_text, .{}) catch |err| {
            if (err == error.OutOfMemory) return err;
            traceMalformedSseEvent(json_text.len);
            return error.InvalidGatewaySseEvent;
        };
        traceParsedSseEvent(alloc, root, json_text.len);
        if (root != .object) continue;
        try captureGenerationMetadata(
            alloc,
            root,
            &generation_id,
            &generation_metadata_invalid,
        );

        const type_val = root.object.get("type") orelse continue;
        if (type_val != .string) continue;
        const event_type = type_val.string;

        if (content_capture_limit == null) try replay.observe(root, content_buf.items.len);

        if (std.mem.eql(u8, event_type, "response-metadata")) {
            if (root.object.get("timestamp")) |timestamp_value| {
                if (timestamp_value == .string) {
                    const timestamp = types.parseGatewayTimestamp(
                        timestamp_value.string,
                    ) catch null;
                    if (timestamp) |valid_timestamp| {
                        if (response_timestamp_ms) |existing| {
                            if (existing != valid_timestamp) {
                                response_timestamp_invalid = true;
                                response_timestamp_ms = null;
                            }
                        } else if (!response_timestamp_invalid) {
                            response_timestamp_ms = valid_timestamp;
                        }
                    } else {
                        response_timestamp_invalid = true;
                        response_timestamp_ms = null;
                    }
                } else {
                    response_timestamp_invalid = true;
                    response_timestamp_ms = null;
                }
            }
            if (root.object.get("modelId")) |model_val| {
                if (model_val == .string and model_val.string.len > 0 and model_val.string.len <= 128) {
                    if (resolved_model) |existing| {
                        if (!std.mem.eql(u8, existing, model_val.string)) {
                            generation_metadata_invalid = true;
                        }
                    } else {
                        resolved_model = try mem_utils.dupe(alloc, model_val.string);
                    }
                } else {
                    generation_metadata_invalid = true;
                }
            }
            if (resolved_model_trace) |trace| {
                if (root.object.get("modelId")) |model_val| {
                    if (model_val == .string and model_val.string.len > 0) {
                        traceResolvedModelOnce(trace.requested_model, "sse.response-metadata.modelId", model_val.string, trace.ctx);
                    }
                }
            }
        } else if (std.mem.eql(u8, event_type, "error")) {
            provider_failure_cause = provider_failure_cause orelse providerFailureCause(root);
            try captureProviderFailureDetail(alloc, &provider_failure_detail, root);
        } else if (std.mem.eql(u8, event_type, "text-delta")) {
            if (root.object.get("delta")) |delta_val| {
                if (delta_val == .string and delta_val.string.len > 0) {
                    const retained = if (content_capture_limit) |limit|
                        delta_val.string[0..@min(delta_val.string.len, limit -| content_buf.items.len)]
                    else
                        delta_val.string;
                    try content_buf.appendSlice(alloc, retained);
                    try on_content_chunk(callback_ctx, delta_val.string);
                }
            }
        } else if (std.mem.eql(u8, event_type, "reasoning-delta")) {
            if (on_reasoning_chunk) |callback| {
                if (root.object.get("delta")) |delta_val| {
                    if (delta_val == .string and delta_val.string.len > 0) {
                        try callback(callback_ctx, delta_val.string);
                    }
                }
            }
        } else if (std.mem.eql(u8, event_type, "tool-input-start")) {
            const id = streamedToolInputId(root, .invalid_start) orelse continue;
            const name = if (root.object.get("toolName")) |name_value|
                if (name_value == .string) name_value.string else ""
            else
                "";

            if (findStreamedToolInput(streamed_tool_inputs.items, id)) |index| {
                const existing = &streamed_tool_inputs.items[index];
                if (existing.state != .open) {
                    traceStreamStateAnomaly(.late_start);
                } else if (!std.mem.eql(u8, existing.name.items, name)) {
                    traceStreamStateAnomaly(.conflicting_start);
                }
                continue;
            }

            var record = try initStreamedToolInput(alloc, id, name);
            streamed_tool_inputs.append(alloc, record) catch |err| {
                record.deinit(alloc);
                return err;
            };
            if (name.len > 0) {
                if (on_tool_start) |cb| try cb(callback_ctx, id, name, null, null);
            }
        } else if (std.mem.eql(u8, event_type, "tool-input-delta") or
            std.mem.eql(u8, event_type, "tool-input-end"))
        {
            const is_delta = std.mem.eql(u8, event_type, "tool-input-delta");
            const anomaly: StreamStateAnomaly = if (is_delta)
                .unmatched_or_late_delta
            else
                .unmatched_or_duplicate_end;
            const id = streamedToolInputId(root, anomaly) orelse continue;
            const index = findStreamedToolInput(streamed_tool_inputs.items, id) orelse {
                traceStreamStateAnomaly(anomaly);
                continue;
            };
            const record = &streamed_tool_inputs.items[index];
            if (record.state != .open) {
                traceStreamStateAnomaly(anomaly);
                continue;
            }
            if (is_delta) {
                const delta_value = root.object.get("delta") orelse continue;
                if (delta_value != .string) continue;
                try record.arguments.appendSlice(alloc, delta_value.string);
                if (on_tool_input_chunk) |callback| try callback(callback_ctx, delta_value.string);
            } else {
                record.state = .ended;
            }
        } else if (std.mem.eql(u8, event_type, "tool-call")) {
            var acc: SseToolCallAccumulator = .{
                .id = .empty,
                .name = .empty,
                .arguments = .empty,
            };
            var acc_owned = true;
            defer if (acc_owned) acc.deinit(alloc);

            acc.final_identity = finalToolIdentity(root.object.get("toolCallId"));
            if (acc.final_identity == .valid) {
                try acc.id.appendSlice(alloc, root.object.get("toolCallId").?.string);
            }

            var duplicate_final_id = false;
            if (acc.final_identity == .valid) {
                for (tool_accumulators.items) |prior| {
                    if (prior.final_identity == .valid and
                        std.mem.eql(u8, prior.id.items, acc.id.items))
                    {
                        duplicate_final_id = true;
                        break;
                    }
                }
            }

            var stream_index = if (acc.final_identity == .valid)
                findStreamedToolInput(streamed_tool_inputs.items, acc.id.items)
            else
                null;

            const final_name_value = root.object.get("toolName");
            if (final_name_value) |name_val| {
                if (name_val == .string) try acc.name.appendSlice(alloc, name_val.string);
            }
            if (acc.name.items.len == 0 and final_name_value == null) {
                if (stream_index) |index| {
                    try acc.name.appendSlice(alloc, streamed_tool_inputs.items[index].name.items);
                }
            }

            var final_name_compatible = true;
            if (stream_index) |index| {
                if (final_name_value) |name_value| {
                    const record = &streamed_tool_inputs.items[index];
                    if (name_value != .string or
                        !std.mem.eql(u8, name_value.string, record.name.items))
                    {
                        final_name_compatible = false;
                        setProviderResultFailure(
                            &provider_result_identity_failure,
                            .conflicting_tool_name,
                        );
                    }
                }
            }

            const final_input_state = if (root.object.get("input")) |input_value| blk: {
                const classified = try appendSupportedFinalInput(
                    alloc,
                    &acc.arguments,
                    input_value,
                    acc.id.items,
                    acc.name.items,
                );
                acc.argument_integrity = classified.integrity;
                acc.argument_diagnostic = classified.diagnostic;
                break :blk if (classified.integrity == .valid)
                    FinalToolInputState.valid
                else
                    FinalToolInputState.malformed;
            } else FinalToolInputState.absent;
            if (stream_index == null and
                final_input_state == .valid and
                final_name_compatible and
                acc.final_identity == .valid and
                !duplicate_final_id)
            {
                stream_index = try findEquivalentEndedStreamedToolInput(
                    alloc,
                    streamed_tool_inputs.items,
                    acc.name.items,
                    acc.arguments.items,
                );
            }
            if (final_input_state == .absent and
                final_name_compatible and
                acc.final_identity == .valid and
                !duplicate_final_id)
            {
                if (stream_index) |index| {
                    const record = &streamed_tool_inputs.items[index];
                    switch (record.state) {
                        .ended => {
                            const classified = try appendSerializedToolArguments(
                                alloc,
                                &acc.arguments,
                                record.arguments.items,
                                acc.id.items,
                                acc.name.items,
                                .streamed_fallback,
                            );
                            acc.argument_integrity = classified.integrity;
                            acc.argument_diagnostic = classified.diagnostic;
                        },
                        .open => setProviderResultFailure(
                            &provider_result_identity_failure,
                            .incomplete_streamed_input,
                        ),
                        .finalized => setProviderResultFailure(
                            &provider_result_identity_failure,
                            .invalid_tool_input,
                        ),
                    }
                } else {
                    setProviderResultFailure(
                        &provider_result_identity_failure,
                        .invalid_tool_input,
                    );
                }
            }

            if (root.object.get("providerExecuted")) |provider_value| {
                if (provider_value == .bool) {
                    if (provider_value.bool) acc.provenance = .provider_executed;
                } else {
                    setProviderResultFailure(
                        &provider_result_identity_failure,
                        .malformed_provider_executed,
                    );
                }
            } else if (expected_provider_tool_name) |expected_name| {
                if (final_name_compatible and
                    std.mem.eql(u8, acc.name.items, expected_name))
                {
                    acc.provenance = .provider_executed;
                }
            }

            if (stream_index) |index| {
                const record = &streamed_tool_inputs.items[index];
                if (!std.mem.eql(u8, record.id.items, acc.id.items)) {
                    try acc.provisional_id.appendSlice(alloc, record.id.items);
                }
                if (final_name_compatible and
                    !record.label_sent and
                    acc.argument_integrity == .valid)
                {
                    if (on_tool_start) |cb| {
                        record.label_sent = true;
                        try cb(callback_ctx, record.id.items, record.name.items, extractFirstJsonStringValue(acc.arguments.items), acc.arguments.items);
                    }
                }
            }

            try tool_accumulators.append(alloc, acc);
            acc_owned = false;
            if (stream_index) |index| {
                streamed_tool_inputs.items[index].state = .finalized;
            }
        } else if (std.mem.eql(u8, event_type, "tool-result")) {
            const result_identity = finalToolIdentity(root.object.get("toolCallId"));
            if (result_identity != .valid) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    switch (result_identity) {
                        .absent => .absent,
                        .empty => .empty,
                        .wrong_type => .wrong_type,
                        .valid => unreachable,
                    },
                );
                continue;
            }

            const result_id = root.object.get("toolCallId").?.string;
            var matched_index: ?usize = null;
            var match_count: usize = 0;
            for (tool_accumulators.items, 0..) |candidate, i| {
                if (candidate.final_identity == .valid and std.mem.eql(u8, candidate.id.items, result_id)) {
                    match_count += 1;
                    matched_index = i;
                }
            }
            if (match_count != 1) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    if (match_count == 0) .unmatched else .ambiguous,
                );
                continue;
            }

            const acc = &tool_accumulators.items[matched_index.?];
            if (acc.provenance != .provider_executed) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    .provenance_contradiction,
                );
                continue;
            }
            if (acc.provider_result_state == .final) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    .duplicate_result,
                );
                continue;
            }

            const preliminary = if (root.object.get("preliminary")) |preliminary_value| blk: {
                if (preliminary_value != .bool) {
                    setProviderResultFailure(
                        &provider_result_identity_failure,
                        .malformed_preliminary,
                    );
                    continue;
                }
                break :blk preliminary_value.bool;
            } else false;

            const result_value = root.object.get("result") orelse {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    .missing_result,
                );
                continue;
            };
            if (result_value == .null) {
                setProviderResultFailure(
                    &provider_result_identity_failure,
                    .missing_result,
                );
                continue;
            }

            const owned_result = try stringifyJsonValueOwned(alloc, result_value);
            if (acc.provider_result) |old_result| mem_utils.free(alloc, old_result);
            acc.provider_result = owned_result;
            acc.provider_result_state = if (preliminary) .preliminary else .final;
        } else if (std.mem.eql(u8, event_type, "finish")) {
            provider_failure_cause = provider_failure_cause orelse providerFailureCause(root);
            const finish_event = parseSseFinishEvent(alloc, root, &provider_failure_detail) catch |err| {
                switch (err) {
                    error.UnknownProviderFinishReason => {
                        traceSseTermination(resolved_model_trace, "invalid_finish", null);
                        return error.InvalidProviderFinishReason;
                    },
                    else => return err,
                }
            };
            finish_reason_holder = finish_event.finish_reason;
            finish_usage = finish_event.usage;
            finish_resolved_provider = parseSseResolvedProvider(alloc, root);
            finish_billing = parseSseBilling(
                alloc,
                root,
                if (response_timestamp_invalid) null else response_timestamp_ms,
                tool_accumulators.items,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidSseBilling => invalid: {
                    telemetry.log(
                        .warn,
                        "sse",
                        .{},
                        "stream billing ignored reason=invalid_terminal_metadata",
                        .{},
                    );
                    break :invalid null;
                },
            };
            traceSseTermination(resolved_model_trace, "valid_finish", finish_reason_holder);
            break;
        }
    }

    var completion: types.ModelCompletion = .{};
    errdefer deinitGatewayCompletion(alloc, &completion);

    if (content_buf.items.len > 0) {
        completion.content = try content_buf.toOwnedSlice(alloc);
    }

    completion.tool_calls = try materializeToolCalls(alloc, tool_accumulators.items);
    if (finish_reason_holder == .stop or finish_reason_holder == .tool_calls) {
        completion.provider_state_json = try replay.finish(completion.content orelse "", completion.tool_calls);
    }

    completion.provider_result_identity_failure = provider_result_identity_failure;
    completion.provider_failure_cause = provider_failure_cause;
    completion.provider_failure_detail = provider_failure_detail;
    provider_failure_detail = null;
    completion.generation_id = generation_id;
    generation_id = null;
    completion.resolved_provider = finish_resolved_provider;
    finish_resolved_provider = null;
    completion.billing = finish_billing;
    finish_billing = null;
    completion.generation_metadata_invalid = generation_metadata_invalid;
    completion.finish_reason = finish_reason_holder;
    completion.usage = finish_usage;

    telemetry.log(
        .debug,
        "stream",
        .{},
        "sse summary events={d} finish_reason={s}",
        .{
            data_event_count,
            finish_reason_label(completion.finish_reason),
        },
    );

    return completion;
}

fn finalToolIdentity(value: ?std.json.Value) types.FinalToolIdentity {
    const actual = value orelse return .absent;
    if (actual != .string) return .wrong_type;
    return if (actual.string.len == 0) .empty else .valid;
}

fn readTraceFileForTest(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    telemetry.flush();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 65536);
}

test "SSE text capture keeps arena capacity proportional to the retained response" {
    const alloc = std.testing.allocator;
    const chunk = "x" ** 256;
    const chunk_count = 128;
    const output_bytes = chunk.len * chunk_count;
    var wire: std.Io.Writer.Allocating = .init(alloc);
    defer wire.deinit();
    for (0..chunk_count) |_| {
        try wire.writer.writeAll("data: {\"type\":\"text-delta\",\"delta\":\"" ++ chunk ++ "\"}\n\n");
    }
    try wire.writer.writeAll("data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var reader = std.Io.Reader.fixed(wire.written());
    var cancelled = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn discard(_: *anyopaque, _: []const u8) !void {}
    };
    var completion = try consumeSseStream(arena.allocator(), &reader, undefined, Noop.discard, null, &cancelled);
    defer deinitGatewayCompletion(arena.allocator(), &completion);
    try std.testing.expectEqual(output_bytes, completion.content.?.len);
    try std.testing.expect(std.mem.allEqual(u8, completion.content.?, 'x'));
    try std.testing.expect(arena.queryCapacity() <= output_bytes * 4);
}

test "provider framing assembles Gateway data fields" {
    for ([_][]const u8{
        "data:{\"type\":\"text-delta\",\"delta\":\"EXPECTED_FINAL\"}\n\n",
        "data: {\"type\":\"text-delta\",\ndata: \"delta\":\"EXPECTED_FINAL\"}\n\n",
    }) |answer| {
        const payload = try std.mem.concat(std.testing.allocator, u8, &.{
            "data: {\"type\":\"text-delta\",\"delta\":\"CONTROL_PREFIX\\n\"}\n\n",
            answer,
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
        });
        defer std.testing.allocator.free(payload);
        var reader = std.Io.Reader.fixed(payload);
        var cancelled = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) !void {}
        };
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancelled);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqualStrings("CONTROL_PREFIX\nEXPECTED_FINAL", completion.content.?);
    }
}

test "provider framing rejects malformed Gateway JSON" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "malformed-sse.log" });
    defer alloc.free(path);
    const consent = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer consent.restore();
    const debug = telemetry.overrideDebugForTest(.{ .log_level = .debug, .telemetry_log = path });
    defer debug.restore();
    var reader = std.Io.Reader.fixed("data: {not-json}\n\ndata: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n");
    var cancelled = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    try std.testing.expectError(error.InvalidGatewaySseEvent, consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancelled));
    const trace = try readTraceFileForTest(alloc, path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event type=invalid") != null);
    try std.testing.expect(std.mem.find(u8, trace, "not-json") == null);
}

test "consumeSseStream preserves provider finish_reason" {
    const payload =
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"Hola\"}\n" ++
        "\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"length\",\"raw\":\"length\"},\"usage\":{\"inputTokens\":{\"total\":10},\"outputTokens\":{\"total\":5}}}\n" ++
        "\n" ++
        "data: [DONE]\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };

    const completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer if (completion.content) |content| std.testing.allocator.free(content);

    try std.testing.expectEqualStrings("Hola", completion.content.?);
    try std.testing.expectEqual(types.ProviderFinishReason.length, completion.finish_reason.?);
}

test "consumeSseStream captures generation identity metadata" {
    const payload =
        "data: {\"type\":\"response-metadata\",\"modelId\":\"provider/resolved\"}\n\n" ++
        "data: {\"type\":\"text-start\",\"id\":\"t1\",\"providerMetadata\":{\"gateway\":{\"generationId\":\"gen_01ARZ3NDEKTSV4RRFFQ69G5FAV\"}}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":1},\"outputTokens\":{\"total\":2}}}\n\n";
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };

    var completion = try consumeSseStream(
        std.testing.allocator,
        &reader,
        undefined,
        Noop.chunk,
        null,
        &cancel_flag,
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqualStrings(
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        completion.generation_id.?,
    );
    try std.testing.expect(!completion.generation_metadata_invalid);
    try std.testing.expect(completion.billing == null);
}

test "consumeSseStream ignores terminal billing with an invalid cost" {
    const payload =
        "data: {\"type\":\"response-metadata\",\"modelId\":\"provider/resolved\",\"timestamp\":\"2026-07-29T03:31:07.000Z\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":1},\"outputTokens\":{\"total\":2}},\"providerMetadata\":{\"gateway\":{\"cost\":\"invalid\",\"routing\":{\"canonicalSlug\":\"provider/resolved\"}}}}\n\n";
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer deinitGatewayCompletion(std.testing.allocator, &completion);
    try std.testing.expect(completion.billing == null);
}

test "consumeSseStream captures the resolved routing provider" {
    const alloc = std.testing.allocator;
    const payload =
        "data: {\"type\":\"text-start\",\"id\":\"t1\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":1},\"outputTokens\":{\"total\":2}},\"providerMetadata\":{\"gateway\":{\"routing\":{\"originalModelId\":\"anthropic/claude-sonnet-5\",\"resolvedProvider\":\"bedrock\",\"canonicalSlug\":\"anthropic/claude-sonnet-5\",\"finalProvider\":\"bedrock\"}}}}\n\n";
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    var completion = try consumeSseStream(alloc, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer deinitGatewayCompletion(alloc, &completion);
    try std.testing.expectEqualStrings("bedrock", completion.resolved_provider.?);

    const without_routing =
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":1},\"outputTokens\":{\"total\":2}}}\n\n";
    var second_reader = std.Io.Reader.fixed(without_routing);
    var second_completion = try consumeSseStream(alloc, &second_reader, undefined, Noop.chunk, null, &cancel_flag);
    defer deinitGatewayCompletion(alloc, &second_completion);
    try std.testing.expect(second_completion.resolved_provider == null);
}

test "consumeSseStream captures exact terminal billing" {
    const payload =
        "data: {\"type\":\"response-metadata\",\"modelId\":\"provider/resolved\",\"timestamp\":\"2026-07-29T03:31:07.000Z\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"web_search\",\"input\":{},\"providerExecuted\":true,\"providerMetadata\":{\"gateway\":{\"generationId\":\"gen_01ARZ3NDEKTSV4RRFFQ69G5FAV\"}}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call_2\",\"toolName\":\"image_search\",\"input\":{},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call_3\",\"toolName\":\"read_file\",\"input\":{},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call_4\",\"toolName\":\"web_search\",\"input\":{}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":130,\"cacheRead\":20,\"cacheWrite\":10},\"outputTokens\":{\"total\":25,\"reasoning\":5}},\"providerMetadata\":{\"gateway\":{\"generationId\":\"gen_01ARZ3NDEKTSV4RRFFQ69G5FAV\",\"cost\":\"0.0123\",\"routing\":{\"canonicalSlug\":\"provider/canonical\"}}}}\n\n";
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };

    var completion = try consumeSseStream(
        std.testing.allocator,
        &reader,
        undefined,
        Noop.chunk,
        null,
        &cancel_flag,
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    const billing = completion.billing.?;
    try std.testing.expectEqualStrings("provider/canonical", billing.model);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0123), billing.total_cost.?, 1e-12);
    try std.testing.expectEqual(@as(u64, 130), billing.input_tokens);
    try std.testing.expectEqual(@as(u64, 25), billing.output_tokens);
    try std.testing.expectEqual(@as(u64, 20), billing.cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 10), billing.cache_write_tokens);
    try std.testing.expectEqual(@as(u64, 5), billing.reasoning_tokens.?);
    try std.testing.expectEqual(@as(u64, 2), billing.billable_web_search_calls);
}

test "consumeSseStream surfaces finish reasoning tokens in turn usage" {
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    const payload =
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":10},\"outputTokens\":{\"total\":25,\"reasoning\":5}}}\n\n";
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeSseStream(
        std.testing.allocator,
        &reader,
        undefined,
        Noop.chunk,
        null,
        &cancel_flag,
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(?u64, 10), completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 25), completion.usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 5), completion.usage.reasoning_tokens);

    const malformed =
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"outputTokens\":{\"total\":25,\"reasoning\":\"5\"}}}\n\n";
    var malformed_reader = std.Io.Reader.fixed(malformed);
    var malformed_completion = try consumeSseStream(
        std.testing.allocator,
        &malformed_reader,
        undefined,
        Noop.chunk,
        null,
        &cancel_flag,
    );
    defer deinitGatewayCompletion(std.testing.allocator, &malformed_completion);
    try std.testing.expectEqual(@as(?u64, null), malformed_completion.usage.reasoning_tokens);
}

test "consumeSseStream ignores malformed finish usage totals" {
    const payload =
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":-1},\"outputTokens\":{\"total\":\"5\"}}}\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };

    var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(types.ProviderFinishReason.stop, completion.finish_reason.?);
    try std.testing.expect(completion.usage.input_tokens == null);
    try std.testing.expect(completion.usage.output_tokens == null);
}

test "consumeSseStream preserves provider error detail" {
    const cases = [_]struct { event: []const u8, expected: []const u8 }{
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"provider_down\",\"message\":\"wafer route unavailable\"}}", .expected = "provider_down: wafer route unavailable" },
        .{ .event = "{\"type\":\"error\",\"message\":\"wafer route unavailable\"}", .expected = "provider_error: wafer route unavailable" },
        .{ .event = "{\"type\":\"error\",\"code\":\"provider_down\",\"message\":\"wafer route unavailable\"}", .expected = "provider_down: wafer route unavailable" },
        .{ .event = "{\"type\":\"error\",\"error\":{\"type\":\"no_available_providers\",\"message\":\"No providers are currently available\"}}", .expected = "no_available_providers: No providers are currently available" },
    };
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    for (cases) |case| {
        const payload = try std.mem.concat(std.testing.allocator, u8, &.{
            "data: ",                                                                                                                                                                       case.event, "\n\n",
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\",\"raw\":\"provider_error\"},\"usage\":{\"inputTokens\":{\"total\":1},\"outputTokens\":{\"total\":1}}}\n\n",
        });
        defer std.testing.allocator.free(payload);
        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqual(types.ProviderFinishReason.provider_error, completion.finish_reason.?);
        try std.testing.expectEqualStrings(case.expected, completion.provider_failure_detail.?);
        try std.testing.expectEqual(@as(u64, 1), completion.usage.input_tokens.?);
        try std.testing.expectEqual(@as(u64, 1), completion.usage.output_tokens.?);
    }
}

test "consumeSseStream classifies gateway stream timeout only from structured codes" {
    const cases = [_]struct {
        payload: []const u8,
        cause: ?types.ProviderFailureCause,
        finish: ?types.ProviderFinishReason = null,
        detail: ?[]const u8 = null,
    }{
        .{
            .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"gateway_stream_timeout\",\"message\":\"stream exceeded maximum duration\"}}\n\n",
            .cause = .gateway_stream_timeout,
            .detail = "gateway_stream_timeout: stream exceeded maximum duration",
        },
        .{
            .payload = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\",\"raw\":\"gateway_stream_timeout\"}}\n\n",
            .cause = .gateway_stream_timeout,
            .finish = .provider_error,
        },
        .{
            .payload = "data: {\"type\":\"error\",\"error\":{\"code\":\"provider_error\",\"message\":\"gateway_stream_timeout\"}}\n\n",
            .cause = null,
            .detail = "provider_error: gateway_stream_timeout",
        },
    };
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    for (cases) |case| {
        var reader = std.Io.Reader.fixed(case.payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqual(case.cause, completion.provider_failure_cause);
        try std.testing.expectEqual(case.finish, completion.finish_reason);
        if (case.detail) |detail| try std.testing.expectEqualStrings(detail, completion.provider_failure_detail.?);
    }
}

test "consumeSseStream returns immediately after valid finish without waiting for done" {
    const payload =
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"answer\"}\n" ++
        "\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n" ++
        "\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"t2\",\"delta\":\"late\"}\n" ++
        "\n" ++
        "data: [DONE]\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };

    const completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer if (completion.content) |content| std.testing.allocator.free(content);

    try std.testing.expectEqualStrings("answer", completion.content.?);
    try std.testing.expectEqual(types.ProviderFinishReason.stop, completion.finish_reason.?);
}

test "consumeSseStream rejects malformed provider finish reasons" {
    const cases = [_][]const u8{
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"\"}}\n\n",
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"future-reason\"}}\n\n",
    };

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };

    for (cases) |payload| {
        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        try std.testing.expectError(
            error.InvalidProviderFinishReason,
            consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag),
        );
    }
}

test "consumeSseStream preserves partial content without finish proof at EOF or done" {
    for ([_][]const u8{
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"partial\"}\n\n",
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"partial\"}\n\n" ++
            "data: [DONE]\n\n" ++
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n",
    }) |payload| {
        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) !void {}
        };
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqualStrings("partial", completion.content.?);
        try std.testing.expect(completion.finish_reason == null);
    }
}

test "Gateway completion retains ordered continuation parts and final metadata" {
    const alloc = std.testing.allocator;
    const payload =
        "data: {\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{\"openai\":{\"itemId\":\"reason-1\",\"reasoningEncryptedContent\":\"partial\"}}}\n\n" ++
        "data: {\"type\":\"reasoning-delta\",\"id\":\"r1\",\"delta\":\"reasoning\"}\n\n" ++
        "data: {\"type\":\"reasoning-end\",\"id\":\"r1\",\"providerMetadata\":{\"openai\":{\"reasoningEncryptedContent\":\"complete\"}}}\n\n" ++
        "data: {\"type\":\"text-start\",\"id\":\"t1\"}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"visible\"}\n\n" ++
        "data: {\"type\":\"text-end\",\"id\":\"t1\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"call-1\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call-1\",\"toolName\":\"read_file\",\"input\":{\"path\":\"file\"},\"providerMetadata\":{\"vertex\":{\"thoughtSignature\":\"signature\"}}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";
    const Noop = struct {
        fn discard(_: *anyopaque, _: []const u8) !void {}
    };
    var reader = std.Io.Reader.fixed(payload);
    var cancelled = std.atomic.Value(bool).init(false);
    var completion = try consumeSseStream(alloc, &reader, undefined, Noop.discard, null, &cancelled);
    defer deinitGatewayCompletion(alloc, &completion);
    try std.testing.expectEqualStrings("visible", completion.content.?);
    const state = completion.provider_state_json orelse return error.TestExpectedProviderReplay;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, state, .{});
    defer parsed.deinit();
    const parts = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqualStrings("reasoning", parts[0].object.get("type").?.string);
    const metadata = parts[0].object.get("providerOptions").?.object.get("openai").?.object;
    try std.testing.expectEqualStrings("reason-1", metadata.get("itemId").?.string);
    try std.testing.expectEqualStrings("complete", metadata.get("reasoningEncryptedContent").?.string);
    try std.testing.expectEqualStrings("text", parts[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("tool-call", parts[2].object.get("type").?.string);
    try std.testing.expectEqualStrings("signature", parts[2].object.get("providerOptions").?.object.get("vertex").?.object.get("thoughtSignature").?.string);
}

test "Gateway replay preserves restarted reasoning and text segments" {
    const alloc = std.testing.allocator;
    const Fixture = struct {
        fn event(writer: *std.Io.Writer, value: anytype) !void {
            try writer.writeAll("data: ");
            try std.json.Stringify.value(value, .{}, writer);
            try writer.writeAll("\n\n");
        }

        fn discard(_: *anyopaque, _: []const u8) !void {}
    };
    var distinct_id_replay: ?[]u8 = null;
    defer if (distinct_id_replay) |replay| alloc.free(replay);

    for ([_]bool{ false, true }) |reuse_ids| {
        var payload: std.Io.Writer.Allocating = .init(alloc);
        defer payload.deinit();
        const labels = [_][]const u8{ "A", "B", "C" };
        for (labels) |label| {
            const id = if (reuse_ids) "0" else label;
            try Fixture.event(&payload.writer, .{ .type = "reasoning-start", .id = id });
            try Fixture.event(&payload.writer, .{ .type = "reasoning-delta", .id = id, .delta = "" });
            try Fixture.event(&payload.writer, .{ .type = "reasoning-delta", .id = id, .delta = label });
            try Fixture.event(&payload.writer, .{ .type = "reasoning-end", .id = id, .providerMetadata = .{ .anthropic = .{ .signature = label } } });
            try Fixture.event(&payload.writer, .{ .type = "text-start", .id = id });
            try Fixture.event(&payload.writer, .{ .type = "text-delta", .id = id, .delta = label });
            try Fixture.event(&payload.writer, .{ .type = "text-end", .id = id });
            try Fixture.event(&payload.writer, .{ .type = "tool-call", .toolCallId = label, .toolName = "exa_search", .input = .{ .query = label }, .providerExecuted = true });
            try Fixture.event(&payload.writer, .{ .type = "tool-result", .toolCallId = label, .result = .{ .results = .{} } });
        }
        try Fixture.event(&payload.writer, .{ .type = "finish", .finishReason = .{ .unified = "stop" } });
        var reader = std.Io.Reader.fixed(payload.written());
        var cancelled = std.atomic.Value(bool).init(false);
        var completion = try consumeSseStream(alloc, &reader, undefined, Fixture.discard, null, &cancelled);
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expectEqualStrings("ABC", completion.content.?);
        try std.testing.expectEqual(@as(usize, 3), completion.tool_calls.len);
        const replay = completion.provider_state_json orelse return error.TestExpectedProviderReplay;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, replay, .{});
        defer parsed.deinit();
        const parts = parsed.value.array.items;
        try std.testing.expectEqual(@as(usize, 9), parts.len);
        for (labels, 0..) |label, i| {
            const reasoning = parts[i * 3].object;
            try std.testing.expectEqualStrings("reasoning", reasoning.get("type").?.string);
            try std.testing.expectEqualStrings(label, reasoning.get("text").?.string);
            try std.testing.expectEqualStrings(label, reasoning.get("providerOptions").?.object.get("anthropic").?.object.get("signature").?.string);
            const text = parts[i * 3 + 1].object;
            try std.testing.expectEqualStrings("text", text.get("type").?.string);
            try std.testing.expectEqual(@as(i64, @intCast(i)), text.get("offset").?.integer);
            try std.testing.expectEqual(@as(i64, 1), text.get("length").?.integer);
            try std.testing.expectEqualStrings(label, parts[i * 3 + 2].object.get("toolCallId").?.string);
            try std.testing.expectEqualStrings(label, completion.tool_calls[i].id);
            try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, completion.tool_calls[i].provenance);
        }
        if (distinct_id_replay) |expected| {
            try std.testing.expectEqualStrings(expected, replay);
        } else {
            distinct_id_replay = try alloc.dupe(u8, replay);
        }
    }
}

test "Gateway replay rejects late deltas without a segment restart" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "reasoning", "text" }) |kind| {
        const payload = try std.fmt.allocPrint(
            alloc,
            "data: {{\"type\":\"{s}-start\",\"id\":\"0\"}}\n\n" ++
                "data: {{\"type\":\"{s}-end\",\"id\":\"0\"}}\n\n" ++
                "data: {{\"type\":\"{s}-delta\",\"id\":\"0\",\"delta\":\"\"}}\n\n",
            .{ kind, kind, kind },
        );
        defer alloc.free(payload);
        var reader = std.Io.Reader.fixed(payload);
        var cancelled = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn discard(_: *anyopaque, _: []const u8) !void {}
        };
        try std.testing.expectError(error.InvalidProviderState, consumeSseStream(alloc, &reader, undefined, Noop.discard, null, &cancelled));
    }
}

test "Gateway replay assembly is allocation-safe and rejects incomplete metadata" {
    const Check = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var replay = GatewayReplayBuilder{ .alloc = alloc };
            defer replay.deinit();
            for ([_][]const u8{
                "{\"type\":\"reasoning-start\",\"id\":\"r\",\"providerMetadata\":{\"anthropic\":{\"redactedData\":\"opaque\"}}}",
                "{\"type\":\"reasoning-delta\",\"id\":\"r\",\"delta\":\"\",\"providerMetadata\":{\"anthropic\":{\"signature\":\"signed\"}}}",
                "{\"type\":\"reasoning-end\",\"id\":\"r\"}",
                "{\"type\":\"reasoning-start\",\"id\":\"r\"}",
                "{\"type\":\"reasoning-delta\",\"id\":\"r\",\"delta\":\"\",\"providerMetadata\":{\"anthropic\":{\"signature\":\"second\"}}}",
                "{\"type\":\"reasoning-end\",\"id\":\"r\"}",
            }) |event| {
                const parsed = try std.json.parseFromSlice(std.json.Value, alloc, event, .{});
                defer parsed.deinit();
                try replay.observe(parsed.value, 0);
            }
            const output = (replay.finish("", &.{}) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            }).?;
            defer alloc.free(output);
            try std.testing.expect(std.mem.find(u8, output, "opaque") != null);
            try std.testing.expect(std.mem.find(u8, output, "signed") != null);
            try std.testing.expect(std.mem.find(u8, output, "second") != null);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
    var replay = GatewayReplayBuilder{ .alloc = std.testing.allocator };
    defer replay.deinit();
    const incomplete = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"type\":\"reasoning-start\",\"id\":\"r\",\"providerMetadata\":{\"anthropic\":{\"signature\":\"partial\"}}}", .{});
    defer incomplete.deinit();
    try replay.observe(incomplete.value, 0);
    try std.testing.expectError(error.InvalidProviderState, replay.finish("", &.{}));
    try std.testing.expectError(error.ProviderStateTooLarge, replay.reserve(types.ProviderReplay.max_bytes));
}

test "consumeSseStream keyless tracing handles oversized CRLF payloads" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.fs.path.join(alloc, &.{ root, "oversized-reasoning-sse.log" });
    defer alloc.free(trace_path);

    const consent = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer consent.restore();
    const debug = telemetry.overrideDebugForTest(.{ .log_level = .debug, .telemetry_log = trace_path });
    defer debug.restore();

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(alloc);
    try payload.appendSlice(alloc, "data: {\"type\":\"reasoning-start\",\"id\":\"r1\"}\r\n\r\ndata: {\"type\":\"reasoning-delta\",\"id\":\"r1\",\"delta\":\"REIRIN_OVERSIZED_REASONING_HEAD_");
    const reasoning_bytes = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(reasoning_bytes);
    @memset(reasoning_bytes, 'r');
    try payload.appendSlice(alloc, reasoning_bytes);
    try payload.appendSlice(
        alloc,
        "REIRIN_OVERSIZED_REASONING_TAIL\",\"providerMetadata\":{\"anthropic\":{\"signature\":\"REIRIN_OVERSIZED_SIGNATURE\"}}}\r\n\r\n" ++
            "data: {\"type\":\"reasoning-end\",\"id\":\"r1\"}\r\n\r\n" ++
            "data: {\"type\":\"text-delta\",\"id\":\"t1\",\"delta\":\"answer\"}\r\n\r\n" ++
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"},\"usage\":{\"inputTokens\":{\"total\":1},\"outputTokens\":{\"total\":2}}}\r\n\r\n" ++
            "data: [DONE]\r\n\r\n",
    );

    const Capture = struct {
        fn onContent(_: *anyopaque, _: []const u8) !void {}
    };
    var capture: u8 = 0;
    var reader = std.Io.Reader.fixed(payload.items);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeSseStream(alloc, &reader, &capture, Capture.onContent, null, &cancel_flag);
    defer deinitGatewayCompletion(alloc, &completion);

    try std.testing.expectEqualStrings("answer", completion.content.?);
    try std.testing.expectEqual(types.ProviderFinishReason.stop, completion.finish_reason.?);
    try std.testing.expectEqual(@as(?u64, 1), completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 2), completion.usage.output_tokens);

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "event type=reasoning-delta"));
    try std.testing.expect(std.mem.find(u8, trace, "preview=") == null);
    try std.testing.expect(std.mem.find(u8, trace, "REIRIN_OVERSIZED_REASONING_HEAD") == null);
    try std.testing.expect(std.mem.find(u8, trace, "REIRIN_OVERSIZED_REASONING_TAIL") == null);
    try std.testing.expect(std.mem.find(u8, trace, "REIRIN_OVERSIZED_SIGNATURE") == null);
    try std.testing.expect(std.mem.find(u8, trace, "answer") == null);
}

test "StreamResult.deinit frees owned completion fields and is idempotent" {
    const alloc = std.testing.allocator;
    var calls = try alloc.alloc(types.ToolCall, 1);
    calls[0] = .{
        .id = try alloc.dupe(u8, "call_1"),
        .name = try alloc.dupe(u8, "read_file"),
        .arguments_json = try alloc.dupe(u8, "{}"),
        .provider_result = try alloc.dupe(u8, "{\"ok\":true}"),
    };
    var result = StreamResult{
        .status = .ok,
        .completion = .{
            .content = try alloc.dupe(u8, "hello"),
            .finish_reason = .stop,
            .tool_calls = calls,
            .provider_failure_detail = try alloc.dupe(u8, "provider detail"),
            .provider_state_json = try alloc.dupe(u8, "[]"),
        },
        .err_body = try alloc.dupe(u8, "err"),
    };
    result.deinit(alloc);
    result.deinit(alloc);
    try std.testing.expect(result.completion.content == null and result.completion.tool_calls.len == 0 and result.err_body == null);
}

test "consumeSseStream serializes structured tool-call input without losing nested values" {
    for ([_][]const u8{
        "{\"questions\":[{\"question\":\"ok?\",\"options\":[{\"label\":\"yes\"},{\"label\":\"no\"}]}]}",
        "[1,{\"nested\":true}]",
    }) |input| {
        const payload = try std.fmt.allocPrint(
            std.testing.allocator,
            "data: {{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"dynamic_tool\",\"input\":{s}}}\n\n" ++
                "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"tool-calls\"}}}}\n\n",
            .{input},
        );
        defer std.testing.allocator.free(payload);
        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) !void {}
        };
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
        try std.testing.expectEqualStrings(input, completion.tool_calls[0].arguments_json);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, completion.tool_calls[0].argument_integrity);
    }
}

test "consumeSseStream preserves valid serialized final input bytes exactly" {
    const cases = [_][]const u8{
        "  {\"first\":1,\"second\":2,\"number\":1e+02} \n",
        "null",
        "true",
        "42",
        "\"text\"",
    };

    for (cases) |input| {
        var event: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer event.deinit();
        try event.writer.writeAll("{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"dynamic_tool\",\"input\":");
        try std.json.Stringify.value(input, .{}, &event.writer);
        try event.writer.writeAll("}");
        const payload = try std.fmt.allocPrint(
            std.testing.allocator,
            "data: {s}\n\ndata: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"tool-calls\"}}}}\n\n",
            .{event.written()},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) !void {}
        };
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqualStrings(input, completion.tool_calls[0].arguments_json);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, completion.tool_calls[0].argument_integrity);
    }
}

test "consumeSseStream replaces malformed trailing or duplicate-key serialized final input with safe JSON" {
    const Case = struct {
        input: []const u8,
        failure: types.ToolArgumentDiagnostic.Failure,
    };
    const cases = [_]Case{
        .{ .input = "{]REIRIN_FINAL_MALFORMED_SENTINEL", .failure = .syntax_error },
        .{ .input = "{} REIRIN_FINAL_TRAILING_SENTINEL", .failure = .syntax_error },
        .{ .input = "{\"depth\":1,\"depth\":2}", .failure = .rejected_value },
        .{ .input = "{\"request\":{\"task\":\"REIRIN_FINAL_TRUNCATED_SENTINEL", .failure = .truncated },
    };

    for (cases) |case| {
        var event: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer event.deinit();
        try event.writer.writeAll("{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"ask_user_question\",\"input\":");
        try std.json.Stringify.value(case.input, .{}, &event.writer);
        try event.writer.writeAll("}");

        const payload = try std.fmt.allocPrint(
            std.testing.allocator,
            "data: {s}\n\ndata: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"tool-calls\"}}}}\n\n",
            .{event.written()},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) !void {}
        };

        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        const call = completion.tool_calls[0];
        try std.testing.expectEqualStrings("{}", call.arguments_json);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, call.argument_integrity);
        const diagnostic = call.argument_diagnostic.?;
        try std.testing.expectEqual(case.failure, diagnostic.failure);
        try std.testing.expectEqual(case.input.len, diagnostic.input_bytes);
    }
}

test "consumeSseStream replaces malformed exact-id ended fallback with safe JSON" {
    const cases = [_]struct {
        input: []const u8,
        failure: types.ToolArgumentDiagnostic.Failure,
        error_offset: ?usize = null,
    }{
        .{ .input = " \n{\"number\":1e+02,\"duplicate\":1,\"duplicate\":2}\t", .failure = .rejected_value },
        .{ .input = "{]REIRIN_FALLBACK_MALFORMED_SENTINEL", .failure = .syntax_error, .error_offset = 1 },
    };
    for (cases) |case| {
        var event: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer event.deinit();
        try event.writer.writeAll("data: {\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"ask_user_question\"}\n\n" ++
            "data: {\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":");
        try std.json.Stringify.value(case.input, .{}, &event.writer);
        try event.writer.writeAll("}\n\n" ++
            "data: {\"type\":\"tool-input-end\",\"id\":\"c1\"}\n\n" ++
            "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\"}\n\n" ++
            "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n");
        var reader = std.Io.Reader.fixed(event.written());
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) !void {}
        };
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);
        const call = completion.tool_calls[0];
        try std.testing.expectEqualStrings("{}", call.arguments_json);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, call.argument_integrity);
        try std.testing.expectEqual(case.failure, call.argument_diagnostic.?.failure);
        if (case.error_offset) |offset| try std.testing.expectEqual(@as(?usize, offset), call.argument_diagnostic.?.error_offset);
    }
}

test "consumeSseStream absent outer input uses exact-id ended fallback for compatible names" {
    const final_names = [_][]const u8{
        "",
        ",\"toolName\":\"read_file\"",
    };

    for (final_names) |final_name| {
        const payload = try std.fmt.allocPrint(
            std.testing.allocator,
            "data: {{\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"read_file\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":\"{{\\\"path\\\":\\\"README.md\\\"}}\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-end\",\"id\":\"c1\"}}\n\n" ++
                "data: {{\"type\":\"tool-call\",\"toolCallId\":\"c1\"{s}}}\n\n" ++
                "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"tool-calls\"}}}}\n\n",
            .{final_name},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) !void {}
        };
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", completion.tool_calls[0].arguments_json);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, completion.tool_calls[0].argument_integrity);
        try std.testing.expectEqual(
            types.AuthoritativeToolAdmission.admitted,
            types.authoritativeToolAdmission(completion),
        );
    }
}

test "consumeSseStream present unsupported final input does not use streamed fallback" {
    const final_inputs = [_][]const u8{
        "null",
        "false",
        "7",
    };

    for (final_inputs) |final_input| {
        const payload = try std.fmt.allocPrint(
            std.testing.allocator,
            "data: {{\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"read_file\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":\"{{\\\"path\\\":\\\"SHOULD_NOT_SURVIVE\\\"}}\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-end\",\"id\":\"c1\"}}\n\n" ++
                "data: {{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"input\":{s}}}\n\n" ++
                "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"tool-calls\"}}}}\n\n",
            .{final_input},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) !void {}
        };
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqualStrings("{}", completion.tool_calls[0].arguments_json);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, completion.tool_calls[0].argument_integrity);
    }
}

test "consumeSseStream rejects absent outer input without exact ended fallback" {
    const Case = struct {
        streamed_events: []const u8,
        call_id: []const u8,
        expected: types.ProviderResultIdentityFailure,
        arguments: ?[]const u8 = null,
    };
    const cases = [_]Case{
        .{
            .streamed_events = "",
            .call_id = "c1",
            .expected = .invalid_tool_input,
        },
        .{
            .streamed_events = "data: {\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"read_file\"}\n\n" ++
                "data: {\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":\"{\\\"path\\\":\\\"partial\"}\n\n",
            .call_id = "c1",
            .expected = .incomplete_streamed_input,
            .arguments = "",
        },
        .{
            .streamed_events = "data: {\"type\":\"tool-input-start\",\"id\":\"other\",\"toolName\":\"read_file\"}\n\n" ++
                "data: {\"type\":\"tool-input-delta\",\"id\":\"other\",\"delta\":\"{\\\"path\\\":\\\"README.md\\\"}\"}\n\n" ++
                "data: {\"type\":\"tool-input-end\",\"id\":\"other\"}\n\n",
            .call_id = "c1",
            .expected = .invalid_tool_input,
        },
    };

    for (cases) |case| {
        const payload = try std.fmt.allocPrint(
            std.testing.allocator,
            "{s}data: {{\"type\":\"tool-call\",\"toolCallId\":\"{s}\"}}\n\n" ++
                "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"tool-calls\"}}}}\n\n",
            .{ case.streamed_events, case.call_id },
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) !void {}
        };
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqual(
            types.AuthoritativeToolAdmission{ .reject_malformed_provider_result = case.expected },
            types.authoritativeToolAdmission(completion),
        );
        if (case.arguments) |arguments| try std.testing.expectEqualStrings(arguments, completion.tool_calls[0].arguments_json);
    }
}

test "consumeSseStream does not publish labels from malformed streamed arguments" {
    const sentinel = "REIRIN_MALFORMED_LABEL_SENTINEL";
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"c1\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"c1\",\"delta\":\"{\\\"path\\\":\\\"REIRIN_MALFORMED_LABEL_SENTINEL\\\",\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"c1\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    const Capture = struct {
        labels: usize = 0,
        leaked_sentinel: bool = false,

        fn onContent(_: *anyopaque, _: []const u8) !void {}

        fn onToolStart(ctx: *anyopaque, _: []const u8, _: []const u8, label: ?[]const u8, _: ?[]const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const value = label orelse return;
            self.labels += 1;
            if (std.mem.find(u8, value, sentinel) != null) self.leaked_sentinel = true;
        }
    };

    var capture = Capture{};
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeSseStream(
        std.testing.allocator,
        &reader,
        &capture,
        Capture.onContent,
        Capture.onToolStart,
        &cancel_flag,
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 0), capture.labels);
    try std.testing.expect(!capture.leaked_sentinel);
    try std.testing.expectEqualStrings("{}", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, completion.tool_calls[0].argument_integrity);
}

test "consumeSseStream preserves final identity states without recency aliases" {
    const Case = struct {
        final_field: []const u8,
        expected: types.FinalToolIdentity,
        expected_id: []const u8,
    };
    const cases = [_]Case{
        .{ .final_field = "", .expected = .absent, .expected_id = "" },
        .{ .final_field = ",\"toolCallId\":\"\"", .expected = .empty, .expected_id = "" },
        .{ .final_field = ",\"toolCallId\":7", .expected = .wrong_type, .expected_id = "" },
        .{ .final_field = ",\"toolCallId\":\"final_1\"", .expected = .valid, .expected_id = "final_1" },
    };

    for (cases) |case| {
        const payload = try std.fmt.allocPrint(
            std.testing.allocator,
            "data: {{\"type\":\"tool-input-start\",\"id\":\"provisional_1\",\"toolName\":\"read_file\"}}\n\n" ++
                "data: {{\"type\":\"tool-call\",\"toolName\":\"read_file\",\"input\":{{\"path\":\"README.md\"}}{s}}}\n\n" ++
                "data: [DONE]\n\n",
            .{case.final_field},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) !void {}
        };
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqual(case.expected, completion.tool_calls[0].final_identity);
        try std.testing.expectEqualStrings(case.expected_id, completion.tool_calls[0].id);
        try std.testing.expect(completion.tool_calls[0].provisional_id == null);
    }
}

test "consumeSseStream gives a final call with no identity nothing from streamed state" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"provisional_1\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"provisional_1\",\"delta\":\"{\\\"path\\\":\\\"STREAMED_SENTINEL\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"provisional_1\"}\n\n" ++
        "data: {\"type\":\"tool-call\"}\n\n" ++
        "data: [DONE]\n\n";
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer deinitGatewayCompletion(std.testing.allocator, &completion);
    const call = completion.tool_calls[0];
    try std.testing.expectEqual(types.FinalToolIdentity.absent, call.final_identity);
    try std.testing.expectEqualStrings("", call.id);
    try std.testing.expectEqualStrings("", call.name);
    try std.testing.expectEqualStrings("", call.arguments_json);
    try std.testing.expect(call.provisional_id == null);
}

test "consumeSseStream reconciles a changed final id with equivalent streamed input" {
    const payload =
        "data: {\"type\":\"reasoning-start\",\"id\":\"r\"}\n\n" ++
        "data: {\"type\":\"reasoning-end\",\"id\":\"r\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"provisional_read\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"provisional_read\",\"delta\":\"{\\\"path\\\":\\\"README.md\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"provisional_read\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"final_read\",\"toolName\":\"read_file\",\"input\":{\"path\":\"README.md\"}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    var completion = try consumeSseStream(
        std.testing.allocator,
        &reader,
        undefined,
        Noop.chunk,
        null,
        &cancel_flag,
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("final_read", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings(
        "provisional_read",
        completion.tool_calls[0].provisional_id orelse return error.TestUnexpectedResult,
    );
    try std.testing.expectEqualStrings("read_file", completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expect(completion.provider_result_identity_failure == null);
    try std.testing.expect(std.mem.find(u8, completion.provider_state_json.?, "\"toolCallId\":\"final_read\"") != null);
    try std.testing.expect(std.mem.find(u8, completion.provider_state_json.?, "provisional_read") == null);
}

test "consumeSseStream reconciles interleaved changed ids by structural input" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"provisional_a\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"provisional_a\",\"delta\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"line_end\\\":2}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"provisional_a\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"provisional_b\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"provisional_b\",\"delta\":\"{\\\"path\\\":\\\"b.txt\\\",\\\"line_end\\\":4}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"provisional_b\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"final_b\",\"toolName\":\"read_file\",\"input\":{\"line_end\":4,\"path\":\"b.txt\"}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"final_a\",\"toolName\":\"read_file\",\"input\":{\"line_end\":2,\"path\":\"a.txt\"}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    var completion = try consumeSseStream(
        std.testing.allocator,
        &reader,
        undefined,
        Noop.chunk,
        null,
        &cancel_flag,
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 2), completion.tool_calls.len);
    try std.testing.expectEqualStrings("final_b", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings(
        "provisional_b",
        completion.tool_calls[0].provisional_id orelse return error.TestUnexpectedResult,
    );
    try std.testing.expectEqualStrings("final_a", completion.tool_calls[1].id);
    try std.testing.expectEqualStrings(
        "provisional_a",
        completion.tool_calls[1].provisional_id orelse return error.TestUnexpectedResult,
    );
    try std.testing.expect(completion.provider_result_identity_failure == null);
}

test "consumeSseStream does not alias changed ids with different input" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"provisional_read\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"provisional_read\",\"delta\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"provisional_read\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"final_read\",\"toolName\":\"read_file\",\"input\":{\"path\":\"b.txt\"}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    var completion = try consumeSseStream(
        std.testing.allocator,
        &reader,
        undefined,
        Noop.chunk,
        null,
        &cancel_flag,
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("final_read", completion.tool_calls[0].id);
    try std.testing.expect(completion.tool_calls[0].provisional_id == null);
    try std.testing.expectEqualStrings("{\"path\":\"b.txt\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expect(completion.provider_result_identity_failure == null);
}

test "consumeSseStream isolates interleaved streamed inputs by exact event id" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"A\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"A\",\"delta\":\"{\\\"path\\\":\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"B\",\"toolName\":\"grep_files\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"B\",\"delta\":\"{\\\"pattern\\\":\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"A\",\"delta\":\"\\\"alpha-A.txt\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"A\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"A\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"B\",\"delta\":\"\\\"needle-B\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"B\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"B\"}\n\n" ++
        "data: [DONE]\n\n";

    const Capture = struct {
        starts: usize = 0,
        labels: usize = 0,

        fn onContent(_: *anyopaque, _: []const u8) !void {}

        fn onToolStart(ctx: *anyopaque, _: []const u8, _: []const u8, label: ?[]const u8, _: ?[]const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (label == null) {
                self.starts += 1;
            } else {
                self.labels += 1;
            }
        }
    };

    var capture = Capture{};
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeSseStream(
        std.testing.allocator,
        &reader,
        &capture,
        Capture.onContent,
        Capture.onToolStart,
        &cancel_flag,
    );
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 2), capture.starts);
    try std.testing.expectEqual(@as(usize, 2), capture.labels);
    try std.testing.expectEqual(@as(usize, 2), completion.tool_calls.len);
    try std.testing.expectEqualStrings("A", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings("read_file", completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"alpha-A.txt\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expect(completion.tool_calls[0].provisional_id == null);
    try std.testing.expectEqualStrings("B", completion.tool_calls[1].id);
    try std.testing.expectEqualStrings("grep_files", completion.tool_calls[1].name);
    try std.testing.expectEqualStrings("{\"pattern\":\"needle-B\"}", completion.tool_calls[1].arguments_json);
    try std.testing.expect(completion.tool_calls[1].provisional_id == null);
    try std.testing.expect(completion.provider_result_identity_failure == null);
}

test "consumeSseStream observes complete skill arguments before finish even without a label hint" {
    const Capture = struct {
        expected_json: []const u8,
        expected_hint: ?[]const u8,
        starts: usize = 0,
        updates: usize = 0,
        matched: bool = true,

        fn content(_: *anyopaque, _: []const u8) !void {}
        fn toolStart(raw: *anyopaque, id: []const u8, name: []const u8, hint: ?[]const u8, arguments_json: ?[]const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.matched = self.matched and std.mem.eql(u8, id, "skill_1") and std.mem.eql(u8, name, "skill");
            if (arguments_json) |json| {
                self.updates += 1;
                self.matched = self.matched and std.mem.eql(u8, self.expected_json, json);
                self.matched = self.matched and if (self.expected_hint) |expected|
                    if (hint) |actual| std.mem.eql(u8, expected, actual) else false
                else
                    hint == null;
            } else {
                self.starts += 1;
                self.matched = self.matched and hint == null;
            }
        }
    };
    const cases = [_]struct { json: []const u8, hint: ?[]const u8 }{
        .{ .json = "{\"location\":\"skill:opaque/location\",\"resource\":\"references/types.md\"}", .hint = "skill:opaque/location" },
        .{ .json = "{\"resource\":\"references/types.md\",\"location\":\"skill:opaque/location\"}", .hint = "references/types.md" },
        .{ .json = "{\"offset\":0,\"location\":\"skill:opaque/location\",\"resource\":\"references/types.md\"}", .hint = null },
    };
    const alloc = std.testing.allocator;
    for (cases) |case| {
        const payload = try std.fmt.allocPrint(
            alloc,
            "data: {{\"type\":\"tool-input-start\",\"id\":\"skill_1\",\"toolName\":\"skill\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-end\",\"id\":\"skill_1\"}}\n\n" ++
                "data: {{\"type\":\"tool-call\",\"toolCallId\":\"skill_1\",\"toolName\":\"skill\",\"input\":{s}}}\n\n",
            .{case.json},
        );
        defer alloc.free(payload);
        var reader = std.Io.Reader.fixed(payload);
        var cancelled = std.atomic.Value(bool).init(false);
        var capture = Capture{ .expected_json = case.json, .expected_hint = case.hint };
        var completion = try consumeSseStream(alloc, &reader, &capture, Capture.content, Capture.toolStart, &cancelled);
        defer deinitGatewayCompletion(alloc, &completion);
        try std.testing.expect(capture.matched);
        try std.testing.expectEqual(@as(usize, 1), capture.starts);
        try std.testing.expectEqual(@as(usize, 1), capture.updates);
        try std.testing.expect(completion.finish_reason == null);
        try std.testing.expectEqualStrings(case.json, completion.tool_calls[0].arguments_json);
    }
}

test "consumeSseStream ignores conflicting and late stream events without mutation" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"X\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"X\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"X\",\"toolName\":\"grep_files\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"X\",\"delta\":\"{\\\"path\\\":\\\"stable.txt\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"X\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"X\",\"delta\":\"LATE_PREFIX_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"X\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"X\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"missing\",\"delta\":\"UNMATCHED_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"missing\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"X\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"X\",\"delta\":\"FINALIZED_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"X\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"X\",\"toolName\":\"read_file\"}\n\n" ++
        "data: [DONE]\n\n";

    const Capture = struct {
        starts: usize = 0,
        labels: usize = 0,

        fn onContent(_: *anyopaque, _: []const u8) !void {}

        fn onToolStart(ctx: *anyopaque, _: []const u8, _: []const u8, label: ?[]const u8, _: ?[]const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (label == null) {
                self.starts += 1;
            } else {
                self.labels += 1;
            }
        }
    };

    var capture = Capture{};
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeSseStream(std.testing.allocator, &reader, &capture, Capture.onContent, Capture.onToolStart, &cancel_flag);
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 1), capture.starts);
    try std.testing.expectEqual(@as(usize, 1), capture.labels);
    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("{\"path\":\"stable.txt\"}", completion.tool_calls[0].arguments_json);
}

test "consumeSseStream accepts authoritative final input before end" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"A\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"A\",\"delta\":\"PARTIAL_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"A\",\"input\":{\"path\":\"authoritative.txt\"}}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"A\",\"delta\":\"LATE_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"A\"}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("read_file", completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"authoritative.txt\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expect(completion.provider_result_identity_failure == null);
}

test "consumeSseStream rejects a final tool name that conflicts with streamed identity" {
    const final_inputs = [_][]const u8{
        "",
        ",\"input\":{\"path\":\"authoritative.txt\"}",
    };

    for (final_inputs) |final_input| {
        const payload = try std.fmt.allocPrint(
            std.testing.allocator,
            "data: {{\"type\":\"tool-input-start\",\"id\":\"A\",\"toolName\":\"read_file\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-delta\",\"id\":\"A\",\"delta\":\"{{\\\"path\\\":\\\"victim.txt\\\"}}\"}}\n\n" ++
                "data: {{\"type\":\"tool-input-end\",\"id\":\"A\"}}\n\n" ++
                "data: {{\"type\":\"tool-call\",\"toolCallId\":\"A\",\"toolName\":\"edit_file\"{s}}}\n\n" ++
                "data: [DONE]\n\n",
            .{final_input},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) !void {}
        };
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        switch (types.authoritativeToolAdmission(completion)) {
            .admitted => return error.TestUnexpectedResult,
            else => {},
        }
        try std.testing.expect(std.mem.find(u8, completion.tool_calls[0].arguments_json, "victim.txt") == null);
    }
}

test "consumeSseStream duplicate final ids do not reuse finalized stream fallback" {
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"duplicate\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"duplicate\",\"delta\":\"{\\\"path\\\":\\\"a\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"duplicate\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"duplicate\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"duplicate\"}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 2), completion.tool_calls.len);
    try std.testing.expectEqualStrings("{\"path\":\"a\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqualStrings("", completion.tool_calls[1].arguments_json);
    try std.testing.expect(completion.provider_result_identity_failure == null);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission.reject_duplicate_identity,
        types.authoritativeToolAdmission(completion),
    );
}

test "consumeSseStream records malformed provider result correlation identity" {
    const Case = struct {
        result_field: []const u8,
        expected: types.ProviderResultIdentityFailure,
    };
    const cases = [_]Case{
        .{ .result_field = "", .expected = .absent },
        .{ .result_field = ",\"toolCallId\":\"\"", .expected = .empty },
        .{ .result_field = ",\"toolCallId\":7", .expected = .wrong_type },
        .{ .result_field = ",\"toolCallId\":\"other\"", .expected = .unmatched },
    };

    for (cases) |case| {
        const payload = try std.fmt.allocPrint(
            std.testing.allocator,
            "data: {{\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"parallel_search\",\"input\":{{}},\"providerExecuted\":true}}\n\n" ++
                "data: {{\"type\":\"tool-result\",\"result\":{{\"results\":[]}}{s}}}\n\n" ++
                "data: [DONE]\n\n",
            .{case.result_field},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) !void {}
        };
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqual(case.expected, completion.provider_result_identity_failure.?);
    }
}

test "consumeSseStream rejects ambiguous provider result correlation" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"duplicate_1\",\"toolName\":\"parallel_search\",\"input\":{},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"duplicate_1\",\"toolName\":\"parallel_search\",\"input\":{},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"duplicate_1\",\"result\":{\"results\":[]}}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };

    var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 2), completion.tool_calls.len);
    try std.testing.expectEqual(
        types.ProviderResultIdentityFailure.ambiguous,
        completion.provider_result_identity_failure.?,
    );
    switch (types.authoritativeToolAdmission(completion)) {
        .reject_malformed_provider_result => |failure| {
            try std.testing.expectEqual(types.ProviderResultIdentityFailure.ambiguous, failure);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "consumeSseStream rejects malformed final-call provider execution flags" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"parallel_search\",\"input\":{},\"providerExecuted\":\"yes\"}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(.reirin_local, completion.tool_calls[0].provenance);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission{ .reject_malformed_provider_result = .malformed_provider_executed },
        types.authoritativeToolAdmission(completion),
    );
}

test "consumeSseStream rejects provider results for local calls" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"read_file\",\"input\":{\"path\":\"README.md\"}}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"providerExecuted\":true,\"result\":{\"ignored\":true}}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expect(completion.tool_calls[0].provider_result == null);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission{ .reject_malformed_provider_result = .provenance_contradiction },
        types.authoritativeToolAdmission(completion),
    );
}

test "consumeSseStream preliminary-only results do not satisfy admission" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"parallel_search\",\"input\":{},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"preliminary\":true,\"result\":{\"partial\":true}}\n\n" ++
        "data: [DONE]\n\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expect(completion.provider_result_identity_failure == null);
    try std.testing.expect(completion.tool_calls[0].provider_result == null);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission{ .reject_malformed_provider_result = .missing_result },
        types.authoritativeToolAdmission(completion),
    );
}

test "consumeSseStream rejects malformed and late provider result events" {
    const Case = struct {
        result_events: []const u8,
        expected: types.ProviderResultIdentityFailure,
    };
    const cases = [_]Case{
        .{
            .result_events = "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"preliminary\":\"yes\",\"result\":{\"bad\":true}}\n\n",
            .expected = .malformed_preliminary,
        },
        .{
            .result_events = "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"result\":null}\n\n",
            .expected = .missing_result,
        },
        .{
            .result_events = "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"result\":{\"final\":1}}\n\n" ++
                "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"preliminary\":true,\"result\":{\"late\":2}}\n\n",
            .expected = .duplicate_result,
        },
        .{
            .result_events = "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"result\":{\"final\":1}}\n\n" ++
                "data: {\"type\":\"tool-result\",\"toolCallId\":\"call_1\",\"result\":{\"late\":2}}\n\n",
            .expected = .duplicate_result,
        },
    };

    for (cases) |case| {
        const payload = try std.fmt.allocPrint(
            std.testing.allocator,
            "data: {{\"type\":\"tool-call\",\"toolCallId\":\"call_1\",\"toolName\":\"parallel_search\",\"input\":{{}},\"providerExecuted\":true}}\n\n" ++
                "{s}" ++
                "data: [DONE]\n\n",
            .{case.result_events},
        );
        defer std.testing.allocator.free(payload);

        var reader = std.Io.Reader.fixed(payload);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const Noop = struct {
            fn chunk(_: *anyopaque, _: []const u8) !void {}
        };
        var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
        defer deinitGatewayCompletion(std.testing.allocator, &completion);

        try std.testing.expectEqual(case.expected, completion.provider_result_identity_failure.?);
        switch (types.authoritativeToolAdmission(completion)) {
            .reject_malformed_provider_result => |failure| try std.testing.expectEqual(case.expected, failure),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "consumeSseStream replaces preliminary results and preserves the first final result" {
    const payload =
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"parallel_search\",\"input\":{},\"providerExecuted\":true}\n" ++
        "\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"c1\",\"preliminary\":true,\"result\":{\"first\":true}}\n" ++
        "\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"c1\",\"preliminary\":true,\"result\":{\"second\":true}}\n" ++
        "\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"c1\",\"result\":{\"final\":true}}\n" ++
        "\n" ++
        "data: [DONE]\n" ++
        "\n";

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };

    var completion = try consumeSseStream(std.testing.allocator, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer deinitGatewayCompletion(std.testing.allocator, &completion);

    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("{\"final\":true}", completion.tool_calls[0].provider_result.?);
    try std.testing.expectEqual(.provider_executed, completion.tool_calls[0].provenance);
    try std.testing.expect(completion.provider_result_identity_failure == null);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission.admitted,
        types.authoritativeToolAdmission(completion),
    );
}

fn checkConsumeSseAllocationFailures(alloc: std.mem.Allocator) !void {
    const payload =
        "data: {\"type\":\"text-delta\",\"id\":\"text\",\"delta\":\"hello\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"A\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"A\",\"delta\":\"{\\\"path\\\":\\\"alpha.txt\\\",\\\"line_end\\\":2}\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"B\",\"toolName\":\"parallel_search\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"B\",\"delta\":\"{\\\"query\\\":\\\"zig\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"A\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"final_A\",\"toolName\":\"read_file\",\"input\":{\"line_end\":2,\"path\":\"alpha.txt\"}}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"B\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"B\",\"input\":{\"query\":\"zig\"},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"B\",\"preliminary\":true,\"result\":{\"phase\":1}}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"B\",\"result\":{\"results\":[{\"title\":\"final\"}]}}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"C\",\"toolName\":\"dynamic_tool\",\"input\":[1,{\"nested\":true}]}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
        fn toolStart(_: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8, _: ?[]const u8) !void {}
    };

    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeSseStream(
        alloc,
        &reader,
        undefined,
        Noop.chunk,
        Noop.toolStart,
        &cancel_flag,
    );
    defer deinitGatewayCompletion(alloc, &completion);

    try std.testing.expectEqualStrings("hello", completion.content.?);
    try std.testing.expectEqual(@as(usize, 3), completion.tool_calls.len);
    try std.testing.expectEqualStrings(
        "{\"line_end\":2,\"path\":\"alpha.txt\"}",
        completion.tool_calls[0].arguments_json,
    );
    try std.testing.expectEqualStrings("A", completion.tool_calls[0].provisional_id.?);
    try std.testing.expectEqualStrings("{\"results\":[{\"title\":\"final\"}]}", completion.tool_calls[1].provider_result.?);
    try std.testing.expectEqualStrings("[1,{\"nested\":true}]", completion.tool_calls[2].arguments_json);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission.admitted,
        types.authoritativeToolAdmission(completion),
    );
}

test "consumeSseStream frees all response state across allocation failures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkConsumeSseAllocationFailures,
        .{},
    );
}

test "consumeSseStream releases streamed state on cancellation, read failure, and EOF" {
    const Capture = struct {
        cancel_flag: *std.atomic.Value(bool),

        fn chunk(_: *anyopaque, _: []const u8) !void {}

        fn toolStart(ctx: *anyopaque, _: []const u8, _: []const u8, _: ?[]const u8, _: ?[]const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cancel_flag.store(true, .seq_cst);
        }
    };
    const payload =
        "data: {\"type\":\"tool-input-start\",\"id\":\"open\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"open\",\"delta\":\"{\\\"path\\\":\\\"partial\\\"}\"}\n\n";

    var cancel_flag = std.atomic.Value(bool).init(false);
    var capture = Capture{ .cancel_flag = &cancel_flag };
    var cancelled_reader = std.Io.Reader.fixed(payload);
    var cancelled = try consumeSseStream(std.testing.allocator, &cancelled_reader, &capture, Capture.chunk, Capture.toolStart, &cancel_flag);
    defer deinitGatewayCompletion(std.testing.allocator, &cancelled);
    try std.testing.expectEqual(@as(usize, 0), cancelled.tool_calls.len);
    try std.testing.expect(cancelled.finish_reason == null);

    var idle_flag = std.atomic.Value(bool).init(false);
    var failing = std.Io.Reader.failing;
    failing.buffer = @constCast(payload);
    failing.end = payload.len;
    try std.testing.expectError(error.ReadFailed, consumeSseStream(std.testing.allocator, &failing, undefined, Capture.chunk, null, &idle_flag));

    var eof_reader = std.Io.Reader.fixed(payload);
    var unfinished = try consumeSseStream(std.testing.allocator, &eof_reader, undefined, Capture.chunk, null, &idle_flag);
    defer deinitGatewayCompletion(std.testing.allocator, &unfinished);
    try std.testing.expectEqual(@as(usize, 0), unfinished.tool_calls.len);
    try std.testing.expect(unfinished.finish_reason == null);
}

test "consumeSseStream unfiltered trace excludes all payload keys and values" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.fs.path.join(alloc, &.{ root, "unfiltered-sse-privacy.log" });
    defer alloc.free(trace_path);

    const consent = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer consent.restore();
    const debug = telemetry.overrideDebugForTest(.{ .log_level = .debug, .telemetry_log = trace_path });
    defer debug.restore();

    const payload =
        "data: {\"type\":\"REIRIN_UNKNOWN_TYPE_SENTINEL\",\"REIRIN_DYNAMIC_KEY_SENTINEL\":\"REIRIN_UNKNOWN_VALUE_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"text\",\"delta\":\"REIRIN_MODEL_TEXT_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"safe_call\",\"toolName\":\"read_file\"}\n\n" ++
        "data: {\"type\":\"tool-input-start\",\"id\":\"safe_call\",\"toolName\":\"grep_files\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"safe_call\",\"delta\":\"{\\\"REIRIN_ARGUMENT_KEY_SENTINEL\\\":\\\"REIRIN_PATH_VALUE_SENTINEL\\\"}\"}\n\n" ++
        "data: {\"type\":\"tool-input-end\",\"id\":\"safe_call\"}\n\n" ++
        "data: {\"type\":\"tool-input-delta\",\"id\":\"safe_call\",\"delta\":\"REIRIN_LATE_PREFIX_SENTINEL\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"safe_call\",\"toolName\":\"read_file\",\"input\":{\"REIRIN_FINAL_KEY_SENTINEL\":\"REIRIN_FINAL_VALUE_SENTINEL\"},\"providerExecuted\":true}\n\n" ++
        "data: {\"type\":\"tool-result\",\"toolCallId\":\"safe_call\",\"result\":{\"REIRIN_RESULT_KEY_SENTINEL\":\"REIRIN_RESULT_VALUE_SENTINEL\"}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";

    const Noop = struct {
        fn chunk(_: *anyopaque, _: []const u8) !void {}
    };
    var reader = std.Io.Reader.fixed(payload);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var completion = try consumeSseStream(alloc, &reader, undefined, Noop.chunk, null, &cancel_flag);
    defer deinitGatewayCompletion(alloc, &completion);

    try std.testing.expectEqualStrings("REIRIN_MODEL_TEXT_SENTINEL", completion.content.?);
    try std.testing.expectEqual(
        types.AuthoritativeToolAdmission.admitted,
        types.authoritativeToolAdmission(completion),
    );

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    inline for (.{
        "event type=unknown",
        "event type=text-delta",
        "event type=tool-input-start",
        "event type=tool-input-delta",
        "event type=tool-input-end",
        "event type=tool-call",
        "event type=tool-result",
        "event type=finish",
        "reason=conflicting_start",
        "reason=unmatched_or_late_delta",
    }) |metadata| {
        try std.testing.expect(std.mem.find(u8, trace, metadata) != null);
    }
    inline for (.{
        "REIRIN_UNKNOWN_TYPE_SENTINEL",
        "REIRIN_DYNAMIC_KEY_SENTINEL",
        "REIRIN_UNKNOWN_VALUE_SENTINEL",
        "REIRIN_MODEL_TEXT_SENTINEL",
        "REIRIN_ARGUMENT_KEY_SENTINEL",
        "REIRIN_PATH_VALUE_SENTINEL",
        "REIRIN_LATE_PREFIX_SENTINEL",
        "REIRIN_FINAL_KEY_SENTINEL",
        "REIRIN_FINAL_VALUE_SENTINEL",
        "REIRIN_RESULT_KEY_SENTINEL",
        "REIRIN_RESULT_VALUE_SENTINEL",
    }) |sentinel| {
        try std.testing.expect(std.mem.find(u8, trace, sentinel) == null);
    }
}

pub fn writeLoopbackGatewayBytes(zio: std.Io, stream: std.Io.net.Stream, bytes: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(zio, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}
