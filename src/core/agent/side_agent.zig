//! Owned execution, context and lifecycle for persistent side agents.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const secret = @import("../auth/secret.zig");
const types = @import("../shared/types.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const stream_provider = @import("stream_provider.zig");
const gateway_step = @import("runtime/gateway_step.zig");
const prompt_context = @import("runtime/prompt_context.zig");
const root_observation = @import("root_observation.zig");
const session_runtime = @import("../session/session.zig");
const session_usage = @import("../session/session_usage.zig");
const ui_wake = @import("../shared/ui_wake.zig");
const Allocator = std.mem.Allocator;

pub const RouteSpec = struct {
    stream_provider: stream_provider.Provider,
    model: []const u8,
    api_key: ?[]const u8 = null,
    account_id: ?[]const u8 = null,
    credential_source: ?types.CredentialSource = null,
    provider_options: model_capabilities.ResolvedProviderOptions = .{},
    capabilities: model_capabilities.Capabilities = .{},
};

pub const Route = struct {
    stream_provider: stream_provider.Provider,
    model: []u8,
    api_key: ?[]u8,
    account_id: ?[]u8,
    credential_source: ?types.CredentialSource,
    provider_options: model_capabilities.ResolvedProviderOptions,
    capabilities: model_capabilities.Capabilities,

    pub fn init(alloc: Allocator, spec: RouteSpec) !Route {
        const model = try mem_utils.dupe(alloc, spec.model);
        errdefer mem_utils.free(alloc, model);
        const api_key = if (spec.api_key) |value| try mem_utils.dupe(alloc, value) else null;
        errdefer if (api_key) |value| secret.zeroAndFree(alloc, value);
        const account_id = if (spec.account_id) |value| try mem_utils.dupe(alloc, value) else null;
        return .{ .stream_provider = spec.stream_provider, .model = model, .api_key = api_key, .account_id = account_id, .credential_source = spec.credential_source, .provider_options = spec.provider_options, .capabilities = spec.capabilities };
    }

    pub fn clone(self: *const Route, alloc: Allocator) !Route {
        return init(alloc, .{ .stream_provider = self.stream_provider, .model = self.model, .api_key = self.api_key, .account_id = self.account_id, .credential_source = self.credential_source, .provider_options = self.provider_options, .capabilities = self.capabilities });
    }

    pub fn deinit(self: *Route, alloc: Allocator) void {
        mem_utils.free(alloc, self.model);
        if (self.api_key) |value| secret.zeroAndFree(alloc, value);
        if (self.account_id) |value| mem_utils.free(alloc, value);
    }

    pub fn credential(self: *const Route) stream_provider.CredentialLease {
        if (self.credential_source == .host_managed) return .host_managed;
        return .{ .direct = .{ .secret_bytes = self.api_key orelse "", .source = self.credential_source, .account_id = self.account_id } };
    }
};

pub const CompletionFailure = struct {
    reason: enum { transport_error, provider_failure, empty_content, cancelled },
    detail: []const u8 = "",
    // Only the initialized prefix is read; value copies never borrow result storage.
    provider_detail_bytes: [2048]u8 = undefined,
    provider_detail_len: usize = 0,
    provider_detail_is_message: bool = false,
    provider_detail_truncated: bool = false,

    /// Borrowed from this failure value. Untrusted provider text: callers must
    /// suppress truncated text, then redact and sanitize before publishing.
    /// `detail` remains a static tag.
    pub fn providerDetail(self: *const CompletionFailure) []const u8 {
        return self.provider_detail_bytes[0..self.provider_detail_len];
    }

    /// True for extracted HTTP error text and completed stream diagnostics,
    /// which are messages even when they contain JSON-looking punctuation.
    pub fn providerDetailIsMessage(self: *const CompletionFailure) bool {
        return self.provider_detail_is_message;
    }

    /// A truncated echo may no longer match a whole prompt or credential, so
    /// callers must not publish this prefix based on whole-string redaction.
    pub fn providerDetailIsTruncated(self: *const CompletionFailure) bool {
        return self.provider_detail_truncated;
    }

    fn setProviderDetail(self: *CompletionFailure, raw: []const u8) void {
        const len = @min(raw.len, self.provider_detail_bytes.len);
        @memcpy(self.provider_detail_bytes[0..len], raw[0..len]);
        self.provider_detail_len = len;
        self.provider_detail_truncated = raw.len > len;
    }
};
pub const CompletionRequest = struct {
    instructions: []const u8,
    /// The provider request is a child of this active caller span.
    telemetry_ctx: telemetry.Context = .{},
    cancel_flag: *std.atomic.Value(bool),
    timeout_ms: i64,
    ledger: ?*session_usage.Usage,
    origin: session_usage.FeatureOrigin,
    session_id: ?[]const u8 = null,
    content_capture_limit: ?usize = null,
    failure: ?*CompletionFailure = null,
    /// Request native JSON-object output only on routes that support it.
    json_object: bool = false,

    fn fail(self: CompletionRequest, reason: @FieldType(CompletionFailure, "reason"), detail: []const u8) void {
        telemetry.log(if (reason == .cancelled) .info else .err, "side_agent", self.telemetry_ctx, "completion failed reason={s} detail={s}", .{ @tagName(reason), detail });
        if (self.failure) |out| out.* = .{ .reason = reason, .detail = detail };
    }

    fn failProvider(self: CompletionRequest, tag: []const u8, provider_detail: []const u8) void {
        self.fail(.provider_failure, tag);
        if (self.failure) |out| out.setProviderDetail(provider_detail);
    }

    fn failHttpProvider(self: CompletionRequest, alloc: Allocator, tag: []const u8, raw: []const u8) Allocator.Error!void {
        if (self.failure == null) return;
        const trimmed = std.mem.trimStart(u8, raw, " \t\r\n");
        if (!std.mem.startsWith(u8, trimmed, "{")) {
            self.failProvider(tag, raw);
            return;
        }
        const ErrorBody = struct { @"error": ?struct { message: ?[]const u8 = null } = null };
        const parsed = std.json.parseFromSlice(ErrorBody, alloc, raw, .{ .ignore_unknown_fields = true }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            telemetry.log(.warn, "side_agent", self.telemetry_ctx, "provider diagnostic parsing failed err={s}", .{@errorName(err)});
            self.failProvider(tag, raw);
            return;
        };
        defer parsed.deinit();
        const message = if (parsed.value.@"error") |provider_error| provider_error.message else null;
        self.failProvider(tag, message orelse raw);
        self.failure.?.provider_detail_is_message = message != null;
    }
};

/// Caller owns returned content. Usage always goes to the explicitly selected ledger.
pub fn complete(alloc: Allocator, route: *const Route, messages: []const types.ChatMessage, request: CompletionRequest) !?[]u8 {
    if (request.cancel_flag.load(.acquire)) {
        request.fail(.cancelled, "");
        return null;
    }
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = request.instructions }};
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(request.timeout_ms) });
    const json_object = request.json_object and route.capabilities.supports_json_object;
    var json_messages = try JsonObjectMessages.init(alloc, messages, json_object);
    defer json_messages.deinit(alloc);
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var callback_context: u8 = 0;
    return completeRequest(alloc, route.stream_provider, .{
        .credential = route.credential(),
        .session_id = request.session_id,
        .model = route.model,
        .retry_count = 1,
        .instructions = &instructions,
        .messages = json_messages.messages,
        .tools = .{},
        .tool_choice = .none,
        .provider_options = route.provider_options,
        .json_object = json_object,
        .budget = .{ .cancel_flag = request.cancel_flag, .deadline = deadline },
        .deadline = deadline,
        .trace_ctx = request.telemetry_ctx,
        .content_capture_limit = request.content_capture_limit,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &callback_context, .emit_fn = ignoreEvent },
        .cancel_flag = request.cancel_flag,
        .provider_attempt_owner = .transport,
        .usage_origin = request.origin,
    }, request);
}

/// Same provider/model/system/tools/messages prefix, followed by exactly one
/// user instruction. The snapshot remains owned by the caller. No feature
/// output limit or prefix projection is applied here. Tool calls are never
/// dispatched: one retry pairs them with unavailable results instead.
pub fn completeFrozen(alloc: Allocator, snapshot: *const @import("runtime/review_scope.zig").Snapshot, appended_instruction: []const u8, request: CompletionRequest) !?[]u8 {
    if (request.cancel_flag.load(.acquire)) {
        request.fail(.cancelled, "");
        return null;
    }
    const messages = try alloc.alloc(types.ChatMessage, snapshot.data.messages.len + 1);
    defer alloc.free(messages);
    @memcpy(messages[0..snapshot.data.messages.len], snapshot.data.messages);
    messages[snapshot.data.messages.len] = .{ .role = .user, .content = appended_instruction };
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(request.timeout_ms) });
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var callback_context: u8 = 0;
    var model_request: stream_provider.ModelRequest = .{
        .credential = snapshot.credential,
        .session_id = snapshot.session_id,
        .model = snapshot.data.model,
        .retry_count = 1,
        .instructions = snapshot.data.instructions,
        .messages = messages,
        .tools = snapshot.data.tools,
        .tool_choice = snapshot.data.tool_choice,
        .vision_mode = snapshot.data.vision_mode,
        .provider_options = snapshot.data.provider_options,
        .verified_images = snapshot.data.verified_images,
        .response_format = snapshot.data.response_format,
        .json_object = snapshot.data.json_object,
        .image_detail = snapshot.data.image_detail,
        .budget = .{ .cancel_flag = request.cancel_flag, .deadline = deadline },
        .deadline = deadline,
        .trace_ctx = request.telemetry_ctx,
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &callback_context, .emit_fn = ignoreEvent },
        .cancel_flag = request.cancel_flag,
        .provider_attempt_owner = .transport,
        .usage_origin = request.origin,
    };
    var result = (try streamCompletion(alloc, snapshot.provider, model_request, request)) orelse return null;
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    if (completion.tool_calls.len == 0) return completionContent(alloc, completion, request);

    const replay: ?types.ProviderReplay = if (completion.provider_state_json) |parts| with_replay: {
        const provider_id = snapshot.provider.provider_id orelse {
            request.fail(.provider_failure, "frozen_distillation_replay_identity_unavailable");
            return null;
        };
        break :with_replay .{ .source = .{ .provider = provider_id, .model = snapshot.data.model }, .parts_json = parts };
    } else null;
    const retry_messages = try alloc.alloc(types.ChatMessage, messages.len + 1 + completion.tool_calls.len);
    defer alloc.free(retry_messages);
    @memcpy(retry_messages[0..messages.len], messages);
    retry_messages[messages.len] = .{
        .role = .assistant,
        .content = completion.content,
        .tool_calls = completion.tool_calls,
        .provider_replay = replay,
    };
    for (completion.tool_calls, retry_messages[messages.len + 1 ..]) |call, *message| message.* = .{
        .role = .tool,
        .tool_call_id = call.id,
        .tool_name = call.name,
        .content = "Tools are unavailable for this request. Return only the response requested in the preceding user instruction.",
        .tool_result_status = .failure,
    };
    if (request.cancel_flag.load(.acquire)) {
        request.fail(.cancelled, "");
        return null;
    }
    model_request.messages = retry_messages;
    delivery = .init();
    evidence = .{};
    var retry_result = (try streamCompletion(alloc, snapshot.provider, model_request, request)) orelse return null;
    defer retry_result.deinit(alloc);
    if (retry_result.completed.completion.tool_calls.len != 0) {
        request.fail(.provider_failure, "frozen_distillation_tool_calls");
        return null;
    }
    return completionContent(alloc, retry_result.completed.completion, request);
}

fn completeRequest(alloc: Allocator, provider: stream_provider.Provider, model_request: stream_provider.ModelRequest, request: CompletionRequest) !?[]u8 {
    var result = (try streamCompletion(alloc, provider, model_request, request)) orelse return null;
    defer result.deinit(alloc);
    return completionContent(alloc, result.completed.completion, request);
}

/// Returns the successful result with its original ownership; caller deinitializes it.
fn streamCompletion(alloc: Allocator, provider: stream_provider.Provider, model_request: stream_provider.ModelRequest, request: CompletionRequest) !?stream_provider.Result {
    var result = gateway_step.streamModelCompletion(provider, alloc, model_request, request.ledger, alloc) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        request.fail(if (request.cancel_flag.load(.acquire)) .cancelled else .transport_error, @errorName(err));
        return null;
    };
    var transferred = false;
    defer if (!transferred) result.deinit(alloc);
    if (request.cancel_flag.load(.acquire)) {
        request.fail(.cancelled, "");
        return null;
    }
    const completion = switch (result) {
        .failed => |failure| {
            try request.failHttpProvider(alloc, @tagName(failure.kind), failure.detail orelse "");
            return null;
        },
        .completed => |value| value.completion,
    };
    if (completion.finish_reason == .provider_error) {
        request.failProvider(if (completion.provider_failure_cause) |cause| @tagName(cause) else "provider_error", completion.provider_failure_detail orelse "");
        if (request.failure) |failure| failure.provider_detail_is_message = true;
        return null;
    }
    transferred = true;
    return result;
}

fn completionContent(alloc: Allocator, completion: types.ModelCompletion, request: CompletionRequest) !?[]u8 {
    const content = completion.content orelse {
        request.fail(.empty_content, "");
        return null;
    };
    return try mem_utils.dupe(alloc, content);
}

/// Borrows the input unless native JSON mode needs its required message keyword.
/// Only the shallow message projection and the last user's new content are owned.
const JsonObjectMessages = struct {
    messages: []const types.ChatMessage,
    owned_messages: ?[]types.ChatMessage = null,
    owned_content: ?[]u8 = null,

    fn init(alloc: Allocator, messages: []const types.ChatMessage, enabled: bool) !JsonObjectMessages {
        if (!enabled) return .{ .messages = messages };
        var last_user: ?usize = null;
        for (messages, 0..) |message, index| {
            if (message.content) |content| {
                if (std.ascii.indexOfIgnoreCase(content, "json") != null) return .{ .messages = messages };
            }
            if (message.role == .user) last_user = index;
        }
        const projected = try alloc.alloc(types.ChatMessage, messages.len + @as(usize, if (last_user == null) 1 else 0));
        errdefer alloc.free(projected);
        @memcpy(projected[0..messages.len], messages);
        var owned_content: ?[]u8 = null;
        if (last_user) |index| {
            const original = messages[index].content orelse "";
            if (original.len != 0) {
                owned_content = try std.fmt.allocPrint(alloc, "{s}\n\nrespond with json.", .{original});
                projected[index].content = owned_content.?;
            } else projected[index].content = "respond with json.";
        } else projected[messages.len] = .{ .role = .user, .content = "respond with json." };
        return .{ .messages = projected, .owned_messages = projected, .owned_content = owned_content };
    }

    fn deinit(self: *JsonObjectMessages, alloc: Allocator) void {
        if (self.owned_content) |content| alloc.free(content);
        if (self.owned_messages) |messages| alloc.free(messages);
    }
};

fn ignoreEvent(_: *anyopaque, _: stream_provider.Event) !void {}

pub const Event = union(enum) {
    root: root_observation.Event,
    internal: struct { kind: []const u8, json: []const u8 },

    pub fn deinit(self: *Event, alloc: Allocator) void {
        switch (self.*) {
            .root => |*event| event.deinit(alloc),
            .internal => |event| {
                alloc.free(event.kind);
                alloc.free(event.json);
            },
        }
    }
};
pub const Batch = std.ArrayList(Event);

pub fn deinitBatch(alloc: Allocator, batch: *Batch) void {
    for (batch.items) |*event| event.deinit(alloc);
    batch.deinit(alloc);
    batch.* = .empty;
}

pub const Policy = struct {
    ctx: *anyopaque,
    initialize: ?*const fn (*anyopaque, *Worker) anyerror!void = null,
    run: *const fn (*anyopaque, *Worker, *Batch) anyerror!?i64,
};

/// Scheduling only: callbacks can run under worker/publication locks.
pub const WakeObserver = struct {
    ctx: *anyopaque,
    notify_fn: *const fn (*anyopaque) void,
};

/// Keep this value at a stable address until join. The policy never owns a thread.
pub const Worker = struct {
    allocator: Allocator,
    policy: Policy,
    start_policy: enum { eager, lazy } = .eager,
    cancel: std.atomic.Value(bool) = .init(false),
    stopped: std.atomic.Value(bool) = .init(false),
    start_generation: u64 = 0,
    mutex: std.Io.Mutex = .init,
    epoch: std.atomic.Value(u32) = .init(0),
    failure: ?anyerror = null,
    progress_epoch: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,
    thread_exited: bool = false,
    idle_exited_event: std.Io.Event = .unset,
    initialized: bool = false,
    idle_exit_ms: i64 = 1_000,
    inbox: Batch = .empty,
    event_generation: u64 = 0,
    bus: ?*root_observation.Bus = null,
    subscription: ?root_observation.SubscriptionId = null,
    /// Borrowed from the bus for foreground-only workers; stable until join.
    foreground_turn_id: ?*const std.atomic.Value(u64) = null,
    /// Set before start and retained through join. Hosted workers never wake a
    /// process-global terminal; client-local workers keep their existing wake.
    wake_observer: ?WakeObserver = null,

    pub fn init(alloc: Allocator, policy: Policy) Worker {
        return .{ .allocator = alloc, .policy = policy };
    }

    pub fn subscribe(self: *Worker, bus: *root_observation.Bus, kinds: std.EnumSet(root_observation.EventKind)) !void {
        try self.subscribeScope(bus, kinds, false);
    }

    pub fn subscribeForeground(self: *Worker, bus: *root_observation.Bus, kinds: std.EnumSet(root_observation.EventKind)) !void {
        try self.subscribeScope(bus, kinds, true);
    }

    fn subscribeScope(self: *Worker, bus: *root_observation.Bus, kinds: std.EnumSet(root_observation.EventKind), foreground_only: bool) !void {
        if (self.subscription != null) return;
        if (self.stopped.load(.acquire)) return error.Cancelled;
        self.bus = bus;
        self.foreground_turn_id = if (foreground_only) &bus.foreground_turn_id else null;
        self.subscription = try bus.subscribe(self.allocator, .{ .kinds = kinds, .foreground_only = foreground_only, .ctx = self, .deliver = deliver });
    }

    pub fn acceptsTurn(self: *const Worker, turn_id: u64) bool {
        const foreground = self.foreground_turn_id orelse return true;
        return turn_id != 0 and foreground.load(.acquire) == turn_id;
    }

    /// Caller serializes subscription lifecycle, but never waits for the model.
    pub fn unsubscribe(self: *Worker) void {
        if (self.subscription) |id| {
            self.bus.?.unsubscribe(id);
            self.subscription = null;
        }
    }

    pub fn start(self: *Worker) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.startLocked();
    }

    fn startLocked(self: *Worker) !void {
        if (self.stopped.load(.acquire)) return error.Cancelled;
        if (self.thread) |old| {
            if (!self.thread_exited) return;
            // The exiting worker only sets `thread_exited` right before
            // unlocking `self.mutex` and returning without touching any lock.
            old.join();
            self.thread = null;
            self.thread_exited = false;
        }
        self.idle_exited_event.reset();
        self.thread = try io_mod.spawnThread(.{}, run, .{self});
        self.start_generation +%= 1;
    }

    fn deliver(raw: *anyopaque, event: *const root_observation.Event) void {
        const self: *Worker = @ptrCast(@alignCast(raw));
        self.deliverEvent(event) catch |err| self.publishFailure(err);
    }

    fn deliverEvent(self: *Worker, event: *const root_observation.Event) !void {
        var owned: Event = .{ .root = try event.clone(self.allocator) };
        errdefer owned.deinit(self.allocator);
        try self.enqueueOwned(owned);
    }

    pub fn enqueueInternal(self: *Worker, kind: []const u8, json: []const u8) !void {
        const name = try self.allocator.dupe(u8, kind);
        errdefer self.allocator.free(name);
        const content = try self.allocator.dupe(u8, json);
        errdefer self.allocator.free(content);
        try self.enqueueOwned(.{ .internal = .{ .kind = name, .json = content } });
    }

    fn enqueueOwned(self: *Worker, event: Event) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stopped.load(.acquire)) return error.Cancelled;
        try self.inbox.ensureUnusedCapacity(self.allocator, 1);
        if (self.start_policy == .lazy) try self.startLocked();
        self.inbox.appendAssumeCapacity(event);
        self.event_generation +%= 1;
        self.wake();
        if (self.wake_observer) |observer| observer.notify_fn(observer.ctx) else ui_wake.notify();
    }

    pub fn drain(self: *Worker) Batch {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const batch = self.inbox;
        self.inbox = .empty;
        return batch;
    }

    pub fn pendingCount(self: *Worker) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.inbox.items.len;
    }

    pub fn eventGeneration(self: *Worker) u64 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.event_generation;
    }

    pub fn wake(self: *Worker) void {
        _ = self.epoch.fetchAdd(1, .release);
        io_mod.getIo().futexWake(u32, &self.epoch.raw, 1);
    }

    pub fn progress(self: *const Worker) u32 {
        return self.progress_epoch.load(.acquire);
    }

    pub fn notifyProgress(self: *Worker) void {
        _ = self.progress_epoch.fetchAdd(1, .release);
        io_mod.getIo().futexWake(u32, &self.progress_epoch.raw, std.math.maxInt(u32));
        if (self.wake_observer) |observer| observer.notify_fn(observer.ctx);
    }

    pub fn waitProgress(self: *Worker, seen: u32, milliseconds: i64) void {
        io_mod.getIo().futexWaitTimeout(u32, &self.progress_epoch.raw, seen, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(milliseconds) } }) catch |err| {
            telemetry.log(.warn, "side_agent", .{}, "progress wait failed err={s}", .{@errorName(err)});
        };
    }

    pub fn cancelInFlight(self: *Worker) void {
        self.cancel.store(true, .release);
    }

    /// Detaches synchronously but never waits for model execution or joins.
    pub fn requestStop(self: *Worker) void {
        self.stopped.store(true, .release);
        self.cancelInFlight();
        self.unsubscribe();
        self.wake();
        self.notifyProgress();
    }

    pub fn join(self: *Worker) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const thread = self.thread;
        self.thread = null;
        self.thread_exited = false;
        self.mutex.unlock(io_mod.getIo());
        if (thread) |value| value.join();
    }

    pub fn deinit(self: *Worker) void {
        self.requestStop();
        self.join();
        deinitBatch(self.allocator, &self.inbox);
    }

    fn publishFailure(self: *Worker, err: anyerror) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        self.failure = err;
        self.stopped.store(true, .release);
        self.cancel.store(true, .release);
        self.mutex.unlock(io_mod.getIo());
        telemetry.log(.err, "side_agent", .{}, "worker failed: {s}", .{@errorName(err)});
        self.wake();
        self.notifyProgress();
        if (self.wake_observer) |observer| observer.notify_fn(observer.ctx) else ui_wake.notify();
    }

    fn run(self: *Worker) void {
        self.runLoop() catch |err| self.publishFailure(err);
    }

    fn runLoop(self: *Worker) !void {
        const io = io_mod.getIo();
        if (!self.initialized) {
            if (self.policy.initialize) |initialize| try initialize(self.policy.ctx, self);
            self.initialized = true;
        }
        while (!self.stopped.load(.acquire)) {
            const seen = self.epoch.load(.acquire);
            const delay = delay: {
                var batch = self.drain();
                defer deinitBatch(self.allocator, &batch);
                break :delay try self.policy.run(self.policy.ctx, self, &batch);
            };
            if (self.stopped.load(.acquire)) break;
            if (delay) |milliseconds| {
                if (milliseconds <= 0) continue;
                try io.futexWaitTimeout(u32, &self.epoch.raw, seen, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(milliseconds) } });
            } else if (self.start_policy == .lazy) {
                if (self.idle_exit_ms > 0) {
                    try io.futexWaitTimeout(u32, &self.epoch.raw, seen, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(self.idle_exit_ms) } });
                }
                if (self.stopped.load(.acquire)) break;
                if (self.epoch.load(.acquire) != seen) continue;
                self.mutex.lockUncancelable(io);
                if (self.inbox.items.len == 0 and !self.stopped.load(.acquire)) {
                    self.thread_exited = true;
                    self.idle_exited_event.set(io);
                    self.mutex.unlock(io);
                    return;
                }
                self.mutex.unlock(io);
            } else {
                io.futexWaitUncancelable(u32, &self.epoch.raw, seen);
            }
        }
    }
};

pub const Context = struct {
    /// Owns the immutable prefix and its token count; the policy supplies rebase content.
    pub const AppendOnly = struct {
        messages: std.ArrayList(types.ChatMessage) = .empty,
        tokens: usize = 0,

        pub fn clear(self: *AppendOnly, alloc: Allocator) void {
            for (self.messages.items) |message| mem_utils.free(alloc, message.content.?);
            self.messages.clearRetainingCapacity();
            self.tokens = 0;
        }
        pub fn deinit(self: *AppendOnly, alloc: Allocator) void {
            self.clear(alloc);
            self.messages.deinit(alloc);
        }
        pub fn fits(self: *const AppendOnly, instructions: []const u8, assistant: ?[]const u8, prompt: []const u8, limit: ?usize) bool {
            const maximum = limit orelse return true;
            const system_tokens = estimate(.system, instructions);
            const assistant_tokens = if (assistant) |text| estimate(.assistant, text) else 0;
            return system_tokens + self.tokens + assistant_tokens + estimate(.user, prompt) <= maximum;
        }
        pub fn reserve(self: *AppendOnly, alloc: Allocator, count: usize) !void {
            try self.messages.ensureUnusedCapacity(alloc, count);
        }
        /// Ownership transfers only after reserve succeeds; content is immutable.
        pub fn appendOwned(self: *AppendOnly, role: types.ChatRole, content: []u8) void {
            self.tokens += estimate(role, content);
            self.messages.appendAssumeCapacity(.{ .role = role, .content = content });
        }
        fn estimate(role: types.ChatRole, content: []const u8) usize {
            return prompt_context.estimateCompactionSourceTokens(&.{.{ .role = role, .content = content }});
        }
    };

    pub const History = struct {
        session: session_runtime.SessionRuntime = .{},
        history: std.ArrayList(types.HistoryTurn) = .empty,
        system_prompt: []const u8 = "",
        retired_history: ?std.ArrayList(types.HistoryTurn) = null,

        pub fn deinit(self: *History, alloc: Allocator) void {
            self.session.deinit(alloc);
            self.finishTurn(alloc);
            for (self.history.items) |turn| types.freeHistoryTurn(alloc, turn);
            self.history.deinit(alloc);
            if (self.system_prompt.len != 0) alloc.free(self.system_prompt);
            self.* = .{};
        }
        pub fn append(self: *History, alloc: Allocator, turn: types.HistoryTurn) !void {
            const owned = try types.dupeHistoryTurn(alloc, turn);
            errdefer types.freeHistoryTurn(alloc, owned);
            try self.history.append(alloc, owned);
        }
        pub fn commitCompaction(self: *History, alloc: Allocator, summary: types.CompactedSummaryHistoryTurn, retained_from: ?types.ContextHistoryCut) !void {
            const prepared = try session_runtime.prepareCompactedHistory(alloc, self.history.items, summary, retained_from orelse .{ .turns = session_runtime.rawHistoryTurnCount(self.history.items) });
            if (self.retired_history == null) {
                self.retired_history = self.history;
            } else {
                for (self.history.items) |turn| types.freeHistoryTurn(alloc, turn);
                self.history.deinit(alloc);
            }
            self.history = .fromOwnedSlice(prepared);
        }
        /// The active loop borrows the original history until it returns.
        pub fn finishTurn(self: *History, alloc: Allocator) void {
            if (self.retired_history) |*retired| {
                for (retired.items) |turn| types.freeHistoryTurn(alloc, turn);
                retired.deinit(alloc);
            }
            self.retired_history = null;
        }
    };
};

/// Serialized immutable snapshots keep publication ownership out of each policy.
pub fn Publication(comptime T: type) type {
    return struct {
        mutex: std.Io.Mutex = .init,
        bytes: []const u8 = "",
        counter: std.atomic.Value(u64) = .init(0),
        /// Immutable after the publishing worker starts.
        wake_observer: ?WakeObserver = null,
        const Self = @This();

        pub fn publish(self: *Self, alloc: Allocator, value: T) !void {
            const bytes = try std.json.Stringify.valueAlloc(alloc, value, .{});
            self.mutex.lockUncancelable(io_mod.getIo());
            if (std.mem.eql(u8, self.bytes, bytes)) {
                self.mutex.unlock(io_mod.getIo());
                alloc.free(bytes);
                return;
            }
            const previous = self.bytes;
            self.bytes = bytes;
            self.touch();
            self.mutex.unlock(io_mod.getIo());
            if (previous.len != 0) alloc.free(previous);
        }
        pub fn read(self: *Self, arena: Allocator) !?T {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            if (self.bytes.len == 0) return null;
            return try std.json.parseFromSliceLeaky(T, arena, self.bytes, .{ .allocate = .alloc_always });
        }
        pub fn revision(self: *const Self) u64 {
            return self.counter.load(.acquire);
        }
        pub fn touch(self: *Self) void {
            _ = self.counter.fetchAdd(1, .release);
            if (self.wake_observer) |observer| observer.notify_fn(observer.ctx) else ui_wake.notify();
        }
        pub fn deinit(self: *Self, alloc: Allocator) void {
            if (self.bytes.len != 0) alloc.free(self.bytes);
            self.bytes = "";
        }
    };
}

const agent_runtime = @import("agent_runtime.zig");
const worker_runtime = @import("worker_runtime.zig");
const tool_runtime = @import("../tooling/tool_runtime.zig");
const tool_projection = @import("../tooling/tool_projection.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");
const tool_result_errors = @import("../tooling/tool_result_errors.zig");
const command_output_content = @import("../tooling/command_output_content.zig");
const auto_classifier = @import("../permissions/auto_classifier.zig");
const command_admission = @import("../permissions/command_admission.zig");
const compaction_activity = @import("../output/compaction_activity.zig");
const diff = @import("../output/diff.zig");
const hooks = @import("../hooks/hooks.zig");

pub const RunLoopOptions = struct {
    tools: tool_runtime.Context,
    tool_names: []const []const u8,
    read_only_tool_names: []const []const u8,
    prompt: []const u8,
    /// The orchestrator opens the single side-turn span beneath this context.
    telemetry_ctx: telemetry.Context = .{},
    usage: *session_usage.Usage,
    usage_allocator: Allocator,
    origin: session_usage.FeatureOrigin,
    cancel: *std.atomic.Value(bool),
};

/// The caller supplies a restricted registry. The shared loop never grants tools.
pub fn runLoop(alloc: Allocator, route: *const Route, history: *Context.History, options: RunLoopOptions) !void {
    if (options.cancel.load(.acquire)) return error.Cancelled;
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    var loop: Loop = .{ .alloc = alloc, .tools = options.tools, .route = route, .history = history, .options = options };
    defer history.finishTurn(alloc);
    // Final reply capture must not move the history borrowed by this request.
    try history.history.ensureUnusedCapacity(alloc, 1);
    loop.tools.worker = &worker;
    loop.tools.session = &history.session;
    loop.tools.session_allocator = alloc;
    loop.tools.api_key = route.api_key orelse "";
    loop.tools.account_id = route.account_id;
    loop.tools.credential_source = route.credential_source;
    loop.tools.agent_stream_provider = route.stream_provider;
    loop.tools.model = route.model;
    loop.tools.cancel_flag = options.cancel;
    loop.tools.output_chunk_ctx = &loop;
    loop.tools.on_output_chunk = Loop.discardOutput;
    loop.tools.permission_mode = .ask;
    loop.tools.interactive = false;
    var projection = try tool_projection.buildModelToolProjectionForSet(alloc, .{
        .registry = loop.tools.tool_registry,
        .order = options.tool_names,
        .read_only_tool_names = options.read_only_tool_names,
    }, .{ .permission_mode = .ask, .permission_rules = options.tools.permission_rules });
    defer projection.deinit(alloc);
    const prompt = try alloc.dupe(u8, options.prompt);
    defer alloc.free(prompt);
    const deps = loop.deps();
    const effort = route.provider_options.reasoning orelse .auto;
    try agent_runtime.processAgentPrompt(&history.session.agent, &deps, null, .{
        .view = hooks.RuntimeView.empty(),
        .telemetry_ctx = options.telemetry_ctx,
        .scope = .{ .kind = .ask, .workspace_root = options.tools.workspace_root },
        .outcome_allocator = alloc,
    }, .{
        .telemetry_ctx = options.telemetry_ctx,
        .turn_kind = .side,
        .system_prompt = history.system_prompt,
        .locale = options.tools.locale,
        .gateway_retry_count = options.tools.gateway_retry_count,
        .gateway_chat_url = "",
        .advertised_tool_names = projection.advertised_names,
        .advertised_functions = projection.advertised_functions,
        .custom_tool_guidance = projection.custom_guidance,
        .provider_capabilities = .{ .reirin_search = false, .vision_fallback = false },
        .agent_step_limit = 0,
        .max_tool_result_bytes = options.tools.max_tool_result_bytes,
        .cancel_flag = options.cancel,
        .fast_mode = route.provider_options.fast,
        .effort = effort,
        .workspace_root = options.tools.workspace_root,
        .access_scope = loop.tools.access_scope,
        .origin = .subagent,
        .guide_response_language = false,
        .context_limits = options.tools.context_limits,
    }, .{
        .turn_id = telemetry.nextTurnId(),
        .prompt = prompt,
        .images = &.{},
        .model = route.model,
        .provider = options.tools.provider,
        .api_key = route.api_key orelse @constCast(""),
        .account_id = route.account_id,
        .credential_source = route.credential_source,
        .permission_mode = .ask,
        .history = history.history.items,
        .unversioned_history_count = 0,
        .grants = &.{},
        .agent_settings = .{ .fast_mode = route.provider_options.fast, .effort = effort, .max_tool_result_bytes = options.tools.max_tool_result_bytes },
    });
    if (options.cancel.load(.acquire)) return error.Cancelled;
    if (loop.outcome != .completed) return error.SideAgentExplorationFailed;
}

const Loop = struct {
    alloc: Allocator,
    tools: tool_runtime.Context,
    route: *const Route,
    history: *Context.History,
    options: RunLoopOptions,
    outcome: ?types.TurnPresentationOutcome = null,
    compaction: compaction_activity.State = .{},

    fn from(raw: *anyopaque) *Loop {
        return @ptrCast(@alignCast(raw));
    }
    fn deps(self: *Loop) agent_runtime.AgentRuntimeDeps {
        return .{
            .ctx = self,
            .locale = self.tools.locale,
            .agent_stream_provider = self.route.stream_provider,
            .render_assistant_text = false,
            .tool_registry = self.tools.tool_registry,
            .available_model_capabilities = availableCapabilities,
            .resolve_model_capabilities = resolveCapabilities,
            .finalize_turn = finalizeTurn,
            .append_runtime_context = discardContext,
            .validate_tool_call = validateToolCall,
            .check_tool_availability = checkToolAvailability,
            .request_tool_permission = requestToolPermission,
            .describe_tool_action = describeToolAction,
            .describe_tool_action_completed = describeToolAction,
            .describe_tool_action_denied = describeToolActionDenied,
            .permission_target_for_call = permissionTargetForCall,
            .execute_tool_call = executeToolCall,
            .publish_committed_file_handoff = agent_runtime.skipCommittedFileHandoff,
            .propagate_history_turn = captureReply,
            .commit_context_compaction = .{ .commit = commitCompaction },
            .compaction_activity = .{ .begin = beginCompaction, .running = runningCompaction, .settle = settleCompaction },
            .propagate_grant = discardGrant,
            .push_event = discardEvent,
            .push_text = discardText,
            .push_diff_block = discardDiff,
            .push_system_notice = discardNotice,
            .push_command_output_complete = discardCommandComplete,
            .push_http_error = discardHttpError,
            .format_tool_execution_error = formatToolError,
            .usage = self.options.usage,
            .usage_allocator = self.options.usage_allocator,
            .usage_origin = self.options.origin,
        };
    }
    fn availableCapabilities(raw: *anyopaque, _: []const u8) model_capabilities.Capabilities {
        return from(raw).route.capabilities;
    }
    fn resolveCapabilities(raw: *anyopaque, _: Allocator, _: []const u8) !model_capabilities.Capabilities {
        const self = from(raw);
        if (self.tools.cancel_flag.?.load(.acquire)) return error.Cancelled;
        return self.route.capabilities;
    }
    fn finalizeTurn(raw: *anyopaque, _: u64, outcome: types.TurnPresentationOutcome, _: ?types.ProviderCompletionDisposition) !void {
        from(raw).outcome = outcome;
    }
    fn validateToolCall(raw: *anyopaque, arena: Allocator, call: types.ToolCall) !agent_runtime.ToolCallValidationResult {
        return tool_runtime.validateToolCall(from(raw).tools, arena, call);
    }
    fn checkToolAvailability(raw: *anyopaque, arena: Allocator, call: types.ToolCall) !?[]const u8 {
        return tool_runtime.checkToolAvailability(from(raw).tools, arena, call);
    }
    fn requestToolPermission(raw: *anyopaque, arena: Allocator, call: types.ToolCall, _: auto_classifier.ReviewTurnContext, _: types.PermissionMode, _: []const types.PermissionGrant, _: ?agent_runtime.LiveToolAuthority, _: ?agent_runtime.LivePermissionRevalidation, _: []const []const u8, _: ?[]const u8) !command_admission.PermissionOutcome {
        const self = from(raw);
        const tool = self.tools.tool_registry.lookup(call.name) orelse return .{};
        const decoded = try tool.decode(.{ .allocator = arena, .workspace_root = self.tools.workspace_root, .access_scope = self.tools.access_scope }, call.arguments_json);
        const input = switch (decoded) {
            .failure => |reason| return .{ .tool_failure = reason },
            .input => |value| value,
        };
        defer input.deinit(arena);
        if (tool.irreversible_fn(input) or (!tool.reads_only_fn(input) and tool.executor_kind != .host)) return .{};
        return tool_admission.requestPermissionOutcome(self.tools.admissionInput(), arena, call, .ask, &.{});
    }
    fn describeToolAction(raw: *anyopaque, arena: Allocator, call: types.ToolCall, target: ?[]const u8, _: []const []const u8) ![]const u8 {
        const self = from(raw);
        return tool_presentation.formatPlainAction(arena, .{ .locale = self.tools.locale, .tool_registry = self.tools.tool_registry, .call = call, .workspace_root = self.tools.workspace_root, .display_target = target });
    }
    fn describeToolActionDenied(raw: *anyopaque, arena: Allocator, call: types.ToolCall, target: ?[]const u8, label: []const u8, names: []const []const u8) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s}: {s}", .{ label, try describeToolAction(raw, arena, call, target, names) });
    }
    fn permissionTargetForCall(raw: *anyopaque, arena: Allocator, call: types.ToolCall, _: []const []const u8) ![]const u8 {
        return tool_admission.permissionTargetForCall(from(raw).tools.admissionInput(), arena, call);
    }
    fn executeToolCall(raw: *anyopaque, request: agent_runtime.ToolExecutionRequest) !agent_runtime.ToolExecutionResult {
        return tool_runtime.executeToolCallAuthorized(from(raw).tools, request);
    }
    fn captureReply(raw: *anyopaque, turn: types.HistoryTurn) !void {
        const self = from(raw);
        try self.history.append(self.alloc, turn);
    }
    fn formatToolError(_: *anyopaque, arena: Allocator, name: []const u8, err: anyerror) ![]const u8 {
        return tool_result_errors.formatToolExecutionErrorJson(arena, name, err);
    }
    fn commitCompaction(raw: *anyopaque, summary: types.CompactedSummaryHistoryTurn, _: ?types.AssistantHistoryTurn, retained_from: ?types.ContextHistoryCut) !void {
        const self = from(raw);
        try self.history.commitCompaction(self.alloc, summary, retained_from);
    }
    fn beginCompaction(raw: *anyopaque, origin: compaction_activity.Origin, turn_id: ?u64) compaction_activity.OperationId {
        return from(raw).compaction.begin(origin, turn_id, io_mod.milliTimestamp());
    }
    fn runningCompaction(raw: *anyopaque, id: compaction_activity.OperationId, stage: compaction_activity.Stage) void {
        from(raw).compaction.running(id, stage);
    }
    fn settleCompaction(raw: *anyopaque, id: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void {
        from(raw).compaction.settle(id, feedback, io_mod.milliTimestamp());
    }
    fn discardContext(_: *anyopaque, _: Allocator, _: *std.ArrayList(types.ChatMessage)) !void {}
    fn discardGrant(_: *anyopaque, _: []const u8, _: []const u8) !void {}
    fn discardText(_: *anyopaque, _: agent_runtime.TextEmission) !void {}
    fn discardNotice(_: *anyopaque, _: []const u8) !void {}
    fn discardCommandComplete(_: *anyopaque, _: ?types.ToolLifecycleId) !void {}
    fn discardHttpError(_: *anyopaque, _: Allocator, _: std.http.Status, _: []const u8, _: ?types.CredentialSource, _: ?[]const u8) !?@import("../i18n/localized_text.zig").LocalizedText {
        return null;
    }
    fn discardOutput(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) !void {}
    fn discardEvent(_: *anyopaque, event: worker_runtime.WorkerEvent) !void {
        worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    }
    fn discardDiff(_: *anyopaque, payload: agent_runtime.DiffEntryPayload) !void {
        diff.freeDiffEntryPayload(std.heap.c_allocator, payload);
    }
};

test "side agent worker owns filtered observations and stop detaches intake" {
    const PolicyFixture = struct {
        fn run(_: *anyopaque, _: *Worker, _: *Batch) anyerror!?i64 {
            return null;
        }
    };
    const alloc = std.testing.allocator;
    var bus: root_observation.Bus = .{};
    defer bus.deinit(alloc);
    var dummy: u8 = 0;
    var worker = Worker.init(alloc, .{ .ctx = &dummy, .run = PolicyFixture.run });
    defer worker.deinit();
    var kinds = std.EnumSet(root_observation.EventKind).initEmpty();
    kinds.insert(.assistant_text);
    try worker.subscribe(&bus, kinds);
    var text = [_]u8{ 'o', 'w', 'n', 'e', 'd' };
    bus.publish(.{ .turn_id = 1, .at_ms = 1, .payload = .{ .assistant_text = .{ .text = &text } } });
    text[0] = 'X';
    bus.publish(.{ .turn_id = 1, .at_ms = 2, .payload = .turn_started });
    try worker.enqueueInternal("refresh", "{\"refresh\":true}");
    try std.testing.expectEqual(@as(usize, 2), worker.pendingCount());
    try std.testing.expectEqual(@as(u64, 2), worker.eventGeneration());
    try std.testing.expectEqual(@as(u64, 0), worker.start_generation);
    var batch = worker.drain();
    defer deinitBatch(alloc, &batch);
    try std.testing.expectEqualStrings("owned", batch.items[0].root.payload.assistant_text.text);
    try std.testing.expectEqualStrings("refresh", batch.items[1].internal.kind);
    try std.testing.expectEqual(@as(usize, 0), worker.pendingCount());
    worker.requestStop();
    bus.publish(.{ .turn_id = 1, .at_ms = 3, .payload = .{ .assistant_text = .{ .text = "detached" } } });
    try std.testing.expectEqual(@as(usize, 0), worker.pendingCount());
    try std.testing.expectError(error.Cancelled, worker.enqueueInternal("late", "{}"));
    try std.testing.expectError(error.Cancelled, worker.start());
}

test "side agent worker starts lazily and cancellation joins without losing ownership" {
    const Fixture = struct {
        entered: std.Io.Event = .unset,
        count: std.atomic.Value(usize) = .init(0),
        fn run(raw: *anyopaque, worker: *Worker, batch: *Batch) anyerror!?i64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.count.fetchAdd(batch.items.len, .release);
            const io = io_mod.getIo();
            self.entered.set(io);
            while (!worker.cancel.load(.acquire)) {
                const seen = worker.epoch.load(.acquire);
                if (worker.cancel.load(.acquire)) break;
                io.futexWaitUncancelable(u32, &worker.epoch.raw, seen);
            }
            return null;
        }
    };
    const alloc = std.testing.allocator;
    var fixture: Fixture = .{};
    var worker = Worker.init(alloc, .{ .ctx = &fixture, .run = Fixture.run });
    defer worker.deinit();
    worker.start_policy = .lazy;
    try worker.enqueueInternal("refresh", "{}");
    try fixture.entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    worker.requestStop();
    worker.join();
    try std.testing.expectEqual(@as(u64, 1), worker.start_generation);
    try std.testing.expectEqual(@as(usize, 1), fixture.count.load(.acquire));
}

test "side agent snapshot publication is immutable and revisioned" {
    const alloc = std.testing.allocator;
    const Snapshot = struct { text: []const u8 };
    var publication: Publication(Snapshot) = .{};
    defer publication.deinit(alloc);
    var text = [_]u8{ 'm', 'a', 'p' };
    try publication.publish(alloc, .{ .text = &text });
    const revision = publication.revision();
    text[0] = 'X';
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const snapshot = (try publication.read(arena.allocator())).?;
    try std.testing.expectEqualStrings("map", snapshot.text);
    try publication.publish(alloc, .{ .text = "map" });
    try std.testing.expectEqual(revision, publication.revision());
    try publication.publish(alloc, .{ .text = "next" });
    try std.testing.expectEqual(revision + 1, publication.revision());
    try std.testing.expectEqualStrings("map", snapshot.text);
}

test "side agent JSON keyword guard changes only last user content and preserves caller fields" {
    const Fixture = struct {
        original: []const types.ChatMessage,
        expected: []const []const u8,
        borrowed: bool,
        telemetry_ctx: telemetry.Context,
        fn stream(raw: ?*anyopaque, _: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            try std.testing.expectEqual(self.telemetry_ctx.trace_id, request.trace_ctx.trace_id);
            try std.testing.expectEqual(self.telemetry_ctx.turn_id, request.trace_ctx.turn_id);
            try std.testing.expectEqual(self.telemetry_ctx.step_id, request.trace_ctx.step_id);
            try std.testing.expectEqual(self.telemetry_ctx.subagent_id, request.trace_ctx.subagent_id);
            try std.testing.expectEqual(self.expected.len, request.messages.len);
            try std.testing.expectEqual(self.borrowed, request.messages.ptr == self.original.ptr);
            try std.testing.expectEqualStrings("System JSON instruction is not an input message.", request.instructions[0].content.?);
            try request.data().validatePrompt();
            for (self.expected, request.messages, 0..) |content, message, index| {
                try std.testing.expectEqualStrings(content, message.content orelse "");
                if (index < self.original.len) {
                    var restored = message;
                    restored.content = self.original[index].content;
                    try std.testing.expect(std.meta.eql(self.original[index], restored));
                } else try std.testing.expectEqual(types.ChatRole.user, message.role);
            }
            return .{ .completed = .{ .completion = .{ .content = "{}", .finish_reason = .stop } } };
        }
    };
    const alloc = std.testing.allocator;
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "First request." },
        .{ .role = .assistant, .content = "Thinking." },
        .{ .role = .user, .content = "Last request.", .tool_name = "retained", .permission_feedback = true, .host_continuation = true, .restored_steering = true, .root_user_steering = "Original steering.", .context_origin = .user_turn, .standalone_response = true },
        .{ .role = .tool, .content = "Result.", .tool_call_id = "call-1" },
    };
    const cases = [_]struct { messages: []const types.ChatMessage, expected: []const []const u8, supported: bool = true, requested: bool = true, borrowed: bool = false }{
        .{ .messages = &messages, .expected = &.{ "First request.", "Thinking.", "Last request.\n\nrespond with json.", "Result." } },
        .{ .messages = &messages, .expected = &.{ "First request.", "Thinking.", "Last request.", "Result." }, .supported = false, .borrowed = true },
        .{ .messages = &messages, .expected = &.{ "First request.", "Thinking.", "Last request.", "Result." }, .requested = false, .borrowed = true },
        .{ .messages = &.{ .{ .role = .assistant, .content = "Earlier JsOn answer." }, .{ .role = .user, .content = "Keep me." } }, .expected = &.{ "Earlier JsOn answer.", "Keep me." }, .borrowed = true },
        .{ .messages = &.{.{ .role = .user, .content = "Existing json request." }}, .expected = &.{"Existing json request."}, .borrowed = true },
        .{ .messages = &.{.{ .role = .assistant, .content = "No user yet." }}, .expected = &.{ "No user yet.", "respond with json." } },
        .{ .messages = &.{}, .expected = &.{"respond with json."} },
        .{ .messages = &.{.{ .role = .user }}, .expected = &.{"respond with json."} },
    };
    const telemetry_ctx: telemetry.Context = .{ .trace_id = @splat(0x13), .span_id = @splat(0x27), .turn_id = 41, .step_id = 17, .subagent_id = 23 };
    for (cases) |case| {
        var fixture: Fixture = .{ .original = case.messages, .expected = case.expected, .borrowed = case.borrowed, .telemetry_ctx = telemetry_ctx };
        var route = try Route.init(alloc, .{ .stream_provider = .{ .context = &fixture, .stream_fn = Fixture.stream }, .model = "json-route", .capabilities = .{ .supports_json_object = case.supported } });
        defer route.deinit(alloc);
        var cancel = std.atomic.Value(bool).init(false);
        const content = (try complete(alloc, &route, case.messages, .{ .instructions = "System JSON instruction is not an input message.", .telemetry_ctx = telemetry_ctx, .cancel_flag = &cancel, .timeout_ms = 1000, .ledger = null, .origin = .general, .json_object = case.requested })).?;
        defer alloc.free(content);
        try std.testing.expectEqualStrings("{}", content);
    }
    try std.testing.expectEqualStrings("Last request.", messages[2].content.?);
}

test "side agent JSON message guard releases projections on allocation failure" {
    const Fixture = struct {
        fn prepare(alloc: Allocator) !void {
            const cases = [_][]const types.ChatMessage{
                &.{.{ .role = .user, .content = "Keep this input." }},
                &.{.{ .role = .user }},
                &.{.{ .role = .user, .content = "" }},
                &.{.{ .role = .assistant, .content = "No user yet." }},
                &.{},
            };
            for (cases) |messages| {
                var prepared = try JsonObjectMessages.init(alloc, messages, true);
                defer prepared.deinit(alloc);
                const last = prepared.messages[prepared.messages.len - 1];
                try std.testing.expectEqual(types.ChatRole.user, last.role);
                try std.testing.expect(std.ascii.indexOfIgnoreCase(last.content.?, "json") != null);
            }
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Fixture.prepare, .{});
}

test "side agent provider diagnostics survive owned HTTP and stream result teardown" {
    const Fixture = struct {
        streamed: bool,
        partial: bool,
        calls: usize = 0,

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.calls += 1;
            if (self.streamed) return .{ .completed = .{
                .completion = .{
                    .content = if (self.partial) try alloc.dupe(u8, "This partial answer must not escape.") else null,
                    .finish_reason = .provider_error,
                    .provider_failure_cause = .non_retryable,
                    .provider_failure_detail = try alloc.dupe(u8, "Provider rejected this request."),
                },
                .ownership = .owned,
            } };
            return .{ .failed = .{
                .kind = .invalid_request,
                .detail = try alloc.dupe(u8, "{\"error\":{\"message\":\"Provider rejected this request.\"}}"),
                .ownership = .owned,
            } };
        }
    };
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |streamed| {
        for ([_]bool{ false, true }) |partial| {
            var fixture: Fixture = .{ .streamed = streamed, .partial = partial };
            var route = try Route.init(alloc, .{ .stream_provider = .{ .context = &fixture, .stream_fn = Fixture.stream }, .model = "side-model", .api_key = "private-route-credential" });
            defer route.deinit(alloc);
            var cancel = std.atomic.Value(bool).init(false);
            var failure: CompletionFailure = .{ .reason = .empty_content };
            try std.testing.expect(try complete(alloc, &route, &.{.{ .role = .user, .content = "Private user prompt." }}, .{
                .instructions = "Private system instructions.",
                .cancel_flag = &cancel,
                .timeout_ms = 1000,
                .ledger = null,
                .origin = .general,
                .failure = &failure,
            }) == null);
            try std.testing.expectEqual(@as(usize, 1), fixture.calls);
            try std.testing.expectEqual(.provider_failure, failure.reason);
            try std.testing.expectEqualStrings(if (streamed) "non_retryable" else "invalid_request", failure.detail);
            try std.testing.expectEqualStrings("Provider rejected this request.", failure.providerDetail());
            try std.testing.expect(failure.providerDetailIsMessage());
            try std.testing.expect(!failure.providerDetailIsTruncated());
            const copied = failure;
            failure = .{ .reason = .empty_content };
            try std.testing.expectEqualStrings("Provider rejected this request.", copied.providerDetail());
            try std.testing.expect(copied.providerDetailIsMessage());
            try std.testing.expect(!copied.providerDetailIsTruncated());
            try std.testing.expect(failure.providerDetail().len == 0);
            try std.testing.expect(!failure.providerDetailIsMessage());
            try std.testing.expect(!failure.providerDetailIsTruncated());
            try std.testing.expect(std.ascii.indexOfIgnoreCase(copied.providerDetail(), "private") == null);
        }
    }
}

test "side agent HTTP diagnostic extracts provider message before bounding large response bodies" {
    const Fixture = struct {
        fn stream(_: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
            try request.admission.admit();
            const raw = "{\"request\":\"" ++ ("private-input-" ** 300) ++ "\",\"error\":{\"message\":\"Provider message with {json} after a large field.\"}}";
            return .{ .failed = .{ .kind = .provider_error, .detail = try alloc.dupe(u8, raw), .ownership = .owned } };
        }
    };
    const alloc = std.testing.allocator;
    var route = try Route.init(alloc, .{ .stream_provider = .{ .stream_fn = Fixture.stream }, .model = "side-model" });
    defer route.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(false);
    var failure: CompletionFailure = .{ .reason = .empty_content };
    try std.testing.expect(try complete(alloc, &route, &.{}, .{ .instructions = "Instructions.", .cancel_flag = &cancel, .timeout_ms = 1000, .ledger = null, .origin = .general, .failure = &failure }) == null);
    try std.testing.expectEqualStrings("provider_error", failure.detail);
    try std.testing.expectEqualStrings("Provider message with {json} after a large field.", failure.providerDetail());
    try std.testing.expect(failure.providerDetailIsMessage());
    try std.testing.expect(!failure.providerDetailIsTruncated());
    try std.testing.expect(std.mem.find(u8, failure.providerDetail(), "private-input") == null);
}

test "side agent bounds fallback provider diagnostics and handles streamed errors without a cause" {
    const Fixture = struct {
        detail: []const u8,
        streamed: bool,
        fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            if (self.streamed) return .{ .completed = .{ .completion = .{ .finish_reason = .provider_error, .provider_failure_detail = try alloc.dupe(u8, self.detail) }, .ownership = .owned } };
            return .{ .failed = .{ .kind = .invalid_request, .detail = try alloc.dupe(u8, self.detail), .ownership = .owned } };
        }
    };
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{ "", "Plain provider error.", "{malformed diagnostic", "invalid_request: messages[0] is invalid", "x" ** 4096, "private-echoed-user-prompt-" ** 120 };
    for (cases) |detail| {
        for ([_]bool{ false, true }) |streamed| {
            var fixture: Fixture = .{ .detail = detail, .streamed = streamed };
            var route = try Route.init(alloc, .{ .stream_provider = .{ .context = &fixture, .stream_fn = Fixture.stream }, .model = "side-model" });
            defer route.deinit(alloc);
            var cancel = std.atomic.Value(bool).init(false);
            var failure: CompletionFailure = .{ .reason = .empty_content };
            try std.testing.expect(try complete(alloc, &route, &.{}, .{ .instructions = "Instructions.", .cancel_flag = &cancel, .timeout_ms = 1000, .ledger = null, .origin = .general, .failure = &failure }) == null);
            try std.testing.expectEqual(.provider_failure, failure.reason);
            try std.testing.expectEqualStrings(if (streamed) "provider_error" else "invalid_request", failure.detail);
            try std.testing.expectEqualStrings(detail[0..@min(detail.len, 2048)], failure.providerDetail());
            try std.testing.expectEqual(streamed, failure.providerDetailIsMessage());
            try std.testing.expectEqual(detail.len > 2048, failure.providerDetailIsTruncated());
        }
    }
}

test "side worker and publication wake their explicit host observer" {
    const Counter = struct {
        calls: usize = 0,
        fn notify(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
        fn run(_: *anyopaque, _: *Worker, _: *Batch) !?i64 {
            return null;
        }
    };
    var counter: Counter = .{};
    const observer: WakeObserver = .{ .ctx = &counter, .notify_fn = Counter.notify };
    var publication: Publication(u8) = .{ .wake_observer = observer };
    defer publication.deinit(std.testing.allocator);
    try publication.publish(std.testing.allocator, 3);
    try std.testing.expectEqual(@as(usize, 1), counter.calls);
    // Equal immutable values do not publish or wake a second time.
    try publication.publish(std.testing.allocator, 3);
    try std.testing.expectEqual(@as(usize, 1), counter.calls);
    var worker = Worker.init(std.testing.allocator, .{ .ctx = &counter, .run = Counter.run });
    worker.wake_observer = observer;
    worker.notifyProgress();
    try std.testing.expectEqual(@as(usize, 2), counter.calls);
    worker.deinit();
}

test "dream frozen completion preserves root prefix and appends one user instruction" {
    const Fixture = struct {
        calls: usize = 0,

        fn snapshotContext(raw: ?*anyopaque, _: Allocator) !?*anyopaque {
            return raw;
        }

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) !stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            try request.admission.admit();
            try std.testing.expectEqualStrings("root-model", request.model);
            try std.testing.expectEqualStrings("root-session", request.session_id.?);
            try std.testing.expectEqual(@as(usize, 2), request.instructions.len);
            try std.testing.expectEqualStrings("First root system instruction.", request.instructions[0].content.?);
            try std.testing.expectEqualStrings("Second root system instruction.", request.instructions[1].content.?);
            try std.testing.expectEqual(@as(usize, 3), request.messages.len);
            try std.testing.expectEqualStrings("Original root user request.", request.messages[0].content.?);
            try std.testing.expectEqualStrings("Original root assistant response.", request.messages[1].content.?);
            try std.testing.expectEqual(types.ChatRole.user, request.messages[2].role);
            try std.testing.expectEqualStrings("[dream-distill] Return JSON goal and brief.", request.messages[2].content.?);
            try std.testing.expectEqual(@as(usize, 2), request.tools.advertised_names.len);
            try std.testing.expectEqualStrings("read_file", request.tools.advertised_names[0]);
            try std.testing.expectEqualStrings("dream", request.tools.advertised_names[1]);
            try std.testing.expectEqual(@as(usize, 1), request.tools.selected_dynamic.len);
            try std.testing.expectEqualStrings("kept_tool", request.tools.selected_dynamic[0].name);
            try std.testing.expectEqualStrings("Unchanged root tool definition.", request.tools.selected_dynamic[0].description);
            try std.testing.expectEqual(types.ToolChoice.auto, request.tool_choice);
            try std.testing.expectEqual(session_usage.FeatureOrigin.dream, request.usage_origin);
            try std.testing.expect(request.content_capture_limit == null);
            return .{ .completed = .{ .completion = .{
                .content = try alloc.dupe(u8, "unbounded host brief " ** 5000),
                .finish_reason = .stop,
            }, .ownership = .owned } };
        }
    };
    const alloc = std.testing.allocator;
    var fixture: Fixture = .{};
    var snapshot = try @import("runtime/review_scope.zig").Snapshot.init(alloc, .{
        .context = &fixture,
        .stream_fn = Fixture.stream,
        .snapshot_context_fn = Fixture.snapshotContext,
    }, .host_managed, "root-session", .{
        .model = "root-model",
        .instructions = &.{
            .{ .role = .system, .content = "First root system instruction." },
            .{ .role = .system, .content = "Second root system instruction." },
        },
        .messages = &.{
            .{ .role = .user, .content = "Original root user request." },
            .{ .role = .assistant, .content = "Original root assistant response." },
        },
        .tools = .{
            .advertised_names = &.{ "read_file", "dream" },
            .selected_dynamic = &.{.{ .name = "kept_tool", .description = "Unchanged root tool definition.", .input_schema = .{ .object = .empty } }},
        },
        .tool_choice = .auto,
        .provider_options = .{},
    });
    defer snapshot.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const content = (try completeFrozen(alloc, &snapshot, "[dream-distill] Return JSON goal and brief.", .{
        .instructions = "Must not replace the root system prefix.",
        .cancel_flag = &cancel,
        .timeout_ms = 1000,
        .ledger = null,
        .origin = .dream,
    })).?;
    defer alloc.free(content);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try std.testing.expectEqualStrings("unbounded host brief " ** 5000, content);
    try std.testing.expectEqual(@as(usize, 2), snapshot.data.messages.len);
    try std.testing.expectEqual(types.ToolChoice.auto, snapshot.data.tool_choice);
}

const FrozenToolCallTest = struct {
    calls: usize = 0,
    repeat_tools: bool,
    first_content: ?[]const u8,

    const provider_id = @import("../config/model_provider.zig").ProviderId.boundForTest("frozen-tools");
    const instruction = "[dream-distill] Return only JSON goal and brief.";
    const content = "{\"goal\":\"Keep the design local\",\"brief\":\"Preserve the original constraints.\"}";
    const replay = "{\"reasoning\":\"Preserve the actual tool-call reasoning.\"}";
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Exact frozen instructions." }};
    const prefix = [_]types.ChatMessage{
        .{ .role = .user, .content = "Exact frozen user request." },
        .{ .role = .assistant, .content = "Exact finalized root assistant." },
    };
    const tools: stream_provider.ToolSelection = .{
        .advertised_names = &.{ "read_file", "dream" },
        .selected_dynamic = &.{.{ .name = "kept_tool", .description = "Exact frozen tool schema.", .input_schema = .{ .object = .empty } }},
    };
    const tool_calls = [_]types.ToolCall{
        .{ .id = "unavailable_read", .name = "read_file", .arguments_json = "{\"path\":\"never-read.zig\"}" },
        .{ .id = "unavailable_dream", .name = "dream", .arguments_json = "{\"goal\":\"Never launch another dream\"}" },
    };

    fn snapshotContext(raw: ?*anyopaque, _: Allocator) !?*anyopaque {
        return raw;
    }

    fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) !stream_provider.Result {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        try request.admission.admit();
        try std.testing.expect(self.calls <= 2);
        try std.testing.expectEqualStrings("frozen-tools-model", request.model);
        try std.testing.expectEqualStrings("frozen-tools-session", request.session_id.?);
        try std.testing.expectEqualDeep(@as([]const types.ChatMessage, &instructions), request.instructions);
        try std.testing.expectEqualDeep(tools, request.tools);
        try std.testing.expectEqual(types.ToolChoice.auto, request.tool_choice);
        try std.testing.expectEqualDeep(@as([]const types.ChatMessage, &prefix), request.messages[0..prefix.len]);
        try std.testing.expectEqual(types.ChatRole.user, request.messages[prefix.len].role);
        try std.testing.expectEqualStrings(instruction, request.messages[prefix.len].content.?);
        if (self.calls == 1) {
            try std.testing.expectEqual(@as(usize, prefix.len + 1), request.messages.len);
            return (stream_provider.Result{ .completed = .{ .completion = .{
                .content = self.first_content,
                .tool_calls = &tool_calls,
                .provider_state_json = replay,
                .finish_reason = .tool_calls,
            } } }).dupe(alloc);
        }
        try std.testing.expectEqual(@as(usize, prefix.len + 2 + tool_calls.len), request.messages.len);
        const assistant = request.messages[prefix.len + 1];
        try std.testing.expectEqual(types.ChatRole.assistant, assistant.role);
        try std.testing.expectEqualDeep(self.first_content, assistant.content);
        try std.testing.expectEqualDeep(@as([]const types.ToolCall, &tool_calls), assistant.tool_calls);
        try std.testing.expectEqualStrings(replay, assistant.provider_replay.?.parts_json);
        try std.testing.expect(assistant.provider_replay.?.matches(.{ .provider = provider_id, .model = request.model }));
        for (tool_calls, request.messages[prefix.len + 2 ..]) |call, result| {
            try std.testing.expectEqual(types.ChatRole.tool, result.role);
            try std.testing.expectEqualStrings(call.id, result.tool_call_id.?);
            try std.testing.expectEqualStrings(call.name, result.tool_name.?);
            try std.testing.expectEqualStrings("Tools are unavailable for this request. Return only the response requested in the preceding user instruction.", result.content.?);
            try std.testing.expectEqual(@as(?types.PersistedToolStatus, .failure), result.tool_result_status);
        }
        return .{ .completed = .{ .completion = .{
            .content = content,
            .tool_calls = if (self.repeat_tools) &tool_calls else &.{},
            .finish_reason = if (self.repeat_tools) .tool_calls else .stop,
        } } };
    }

    fn run(repeat_tools: bool, first_content: ?[]const u8) !void {
        const alloc = std.testing.allocator;
        var fixture: @This() = .{ .repeat_tools = repeat_tools, .first_content = first_content };
        var snapshot = try @import("runtime/review_scope.zig").Snapshot.init(alloc, .{
            .context = &fixture,
            .name = "frozen-tools",
            .provider_id = provider_id,
            .stream_fn = stream,
            .snapshot_context_fn = snapshotContext,
        }, .host_managed, "frozen-tools-session", .{
            .model = "frozen-tools-model",
            .instructions = &instructions,
            .messages = &prefix,
            .tools = tools,
            .tool_choice = .auto,
            .provider_options = .{},
        });
        defer snapshot.deinit();
        var cancel: std.atomic.Value(bool) = .init(false);
        var failure: CompletionFailure = .{ .reason = .empty_content };
        const result = try completeFrozen(alloc, &snapshot, instruction, .{
            .instructions = "Must not replace the frozen prefix.",
            .cancel_flag = &cancel,
            .timeout_ms = 1000,
            .ledger = null,
            .origin = .dream,
            .failure = &failure,
        });
        defer if (result) |value| alloc.free(value);
        try std.testing.expectEqual(@as(usize, 2), fixture.calls);
        if (repeat_tools) {
            try std.testing.expect(result == null);
            try std.testing.expectEqual(@as(@FieldType(CompletionFailure, "reason"), .provider_failure), failure.reason);
            try std.testing.expectEqualStrings("frozen_distillation_tool_calls", failure.detail);
        } else {
            try std.testing.expectEqualStrings(content, result.?);
        }
        try std.testing.expectEqualDeep(@as([]const types.ChatMessage, &prefix), snapshot.data.messages);
        try std.testing.expectEqualDeep(@as([]const types.ChatMessage, &instructions), snapshot.data.instructions);
        try std.testing.expectEqualDeep(tools, snapshot.data.tools);
        try std.testing.expectEqual(types.ToolChoice.auto, snapshot.data.tool_choice);
    }
};

test "dream frozen completion pairs unavailable tool results, retries once with the unchanged prefix, and fails after repeated tool calls" {
    for ([_]?[]const u8{ null, FrozenToolCallTest.content }) |first_content| {
        try FrozenToolCallTest.run(false, first_content);
    }
    try FrozenToolCallTest.run(true, FrozenToolCallTest.content);
}

test "side agent lazy worker idle-exits between turns and respawns cleanly on next event" {
    const Fixture = struct {
        init_calls: std.atomic.Value(usize) = .init(0),
        processed: std.atomic.Value(usize) = .init(0),
        processed_event: std.Io.Event = .unset,

        fn initFn(raw: *anyopaque, _: *Worker) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.init_calls.fetchAdd(1, .release);
        }

        fn run(raw: *anyopaque, _: *Worker, batch: *Batch) anyerror!?i64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (batch.items.len != 0) {
                _ = self.processed.fetchAdd(batch.items.len, .release);
                self.processed_event.set(io_mod.getIo());
            }
            return null;
        }
    };
    const alloc = std.testing.allocator;
    var fixture: Fixture = .{};
    var worker = Worker.init(alloc, .{ .ctx = &fixture, .initialize = Fixture.initFn, .run = Fixture.run });
    defer worker.deinit();
    worker.start_policy = .lazy;
    worker.idle_exit_ms = 20;

    try worker.enqueueInternal("turn", "{\"n\":1}");
    try fixture.processed_event.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try std.testing.expectEqual(@as(usize, 1), fixture.processed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 1), worker.start_generation);

    // Wait for the lazy worker to observe the idle timeout and exit.
    try worker.idle_exited_event.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    worker.mutex.lockUncancelable(io_mod.getIo());
    try std.testing.expect(worker.thread_exited);
    worker.mutex.unlock(io_mod.getIo());

    // Enqueue a second event; the worker joins the exited thread and respawns.
    fixture.processed_event.reset();
    try worker.enqueueInternal("turn", "{\"n\":2}");
    try fixture.processed_event.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try std.testing.expectEqual(@as(usize, 2), fixture.processed.load(.acquire));
    try std.testing.expectEqual(@as(u64, 2), worker.start_generation);
    try std.testing.expectEqual(@as(usize, 1), fixture.init_calls.load(.acquire));

    // Allow the second thread to idle-exit too, then verify deinit joins cleanly.
    try worker.idle_exited_event.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    worker.mutex.lockUncancelable(io_mod.getIo());
    try std.testing.expect(worker.thread_exited);
    worker.mutex.unlock(io_mod.getIo());
}
