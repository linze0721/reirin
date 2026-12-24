//! Optional pre-adoption side call. Jobs own every byte they use and remain at
//! stable addresses until their provider has returned, including after Escape.
const app_state = @import("../app/app_state.zig");
const std = @import("std");
const correction = @import("../prompt_correction.zig");
const side_agent = @import("../agent/side_agent.zig");
const stream_provider = @import("../agent/stream_provider.zig");
const review_scope = @import("../agent/runtime/review_scope.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const file_index = @import("../workspace/file_index.zig");
const app_locale = @import("../app/app_locale.zig");
const messages = @import("../i18n/messages/app_input.zig");
const types = @import("../shared/types.zig");
const io_mod = @import("../shared/io.zig");
const host_target = @import("../hosts/target.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const i18n = @import("../i18n/i18n.zig");
const text_utils = @import("../shared/text_utils.zig");
const display_width = @import("../shared/display_width.zig");
const command_output_content = @import("../tooling/command_output_content.zig");
const localized_text = @import("../i18n/localized_text.zig");

const Allocator = std.mem.Allocator;
const timeout_ms: i64 = 10_000;
const max_terms = 400;
const max_context_bytes = 12 * 1024;

const FailureReason = enum {
    provider_error,
    transport_error,
    timeout,
    invalid_response,
    credentials_unavailable,
    model_not_found,
    internal_error,
};

const Failure = struct {
    reason: ?FailureReason = null,
    bytes: [1024]u8 = undefined,
    len: usize = 0,

    fn init(alloc: Allocator, reason: ?FailureReason, raw: []const u8, sensitive: []const []const u8) Failure {
        var result: Failure = .{ .reason = reason };
        if (raw.len == 0) return result;
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const safe = sanitizeFailureDetail(arena, raw, sensitive) catch |err| {
            telemetry.log(.warn, "prompt_correction", .{}, "failure_detail_sanitize_failed err={s}", .{@errorName(err)});
            return result;
        };
        const clipped = text_utils.prefixTerminalSafeByWidth(safe, 200);
        const truncated = clipped.len < safe.len or safe.len > result.bytes.len;
        const prefix = if (truncated) text_utils.prefixTerminalSafeByWidth(safe, 197) else clipped;
        const bounded = text_utils.utf8PrefixByBytes(prefix, result.bytes.len - 3);
        @memcpy(result.bytes[0..bounded.len], bounded);
        result.len = bounded.len;
        if (truncated or bounded.len < prefix.len) {
            @memcpy(result.bytes[result.len..][0..3], "...");
            result.len += 3;
        }
        return result;
    }

    fn detail(self: *const Failure) []const u8 {
        return self.bytes[0..self.len];
    }

    fn reasonMessage(self: *const Failure) ?messages.Msg {
        return switch (self.reason orelse return null) {
            .provider_error => .prompt_correction_reason_provider_error,
            .transport_error => .prompt_correction_reason_transport_error,
            .timeout => .prompt_correction_reason_timeout,
            .invalid_response => .prompt_correction_reason_invalid_response,
            .credentials_unavailable => .prompt_correction_reason_credentials_unavailable,
            .model_not_found => .prompt_correction_reason_model_not_found,
            .internal_error => .prompt_correction_reason_internal_error,
        };
    }
};

fn normalizedDiagnostic(alloc: Allocator, raw: []const u8) ![]const u8 {
    const Sink = struct {
        writer: *std.Io.Writer,

        pub fn appendText(self: *@This(), bytes: []const u8) !void {
            try self.writer.writeAll(bytes);
        }

        pub fn finishLine(self: *@This()) !void {
            try self.writer.writeByte(' ');
        }

        pub fn replaceLine(self: *@This()) !void {
            try self.writer.writeByte(' ');
        }
    };
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var sink: Sink = .{ .writer = &out.writer };
    var decoder: command_output_content.Decoder = .{};
    try decoder.append(raw, &sink);
    try decoder.finish(&sink);
    return (try text_utils.encodeTerminalSafeInline(alloc, out.written(), 16 * 1024)).bytes;
}

fn sanitizeFailureDetail(alloc: Allocator, raw: []const u8, sensitive: []const []const u8) ![]const u8 {
    const normalized = try normalizedDiagnostic(alloc, raw);
    var needles: [15][]const u8 = undefined;
    var count: usize = 0;
    std.debug.assert(sensitive.len <= needles.len / 3);
    for (sensitive) |value| {
        if (value.len == 0) continue;
        needles[count] = value;
        needles[count + 1] = try normalizedDiagnostic(alloc, value);
        var json: std.Io.Writer.Allocating = .init(alloc);
        defer json.deinit();
        try std.json.Stringify.value(value, .{}, &json.writer);
        const encoded = try json.toOwnedSlice();
        needles[count + 2] = try normalizedDiagnostic(alloc, encoded[1 .. encoded.len - 1]);
        count += 3;
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var index: usize = 0;
    while (index < normalized.len) {
        var matched: usize = 0;
        for (needles[0..count]) |needle| {
            if (needle.len > matched and std.mem.startsWith(u8, normalized[index..], needle)) matched = needle.len;
        }
        if (matched > 0) {
            try out.writer.writeAll("[redacted]");
            index += matched;
        } else {
            try out.writer.writeByte(normalized[index]);
            index += 1;
        }
    }
    return text_utils.maskSecrets(alloc, try out.toOwnedSlice());
}

fn providerFailureDetail(alloc: Allocator, failure: *const side_agent.CompletionFailure) ![]const u8 {
    if (failure.providerDetailIsTruncated()) return failure.detail;
    const raw = std.mem.trim(u8, failure.providerDetail(), " \t\r\n");
    if (raw.len == 0) return failure.detail;
    if (failure.providerDetailIsMessage()) return raw;
    if (std.mem.startsWith(u8, raw, "<") or std.mem.startsWith(u8, raw, "\"")) return failure.detail;
    // A fallback body may contain echoed request fields; never publish it.
    if (std.mem.findScalar(u8, raw, '{') != null or std.mem.findScalar(u8, raw, '[') != null) {
        const ErrorBody = struct { @"error": ?struct { message: ?[]const u8 = null } = null };
        const parsed = std.json.parseFromSlice(ErrorBody, alloc, raw, .{ .ignore_unknown_fields = true }) catch |err| {
            telemetry.log(.warn, "prompt_correction", .{}, "provider_failure_detail_parse_failed err={s}", .{@errorName(err)});
            return failure.detail;
        };
        defer parsed.deinit();
        if (parsed.value.@"error") |provider_error| {
            if (provider_error.message) |message| return try alloc.dupe(u8, message);
        }
        return failure.detail;
    }
    return raw;
}

const Route = union(enum) {
    plain: side_agent.Route,
    frozen: review_scope.Snapshot,

    fn deinit(self: *Route, alloc: Allocator) void {
        switch (self.*) {
            .plain => |*route| route.deinit(alloc),
            .frozen => |*snapshot| snapshot.deinit(),
        }
    }
};

const Job = struct {
    alloc: Allocator,
    turn_id: u64,
    route: Route,
    original: []u8,
    masked: correction.Masked,
    input: []u8,
    started_ms: i64,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    result: ?correction.Result = null,
    failure: ?Failure = null,
    thread: ?std.Thread = null,
    next: ?*Job = null,

    /// Takes ownership of route only after successfully constructing the job.
    fn create(alloc: Allocator, turn_id: u64, route: Route, original: []const u8, terms: []const u8) !*Job {
        const text = try alloc.dupe(u8, original);
        errdefer alloc.free(text);
        var masked = try correction.mask(alloc, original);
        errdefer masked.deinit(alloc);
        var writer: std.Io.Writer.Allocating = .init(alloc);
        defer writer.deinit();
        if (route == .frozen) try writer.writer.writeAll("[prompt-correction]\nDo not call tools.\n" ++ correction.system_prompt ++ "\n\n");
        try std.json.Stringify.value(.{ .prompt = masked.text, .workspace_terms = terms }, .{}, &writer.writer);
        const input = try writer.toOwnedSlice();
        errdefer alloc.free(input);
        const self = try alloc.create(Job);
        self.* = .{ .alloc = alloc, .turn_id = turn_id, .route = route, .original = text, .masked = masked, .input = input, .started_ms = io_mod.milliTimestamp() };
        return self;
    }

    fn run(self: *Job) void {
        self.perform() catch |err| {
            telemetry.log(.err, "prompt_correction", .{ .turn_id = self.turn_id }, "perform_failed err={s}", .{@errorName(err)});
            self.setFailure(.internal_error, @errorName(err));
        };
        self.done.store(true, .release);
    }

    fn perform(self: *Job) !void {
        const remaining_ms = timeout_ms - (io_mod.milliTimestamp() - self.started_ms);
        if (remaining_ms <= 0) {
            self.setFailure(.timeout, "");
            return;
        }
        var failure: side_agent.CompletionFailure = .{ .reason = .empty_content };
        const options = switch (self.route) {
            .plain => |*route| &route.provider_options,
            .frozen => |*snapshot| &snapshot.data.provider_options,
        };
        telemetry.log(.info, "prompt_correction", .{ .turn_id = self.turn_id }, "request prefix={s} effort={s}", .{ @tagName(self.route), if (options.reasoning) |*effort| effort.label() else "default" });
        const request: side_agent.CompletionRequest = .{
            .instructions = correction.system_prompt,
            .telemetry_ctx = .{ .turn_id = self.turn_id },
            .cancel_flag = &self.cancel,
            .timeout_ms = remaining_ms,
            // Like composer completion, this transient side call must not borrow
            // a session ledger that can be replaced while cancellation drains.
            .ledger = null,
            .origin = .general,
            .json_object = true,
            .failure = &failure,
        };
        const content = (try switch (self.route) {
            .plain => |*route| side_agent.complete(self.alloc, route, &.{.{ .role = .user, .content = self.input }}, request),
            .frozen => |*snapshot| side_agent.completeFrozen(self.alloc, snapshot, self.input, request),
        }) orelse {
            if (self.cancel.load(.acquire)) return;
            switch (failure.reason) {
                .cancelled => {},
                .empty_content => self.setFailure(null, ""),
                .transport_error, .provider_failure => {
                    if (failure.reason == .transport_error and std.mem.eql(u8, failure.detail, "Timeout")) {
                        self.setFailure(.timeout, "");
                        return;
                    }
                    const reason: FailureReason = if (failure.reason == .provider_failure) .provider_error else .transport_error;
                    // A provider can echo fragments of the frozen conversation.
                    // Only publish the static failure reason for that request.
                    if (self.route == .frozen) {
                        self.setFailure(reason, "");
                        return;
                    }
                    var arena_state = std.heap.ArenaAllocator.init(self.alloc);
                    defer arena_state.deinit();
                    const detail = try providerFailureDetail(arena_state.allocator(), &failure);
                    self.setFailure(reason, detail);
                },
            }
            return;
        };
        defer self.alloc.free(content);
        if (self.cancel.load(.acquire)) return;
        switch (try correction.validateResponse(self.alloc, self.original, self.masked, content)) {
            .invalid => {
                self.setFailure(.invalid_response, "");
            },
            .unchanged => {},
            .corrected => |result| self.result = result,
        }
    }

    fn setFailure(self: *Job, reason: ?FailureReason, detail: []const u8) void {
        if (self.cancel.load(.acquire)) return;
        self.failure = Failure.init(self.alloc, reason, detail, switch (self.route) {
            .plain => |*route| &.{ self.original, self.masked.text, self.input, route.api_key orelse "", route.account_id orelse "" },
            .frozen => &.{},
        });
    }

    fn destroy(self: *Job) void {
        if (self.thread) |thread| thread.join();
        if (self.result) |*result| result.deinit(self.alloc);
        self.route.deinit(self.alloc);
        self.masked.deinit(self.alloc);
        self.alloc.free(self.original);
        self.alloc.free(self.input);
        self.alloc.destroy(self);
    }
};

pub const State = struct {
    active: ?*Job = null,
    retired: ?*Job = null,
    settled_turn_id: u64 = 0,
    preparing: ?struct { turn_id: u64, started_ms: i64 } = null,

    /// Only finished jobs are joined by the session collector.
    pub fn reap(self: *State) void {
        var link = &self.retired;
        while (link.*) |job| {
            if (!job.done.load(.acquire)) {
                link = &job.next;
                continue;
            }
            link.* = job.next;
            job.destroy();
        }
    }

    fn retireActive(self: *State) void {
        self.preparing = null;
        const job = self.active orelse return;
        self.active = null;
        job.cancel.store(true, .release);
        job.next = self.retired;
        self.retired = job;
    }

    pub fn cancel(self: *State) void {
        self.retireActive();
        self.settled_turn_id = 0;
        self.reap();
    }

    /// Full teardown only, before provider contexts and credentials are freed.
    pub fn deinit(self: *State) void {
        self.retireActive();
        while (self.retired) |job| {
            self.retired = job.next;
            job.destroy();
        }
        self.* = .{};
    }

    pub fn checking(self: *const State, turn_id: u64) bool {
        if (self.active) |job| return job.turn_id == turn_id;
        return if (self.preparing) |preparing| preparing.turn_id == turn_id else false;
    }

    pub fn scheduleWake(self: *const State, schedule: anytype, now_ms: i64) void {
        if (self.active) |job| {
            if (job.done.load(.acquire)) return schedule.wakeNow();
            schedule.dueAt(job.started_ms + timeout_ms, now_ms);
        } else if (self.preparing) |preparing| {
            schedule.dueAt(preparing.started_ms + timeout_ms, now_ms);
        }
    }
};

/// Copies names exclusively from the existing index. Matching token prefixes
/// rank first, then the readable prefix fills the remaining bounded vocabulary.
fn indexedTerms(alloc: Allocator, index: *const file_index.FileIndex, prompt: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(alloc);
    var results: [max_terms]file_index.SearchResult = undefined;
    var spans: [4096]file_index.MatchSpan = undefined;
    var tokens = std.mem.tokenizeAny(u8, prompt, " \t\r\n.,:;!?()[]{}\"'`/\\");
    var queries: usize = 0;
    while (tokens.next()) |token| {
        if (queries == 24 or seen.count() == max_terms) break;
        if (token.len < 3 or token.len > 64) continue;
        queries += 1;
        const count = try index.searchTyped(token[0..@min(token.len, 4)], results[0..16], &spans);
        try appendTerms(alloc, &out, &seen, results[0..count]);
    }
    const count = try index.searchTyped("", &results, &.{});
    try appendTerms(alloc, &out, &seen, results[0..count]);
    return out.toOwnedSlice(alloc);
}

fn appendTerms(alloc: Allocator, out: *std.ArrayList(u8), seen: *std.StringHashMapUnmanaged(void), results: []const file_index.SearchResult) !void {
    for (results) |item| {
        if (seen.count() == max_terms) return;
        if (item.kind != .file or seen.contains(item.path)) continue;
        if (item.path.len + 1 > max_context_bytes - out.items.len) continue;
        try seen.put(alloc, item.path, {});
        try out.appendSlice(alloc, item.path);
        try out.append(alloc, '\n');
    }
}

/// Protected skill bytes must survive intact. Reject an ambiguous remap rather
/// than accidentally binding a different occurrence of the same skill name.
fn applyResult(draft: anytype, result: *correction.Result) bool {
    var cursor: usize = 0;
    for (draft.skill_display_spans) |span| {
        if (span.raw_start > span.raw_end or span.raw_end > draft.prompt.len) return false;
        const token = draft.prompt[span.raw_start..span.raw_end];
        const start = std.mem.find(u8, result.corrected[cursor..], token) orelse return false;
        const absolute = cursor + start;
        if (std.mem.find(u8, result.corrected[absolute + token.len ..], token) != null) return false;
        cursor = absolute + token.len;
    }
    cursor = 0;
    for (draft.skill_display_spans) |*span| {
        const token = draft.prompt[span.raw_start..span.raw_end];
        const start = cursor + std.mem.find(u8, result.corrected[cursor..], token).?;
        span.raw_start = start;
        span.raw_end = start + token.len;
        cursor = span.raw_end;
    }
    draft.correction = .{ .original = draft.prompt, .edits = result.edits };
    draft.prompt = @constCast(result.corrected);
    result.* = .{ .corrected = &.{}, .edits = &.{} };
    return true;
}

pub fn Runtime(comptime App: type) type {
    return struct {
        pub fn eligible(app: *const App, prompt: []const u8) bool {
            return !host_target.is_wasm and app_state.state(&app).prompt_correction and correction.shouldCorrect(prompt);
        }

        pub fn collect(app: *App, draft: anytype) bool {
            return collectAt(app, draft, io_mod.milliTimestamp());
        }

        fn collectAt(app: *App, draft: anytype, now_ms: i64) bool {
            if (comptime host_target.is_wasm) return true;
            const state = &app.submission.correction;
            state.reap();
            if (state.settled_turn_id == draft.turn_id) return true;
            if (!eligible(app, draft.prompt)) {
                state.retireActive();
                state.settled_turn_id = draft.turn_id;
                return true;
            }
            if (state.active) |job| {
                if (job.turn_id != draft.turn_id) {
                    state.retireActive();
                } else if (job.done.load(.acquire)) {
                    state.active = null;
                    state.preparing = null;
                    state.settled_turn_id = draft.turn_id;
                    defer job.destroy();
                    if (job.result) |*result| {
                        if (!applyResult(draft, result)) {
                            job.setFailure(.invalid_response, "");
                        }
                    }
                    if (job.failure) |*failure| notice(app, failure);
                    return true;
                } else if (now_ms - job.started_ms >= timeout_ms) {
                    state.retireActive();
                    state.settled_turn_id = draft.turn_id;
                    fail(app, .timeout, "");
                    return true;
                } else return false;
            }
            if (state.preparing == null or state.preparing.?.turn_id != draft.turn_id) {
                state.preparing = .{ .turn_id = draft.turn_id, .started_ms = now_ms };
            }
            if (now_ms - state.preparing.?.started_ms >= timeout_ms) {
                state.retireActive();
                state.settled_turn_id = draft.turn_id;
                fail(app, .timeout, "");
                return true;
            }
            // Start the existing workspace discovery even when the file picker
            // has never opened. Its published prefix is sufficient vocabulary;
            // a failed index only drops file names, so text is still corrected.
            app.startFileIndex() catch |err| telemetry.event(.warn, "prompt-correction", "workspace_terms_unavailable", .{ .turn_id = draft.turn_id }, "err={s}", .{@errorName(err)});
            if (comptime @hasDecl(App, "fileIndexReady")) if (!app.fileIndexReady()) return false;
            if (app.fileIndex().count() == 0) switch (app.fileIndex().currentState()) {
                .idle, .loading => return false,
                .failed => telemetry.event(.warn, "prompt-correction", "workspace_terms_unavailable", .{ .turn_id = draft.turn_id }, "", .{}),
                .ready => {},
            };
            // Credential preparation normally follows adoption. Admit the main
            // route independently here, without ever starting the root worker.
            const readiness = App.collectPendingPromptCredential(app) catch |err| {
                telemetry.log(.err, "prompt_correction", .{ .turn_id = draft.turn_id }, "credential_preparation_failed err={s}", .{@errorName(err)});
                state.retireActive();
                state.settled_turn_id = draft.turn_id;
                fail(app, .credentials_unavailable, @errorName(err));
                return true;
            };
            switch (readiness) {
                .pending => return false,
                .rejected => {
                    state.retireActive();
                    state.settled_turn_id = draft.turn_id;
                    fail(app, .credentials_unavailable, "");
                    return true;
                },
                .current => {},
            }
            start(app, draft) catch |err| {
                telemetry.log(.err, "prompt_correction", .{ .turn_id = draft.turn_id }, "start_failed err={s}", .{@errorName(err)});
                state.retireActive();
                state.settled_turn_id = draft.turn_id;
                const reason: FailureReason = switch (err) {
                    error.CorrectionProviderUnavailable => .model_not_found,
                    else => .internal_error,
                };
                fail(app, reason, @errorName(err));
                return true;
            };
            return false;
        }

        fn start(app: *App, draft: anytype) !void {
            const snapshot = app.correctionSnapshot() catch |err| blk: {
                if (err == error.OutOfMemory) return err;
                telemetry.log(.debug, "prompt_correction", .{ .turn_id = draft.turn_id }, "root_prefix_unavailable err={s}", .{@errorName(err)});
                break :blk null;
            };
            const job = blk: {
                var route: Route = if (snapshot) |frozen| .{ .frozen = frozen } else .{ .plain = try side_agent.Route.init(app.alloc, try app.correctionRoute()) };
                errdefer route.deinit(app.alloc);
                const terms = try indexedTerms(app.alloc, app.fileIndex(), draft.prompt);
                defer app.alloc.free(terms);
                break :blk try Job.create(app.alloc, draft.turn_id, route, draft.prompt, terms);
            };
            errdefer job.destroy();
            job.started_ms = app.submission.correction.preparing.?.started_ms;
            job.thread = try io_mod.spawnThread(.{}, Job.run, .{job});
            app.submission.correction.active = job;
        }

        pub fn bypass(app: *App) bool {
            const pending = app.submission.pending orelse return false;
            const state = &app.submission.correction;
            if (!state.checking(pending.draft.turn_id) and
                (state.settled_turn_id == pending.draft.turn_id or !eligible(app, pending.draft.prompt))) return false;
            state.retireActive();
            state.settled_turn_id = pending.draft.turn_id;
            return true;
        }

        fn fail(app: *App, reason: FailureReason, detail: []const u8) void {
            const failure = Failure.init(app.alloc, reason, detail, &.{});
            notice(app, &failure);
        }

        fn notice(app: *App, failure: *const Failure) void {
            const reason = failure.reasonMessage();
            const reason_text = if (reason) |id| switch (id) {
                inline else => |key| messages.text(.en, key),
            } else "";
            telemetry.log(.err, "prompt_correction", .{}, "failed reason={s} detail_bytes={d}", .{ reason_text, failure.detail().len });
            var args: [2]localized_text.Arg = undefined;
            const body = if (reason) |id| blk: {
                args[0] = .{ .text = localized_text.text(.app_input, @tagName(id)) };
                if (failure.detail().len > 0) {
                    args[1] = .{ .string = failure.detail() };
                    break :blk localized_text.format(.app_input, "prompt_correction_failed_detail", &args);
                }
                break :blk localized_text.format(.app_input, "prompt_correction_failed_reason", args[0..1]);
            } else localized_text.text(.app_input, "prompt_correction_unavailable");
            app.writeDomainNotice(.{
                .topic = "prompt-correction",
                .tone = .information,
                .body = body,
            }, true) catch |err| {
                telemetry.log(.err, "prompt_correction", .{}, "notice_failed err={s}", .{@errorName(err)});
            };
        }
    };
}

const TestWakeSchedule = struct {
    due: ?i64 = null,
    now: i64 = 0,

    pub fn wakeNow(self: *@This()) void {
        self.due = 0;
        self.now = 0;
    }

    pub fn dueAt(self: *@This(), deadline: i64, now: i64) void {
        self.due = deadline;
        self.now = now;
    }

    fn timeoutMs(self: @This()) i32 {
        return if (self.due) |due| @intCast(@max(0, due - self.now)) else -1;
    }
};

const TestProvider = struct {
    mode: enum { failed, blocked_failed, stream_failed, invalid, unchanged, corrected, blocked } = .failed,
    entered: std.atomic.Value(u32) = .init(0),
    release: std.atomic.Value(u32) = .init(0),
    calls: usize = 0,
    efforts: ?[]const types.ReasoningEffort = null,
    expected_effort: ?[]const u8 = null,
    failure_detail: ?[]const u8 = null,
    api_key: ?[]const u8 = null,

    fn stream(raw: ?*anyopaque, _: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
        const self: *TestProvider = @ptrCast(@alignCast(raw.?));
        self.entered.store(1, .release);
        io_mod.getIo().futexWake(u32, &self.entered.raw, 1);
        try request.admission.admit();
        self.calls += 1;
        if (self.expected_effort) |effort| {
            try std.testing.expectEqualStrings(effort, request.provider_options.reasoning.?.label());
        } else try std.testing.expect(request.provider_options.reasoning == null);
        if (self.mode == .blocked or self.mode == .blocked_failed) {
            while (self.release.load(.acquire) == 0) io_mod.getIo().futexWaitUncancelable(u32, &self.release.raw, 0);
        }
        return switch (self.mode) {
            .failed, .blocked_failed => .{ .failed = .{ .kind = .invalid_request, .detail = if (self.failure_detail) |detail| @constCast(detail) else null } },
            .stream_failed => .{ .completed = .{ .completion = .{ .finish_reason = .provider_error, .provider_failure_detail = self.failure_detail } } },
            .invalid => .{ .completed = .{ .completion = .{ .content = "not JSON", .finish_reason = .stop } } },
            .unchanged => .{ .completed = .{ .completion = .{ .content = "{\"corrected\":\"Please fix the typo in this sentence.\",\"edits\":[]}", .finish_reason = .stop } } },
            .corrected, .blocked => .{ .completed = .{ .completion = .{ .content = "{\"corrected\":\"Please fix the typo in this sentence.\",\"edits\":[{\"from\":\"sentense\",\"to\":\"sentence\"}]}", .finish_reason = .stop } } },
        };
    }

    fn waitEntered(self: *TestProvider) void {
        while (self.entered.load(.acquire) == 0) io_mod.getIo().futexWaitUncancelable(u32, &self.entered.raw, 0);
    }

    fn unblock(self: *TestProvider) void {
        self.release.store(1, .release);
        io_mod.getIo().futexWake(u32, &self.release.raw, 1);
    }
};

const TestDraft = struct {
    turn_id: u64 = 41,
    prompt: []u8,
    correction: ?types.PromptCorrection = null,
    skill_display_spans: []@import("../agent/worker_runtime.zig").SkillDisplaySpan = &.{},

    fn deinit(self: *TestDraft, alloc: Allocator) void {
        if (self.correction) |value| types.freePromptCorrection(alloc, value);
        alloc.free(self.prompt);
    }
};

const TestApp = struct {
    alloc: Allocator,
    locale: i18n.Locale = .en,
    fixture: *TestProvider,
    prompt_correction: bool = true,
    effort: types.ReasoningEffort = .auto,
    submission: struct { correction: State = .{}, pending: ?struct { draft: TestDraft } = null } = .{},
    file_index: file_index.FileIndex = .{},
    notice_count: usize = 0,
    last_notice: ?[]u8 = null,
    last_semantic_notice: ?types.SemanticNotice = null,
    index_ready: bool = true,

    pub fn fileIndex(self: *TestApp) *file_index.FileIndex {
        return &self.file_index;
    }

    pub fn startFileIndex(self: *TestApp) !void {
        if (!self.index_ready or self.file_index.currentState() != .idle) return;
        try self.file_index.buildFromRaw(self.alloc, "retry_scheduler.zig\n");
    }

    pub fn correctionSnapshot(_: *TestApp) error{OutOfMemory}!?review_scope.Snapshot {
        return null;
    }

    pub fn correctionRoute(self: *TestApp) error{CorrectionProviderUnavailable}!side_agent.RouteSpec {
        const efforts = self.fixture.efforts orelse &.{ types.ReasoningEffort.literal("high"), types.ReasoningEffort.literal("low") };
        const capabilities: model_capabilities.Capabilities = .{ .supports_json_object = true, .supports_reasoning = true, .reasoning_efforts = .fromSlice(efforts) };
        return .{
            .stream_provider = .{ .context = self.fixture, .stream_fn = TestProvider.stream },
            .model = "test-model",
            .api_key = self.fixture.api_key,
            .credential_source = .host_managed,
            .capabilities = capabilities,
            .provider_options = model_capabilities.resolveProviderOptionsForCapabilities(capabilities, self.effort, false),
        };
    }

    pub fn collectPendingPromptCredential(_: *TestApp) !enum { pending, rejected, current } {
        return .current;
    }

    pub fn writeDomainNotice(self: *TestApp, notice_value: types.SemanticNotice, _: bool) !void {
        const body = try notice_value.body.render(self.alloc, app_locale.locale(self));
        errdefer self.alloc.free(body);
        const semantic = try types.dupeSemanticNotice(self.alloc, notice_value);
        if (self.last_semantic_notice) |previous| types.freeSemanticNotice(self.alloc, previous);
        self.last_semantic_notice = semantic;
        if (self.last_notice) |previous| self.alloc.free(previous);
        self.last_notice = body;
        self.notice_count += 1;
    }

    fn init(alloc: Allocator, fixture: *TestProvider, prompt: []const u8) !TestApp {
        return .{ .alloc = alloc, .fixture = fixture, .submission = .{ .pending = .{ .draft = .{ .prompt = try alloc.dupe(u8, prompt) } } } };
    }

    fn joinActive(self: *TestApp) void {
        const job = self.submission.correction.active.?;
        job.thread.?.join();
        job.thread = null;
    }

    fn deinit(self: *TestApp) void {
        self.fixture.unblock();
        self.submission.correction.deinit();
        if (self.submission.pending) |*pending| pending.draft.deinit(self.alloc);
        self.file_index.deinit(self.alloc);
        if (self.last_notice) |body| self.alloc.free(body);
        if (self.last_semantic_notice) |notice_value| types.freeSemanticNotice(self.alloc, notice_value);
    }
};

const TraceCapture = struct {
    const test_env = @import("../shared/test_env.zig");
    tmp: std.testing.TmpDir,
    path: []u8,

    fn start(alloc: Allocator, name: []const u8) !TraceCapture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try test_env.dirJoinPath(alloc, tmp.dir, name);
        telemetry.configure(.{ .enabled = false });
        telemetry.setLogPath(path);
        return .{ .tmp = tmp, .path = path };
    }

    fn read(self: *const TraceCapture, alloc: Allocator) ![]u8 {
        telemetry.flush();
        return test_env.readAbsoluteFile(alloc, self.path, 1024 * 1024);
    }

    fn stop(self: *TraceCapture, alloc: Allocator) void {
        telemetry.setLogPath("");
        telemetry.configure(.{});
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};

/// Counts the `failed reason=` lines the runtime logged and checks each is an
/// error that carries only a detail byte count, never the detail itself. When
/// `exact_body` is set, every such line must equal it.
fn expectMetadataOnlyFailureLogs(alloc: Allocator, trace: []const u8, expected_count: usize, exact_body: ?[]const u8) !void {
    var failure_count: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, trace, '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(struct {
            type: []const u8,
            scope: ?[]const u8 = null,
            level: ?[]const u8 = null,
            body: ?[]const u8 = null,
        }, alloc, line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        if (!std.mem.eql(u8, parsed.value.type, "log") or !std.mem.eql(u8, parsed.value.scope orelse "", "prompt_correction")) continue;
        if (!std.mem.startsWith(u8, parsed.value.body orelse "", "failed reason=")) continue;
        try std.testing.expectEqualStrings("error", parsed.value.level.?);
        try std.testing.expect(std.mem.find(u8, parsed.value.body.?, " detail_bytes=") != null);
        try std.testing.expect(std.mem.find(u8, parsed.value.body.?, " detail=") == null);
        if (exact_body) |body| try std.testing.expectEqualStrings(body, parsed.value.body.?);
        failure_count += 1;
    }
    try std.testing.expectEqual(expected_count, failure_count);
}

/// Starts the correction, waits for the provider thread, and collects the
/// result twice to prove adoption happens at most once.
fn runToCompletion(app: *TestApp, draft: *TestDraft) !void {
    try std.testing.expect(!Runtime(TestApp).collect(app, draft));
    app.joinActive();
    try std.testing.expect(Runtime(TestApp).collect(app, draft));
    try std.testing.expect(Runtime(TestApp).collect(app, draft));
}

test "prompt correction provider failure and invalid JSON retain original with one notice" {
    for ([_]@FieldType(TestProvider, "mode"){ .failed, .invalid }) |mode| {
        var provider: TestProvider = .{ .mode = mode };
        var app = try TestApp.init(std.testing.allocator, &provider, "Please fix the typo in this sentense.");
        defer app.deinit();
        const draft = &app.submission.pending.?.draft;
        try runToCompletion(&app, draft);
        try std.testing.expectEqualStrings("Please fix the typo in this sentense.", draft.prompt);
        try std.testing.expect(draft.correction == null);
        try std.testing.expectEqual(@as(usize, 1), app.notice_count);
        try std.testing.expectEqual(@as(usize, 1), provider.calls);
    }
}

test "standalone prompt correction uses the conversation effort without logging the draft" {
    const alloc = std.testing.allocator;
    const Effort = types.ReasoningEffort;
    var trace_capture = try TraceCapture.start(alloc, "correction-effort-telemetry.jsonl");
    defer trace_capture.stop(alloc);

    const cases = [_]struct { effort: Effort, expected: ?[]const u8 }{
        .{ .effort = .auto, .expected = null },
        .{ .effort = Effort.literal("medium"), .expected = "medium" },
        .{ .effort = Effort.literal("none"), .expected = "none" },
        .{ .effort = Effort.literal("minimal"), .expected = "minimal" },
        .{ .effort = Effort.literal("future-tier"), .expected = null },
    };
    for (cases) |case| {
        var provider: TestProvider = .{
            .mode = .corrected,
            .efforts = &.{ Effort.literal("none"), Effort.literal("minimal"), Effort.literal("low"), Effort.literal("medium"), Effort.literal("high") },
            .expected_effort = case.expected,
        };
        var app = try TestApp.init(alloc, &provider, "Please fix the typo in this sentense.");
        defer app.deinit();
        app.effort = case.effort;
        const draft = &app.submission.pending.?.draft;
        try runToCompletion(&app, draft);
        try std.testing.expectEqualStrings("Please fix the typo in this sentence.", draft.prompt);
        try std.testing.expect(draft.correction != null);
        try std.testing.expectEqual(@as(usize, 0), app.notice_count);
        try std.testing.expectEqual(@as(usize, 1), provider.calls);
    }
    const trace = try trace_capture.read(alloc);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "Please fix the typo") == null);
}

test "prompt correction sanitizes provider notice and logs only detail byte count" {
    const alloc = std.testing.allocator;
    var trace_capture = try TraceCapture.start(alloc, "correction-provider-telemetry.jsonl");
    defer trace_capture.stop(alloc);

    var provider: TestProvider = .{ .mode = .blocked_failed, .api_key = "arbitrary-route-credential" };
    const original = "Please fix teh `private_function()` sentense.";
    var app = try TestApp.init(alloc, &provider, original);
    defer app.deinit();
    const draft = &app.submission.pending.?.draft;
    try std.testing.expect(!Runtime(TestApp).collect(&app, draft));
    provider.waitEntered();
    const job = app.submission.correction.active.?;
    const message = try std.fmt.allocPrint(alloc, "\x1b[31mserver busy {{retry later}}\x1b[0m\noriginal={s}; masked={s}; input={s}; credential={s}\x00\x1b]0;private-title\x07", .{ job.original, job.masked.text, job.input, provider.api_key.? });
    defer alloc.free(message);
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer body.deinit();
    try std.json.Stringify.value(.{ .@"error" = .{ .message = message }, .input = "TOP_LEVEL_INPUT_MUST_NOT_APPEAR" }, .{}, &body.writer);
    provider.failure_detail = body.written();
    provider.unblock();
    app.joinActive();
    const detail = try alloc.dupe(u8, job.failure.?.detail());
    defer alloc.free(detail);
    try std.testing.expect(std.mem.find(u8, detail, "server busy {retry later}") != null);
    try std.testing.expect(std.mem.count(u8, detail, "[redacted]") >= 4);
    try std.testing.expect(text_utils.isTerminalSafe(detail));
    try std.testing.expect(std.mem.findScalar(u8, detail, '\n') == null);
    try std.testing.expect(display_width.visibleWidth(detail) <= 200);
    try std.testing.expect(Runtime(TestApp).collect(&app, draft));
    try std.testing.expect(Runtime(TestApp).collect(&app, draft));
    const expected = try app_locale.alloc_format(alloc, .en, messages, .prompt_correction_failed_detail, .{ messages.text(.en, .prompt_correction_reason_provider_error), detail });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, app.last_notice.?);
    try std.testing.expectEqualStrings(original, draft.prompt);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    const trace = try trace_capture.read(alloc);
    defer alloc.free(trace);
    const failure_line = try std.fmt.allocPrint(alloc, "failed reason=provider error detail_bytes={d}", .{detail.len});
    defer alloc.free(failure_line);
    try expectMetadataOnlyFailureLogs(alloc, trace, 1, failure_line);
    try std.testing.expect(std.mem.find(u8, trace, "server busy") == null);
    try std.testing.expect(std.mem.find(u8, trace, "[redacted]") == null);
    for ([_][]const u8{ original, "private_function", provider.api_key.?, "TOP_LEVEL_INPUT_MUST_NOT_APPEAR", "private-title" }) |secret| {
        try std.testing.expect(std.mem.find(u8, app.last_notice.?, secret) == null);
        try std.testing.expect(std.mem.find(u8, trace, secret) == null);
    }
}

test "prompt correction hides truncated echoes and redacts normalized JSON escaped prompts" {
    const alloc = std.testing.allocator;
    var trace_capture = try TraceCapture.start(alloc, "correction-echo-telemetry.jsonl");
    defer trace_capture.stop(alloc);

    for ([_]bool{ false, true }) |truncated| {
        const original: []const u8 = if (truncated)
            "PRIVATE_LONG_PREFIX_MUST_NOT_APPEAR " ++ ("private-long-echo " ** 180)
        else
            "Please  fix\n  this secret typo in the sentense.";
        if (truncated) try std.testing.expect(original.len > 2048);
        var escaped: std.Io.Writer.Allocating = .init(alloc);
        defer escaped.deinit();
        try std.json.Stringify.value(original, .{}, &escaped.writer);
        const message = try std.fmt.allocPrint(alloc, "server busy echo={s}", .{escaped.written()});
        defer alloc.free(message);
        var body: std.Io.Writer.Allocating = .init(alloc);
        defer body.deinit();
        try std.json.Stringify.value(.{ .@"error" = .{ .message = message } }, .{}, &body.writer);
        var provider: TestProvider = .{ .mode = .failed, .failure_detail = body.written() };
        var app = try TestApp.init(alloc, &provider, original);
        defer app.deinit();
        const draft = &app.submission.pending.?.draft;
        try runToCompletion(&app, draft);
        try std.testing.expectEqual(@as(usize, 1), app.notice_count);
        try std.testing.expect(std.mem.find(u8, app.last_notice.?, "PRIVATE_LONG_PREFIX_MUST_NOT_APPEAR") == null);
        try std.testing.expect(std.mem.find(u8, app.last_notice.?, "secret typo") == null);
        if (truncated) {
            try std.testing.expect(std.mem.find(u8, app.last_notice.?, "invalid_request") != null);
        } else {
            try std.testing.expect(std.mem.find(u8, app.last_notice.?, "server busy echo=\"[redacted]\"") != null);
        }
    }
    const trace = try trace_capture.read(alloc);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "PRIVATE_LONG_PREFIX_MUST_NOT_APPEAR") == null);
    try std.testing.expect(std.mem.find(u8, trace, "private-long-echo") == null);
    try std.testing.expect(std.mem.find(u8, trace, "secret typo") == null);
    try std.testing.expect(std.mem.find(u8, trace, "[redacted]") == null);
    try std.testing.expect(std.mem.find(u8, trace, "server busy") == null);
    try expectMetadataOnlyFailureLogs(alloc, trace, 2, null);
}

test "prompt correction keeps streamed argument-index messages but hides malformed and non-message provider bodies" {
    const alloc = std.testing.allocator;
    {
        const detail = "invalid_request: messages[0] is invalid";
        var provider: TestProvider = .{ .mode = .stream_failed, .failure_detail = detail };
        var app = try TestApp.init(alloc, &provider, "Please fix the typo in this sentense.");
        defer app.deinit();
        const draft = &app.submission.pending.?.draft;
        try std.testing.expect(!Runtime(TestApp).collect(&app, draft));
        app.joinActive();
        try std.testing.expect(Runtime(TestApp).collect(&app, draft));
        try std.testing.expect(std.mem.find(u8, app.last_notice.?, detail) != null);
        try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    }
    const bodies = [_][]const u8{
        "{\"input\":\"RAW_INPUT_MUST_NOT_APPEAR\",\"error\":{\"message\":",
        "{\"input\":\"RAW_INPUT_MUST_NOT_APPEAR\",\"error\":{\"code\":\"bad\"}}",
        "[{\"prompt\":\"RAW_INPUT_MUST_NOT_APPEAR\"}]",
        "<html>RAW_INPUT_MUST_NOT_APPEAR</html>",
    };
    for (bodies) |body| {
        var provider: TestProvider = .{ .mode = .failed, .failure_detail = body };
        var app = try TestApp.init(alloc, &provider, "Please fix the typo in this sentense.");
        defer app.deinit();
        const draft = &app.submission.pending.?.draft;
        try std.testing.expect(!Runtime(TestApp).collect(&app, draft));
        app.joinActive();
        try std.testing.expect(Runtime(TestApp).collect(&app, draft));
        try std.testing.expect(std.mem.find(u8, app.last_notice.?, "invalid_request") != null);
        try std.testing.expect(std.mem.find(u8, app.last_notice.?, "RAW_INPUT_MUST_NOT_APPEAR") == null);
    }
}

test "prompt correction diagnostic width clipping preserves Unicode and strips terminal controls" {
    const alloc = std.testing.allocator;
    var raw: std.Io.Writer.Allocating = .init(alloc);
    defer raw.deinit();
    try raw.writer.writeAll("\x1b[31m");
    for (0..150) |_| try raw.writer.writeAll("界");
    try raw.writer.writeAll("\x1b[0m\nnext\tline\x00");
    const failure = Failure.init(alloc, .provider_error, raw.written(), &.{});
    try std.testing.expect(std.unicode.utf8ValidateSlice(failure.detail()));
    try std.testing.expect(text_utils.isTerminalSafe(failure.detail()));
    try std.testing.expect(display_width.visibleWidth(failure.detail()) <= 200);
    try std.testing.expect(std.mem.endsWith(u8, failure.detail(), "..."));
    try std.testing.expect(std.mem.findScalar(u8, failure.detail(), 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, failure.detail(), '\n') == null);
}

test "prompt correction timeout retains original while cancelled provider drains safely" {
    var provider: TestProvider = .{ .mode = .blocked };
    var app = try TestApp.init(std.testing.allocator, &provider, "Please fix the typo in this sentense.");
    defer app.deinit();
    const draft = &app.submission.pending.?.draft;
    try std.testing.expect(!Runtime(TestApp).collect(&app, draft));
    provider.waitEntered();
    const event_loop = struct {
        const WakeSchedule = TestWakeSchedule;
    };
    const started_ms = app.submission.correction.active.?.started_ms;
    var initial_wake: event_loop.WakeSchedule = .{};
    app.submission.correction.scheduleWake(&initial_wake, started_ms);
    try std.testing.expectEqual(@as(i32, 10_000), initial_wake.timeoutMs());
    var due_wake: event_loop.WakeSchedule = .{};
    app.submission.correction.scheduleWake(&due_wake, started_ms + timeout_ms);
    try std.testing.expectEqual(@as(i32, 0), due_wake.timeoutMs());
    try std.testing.expect(!Runtime(TestApp).collectAt(&app, draft, started_ms + timeout_ms - 1));
    try std.testing.expect(Runtime(TestApp).collectAt(&app, draft, started_ms + timeout_ms));
    try std.testing.expectEqualStrings("Please fix the typo in this sentense.", draft.prompt);
    try std.testing.expect(draft.correction == null);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expect(app.submission.correction.active == null);
    try std.testing.expect(app.submission.correction.retired.?.cancel.load(.acquire));
    var settled_wake: event_loop.WakeSchedule = .{};
    app.submission.correction.scheduleWake(&settled_wake, started_ms + timeout_ms);
    try std.testing.expectEqual(@as(i32, -1), settled_wake.timeoutMs());
    // Session transitions may destroy the pending draft before transport exits.
    draft.deinit(app.alloc);
    app.submission.pending = null;
    provider.unblock();
    app.submission.correction.deinit();
    try std.testing.expect(app.submission.correction.retired == null);
}

test "prompt correction Escape submits original, ignores late result, and also bypasses before any work started" {
    var provider: TestProvider = .{ .mode = .blocked };
    var app = try TestApp.init(std.testing.allocator, &provider, "Please fix the typo in this sentense.");
    defer app.deinit();
    const draft = &app.submission.pending.?.draft;
    try std.testing.expect(!Runtime(TestApp).collect(&app, draft));
    provider.waitEntered();
    try std.testing.expect(Runtime(TestApp).bypass(&app));
    try std.testing.expect(!Runtime(TestApp).bypass(&app));
    try std.testing.expect(Runtime(TestApp).collect(&app, draft));
    try std.testing.expectEqualStrings("Please fix the typo in this sentense.", draft.prompt);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
    provider.unblock();
    app.submission.correction.deinit();
    try std.testing.expect(draft.correction == null);

    var idle_provider: TestProvider = .{};
    var idle_app = try TestApp.init(std.testing.allocator, &idle_provider, "Please fix the typo in this sentense.");
    defer idle_app.deinit();
    const idle_draft = &idle_app.submission.pending.?.draft;
    try std.testing.expect(Runtime(TestApp).bypass(&idle_app));
    try std.testing.expect(Runtime(TestApp).collect(&idle_app, idle_draft));
    try std.testing.expectEqualStrings("Please fix the typo in this sentense.", idle_draft.prompt);
    try std.testing.expectEqual(@as(usize, 0), idle_provider.calls);
    try std.testing.expectEqual(@as(usize, 0), idle_app.notice_count);
}

test "prompt correction transfers corrected bytes and preserves original metadata without no-op notice" {
    for ([_]@FieldType(TestProvider, "mode"){ .unchanged, .corrected }) |mode| {
        var provider: TestProvider = .{ .mode = mode };
        const original = if (mode == .unchanged) "Please fix the typo in this sentence." else "Please fix the typo in this sentense.";
        var app = try TestApp.init(std.testing.allocator, &provider, original);
        defer app.deinit();
        const draft = &app.submission.pending.?.draft;
        try std.testing.expect(!Runtime(TestApp).collect(&app, draft));
        app.joinActive();
        try std.testing.expect(Runtime(TestApp).collect(&app, draft));
        try std.testing.expectEqualStrings("Please fix the typo in this sentence.", draft.prompt);
        try std.testing.expectEqual(@as(usize, 0), app.notice_count);
        if (mode == .corrected) {
            try std.testing.expectEqualStrings(original, draft.correction.?.original);
            try std.testing.expectEqual(@as(usize, 1), draft.correction.?.edits.len);
        } else try std.testing.expect(draft.correction == null);
    }
}

test "prompt correction workspace terms list the matching indexed name once" {
    const alloc = std.testing.allocator;
    var index: file_index.FileIndex = .{};
    defer index.deinit(alloc);
    try index.buildFromRaw(alloc, "a/unrelated.zig\nsrc/prompt_correction_runtime.zig\nsrc/prompt_correction_runtime.zig\n");
    const terms = try indexedTerms(alloc, &index, "Please fix prompt corection");
    defer alloc.free(terms);
    try std.testing.expect(std.mem.startsWith(u8, terms, "src/prompt_correction_runtime.zig\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, terms, "src/prompt_correction_runtime.zig"));
}

test "prompt correction indexed vocabulary stops at 400 terms or twelve KiB" {
    const alloc = std.testing.allocator;
    for ([_]usize{ 0, 64 }) |padding| {
        var raw: std.Io.Writer.Allocating = .init(alloc);
        defer raw.deinit();
        for (0..500) |number| {
            try raw.writer.print("file_{d:0>4}", .{number});
            try raw.writer.splatByteAll('x', padding);
            try raw.writer.writeAll(".zig\n");
        }
        var index: file_index.FileIndex = .{};
        defer index.deinit(alloc);
        try index.buildFromRaw(alloc, raw.written());
        const terms = try indexedTerms(alloc, &index, "Please correct this request");
        defer alloc.free(terms);
        try std.testing.expect(terms.len <= max_context_bytes);
        const count = std.mem.count(u8, terms, "\n");
        try std.testing.expect(count <= max_terms);
        if (padding == 0) try std.testing.expectEqual(@as(usize, max_terms), count) else try std.testing.expect(terms.len > max_context_bytes - 100);
    }
}

test "prompt correction index readiness shares timeout and supports Escape bypass" {
    for ([_]bool{ false, true }) |escape| {
        var provider: TestProvider = .{};
        var app = try TestApp.init(std.testing.allocator, &provider, "Please fix the typo in this sentense.");
        defer app.deinit();
        app.index_ready = false;
        const draft = &app.submission.pending.?.draft;
        try std.testing.expect(!Runtime(TestApp).collectAt(&app, draft, 1234));
        const started_ms = app.submission.correction.preparing.?.started_ms;
        const event_loop = struct {
            const WakeSchedule = TestWakeSchedule;
        };
        var schedule: event_loop.WakeSchedule = .{};
        app.submission.correction.scheduleWake(&schedule, started_ms);
        try std.testing.expectEqual(@as(i32, 10_000), schedule.timeoutMs());
        if (escape) {
            try std.testing.expect(Runtime(TestApp).bypass(&app));
        } else try std.testing.expect(!Runtime(TestApp).collectAt(&app, draft, started_ms + timeout_ms - 1));
        try std.testing.expect(Runtime(TestApp).collectAt(&app, draft, started_ms + timeout_ms));
        try std.testing.expectEqual(@as(usize, 0), provider.calls);
        try std.testing.expectEqualStrings("Please fix the typo in this sentense.", draft.prompt);
        try std.testing.expect(draft.correction == null);
        try std.testing.expectEqual(@as(usize, if (escape) 0 else 1), app.notice_count);
        try std.testing.expect(!app.submission.correction.checking(draft.turn_id));
    }
}

test "prompt correction rejects missing ambiguous or invalid protected skill remaps without mutation" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { corrected: []const u8, end: usize }{
        .{ .corrected = "Fix the typo.", .end = 11 },
        .{ .corrected = "Use @skill and @skill.", .end = 11 },
        .{ .corrected = "Use @skill please.", .end = 100 },
    };
    for (cases) |case| {
        var spans = [_]@import("../agent/worker_runtime.zig").SkillDisplaySpan{.{
            .raw_start = 5,
            .raw_end = case.end,
            .name = @constCast("skill"),
            .path = @constCast("skills/skill.md"),
        }};
        var draft: TestDraft = .{ .prompt = try alloc.dupe(u8, "Read @skill now."), .skill_display_spans = &spans };
        defer draft.deinit(alloc);
        var result: correction.Result = .{ .corrected = try alloc.dupe(u8, case.corrected) };
        defer result.deinit(alloc);
        try std.testing.expect(!applyResult(&draft, &result));
        try std.testing.expectEqualStrings("Read @skill now.", draft.prompt);
        try std.testing.expect(draft.correction == null);
        try std.testing.expectEqual(@as(usize, 5), spans[0].raw_start);
        try std.testing.expectEqual(case.end, spans[0].raw_end);
        try std.testing.expectEqualStrings(case.corrected, result.corrected);
    }
}

test "prompt correction failure notice retains catalog reasons for each connection locale" {
    const alloc = std.testing.allocator;
    const detail = "Provider literal: Cancelled {retry}";
    var provider: TestProvider = .{ .mode = .stream_failed, .failure_detail = detail };
    var app = try TestApp.init(alloc, &provider, "Please fix the typo in this sentense.");
    defer app.deinit();
    app.locale = .zh;
    const draft = &app.submission.pending.?.draft;
    try std.testing.expect(!Runtime(TestApp).collect(&app, draft));
    app.joinActive();
    try std.testing.expect(Runtime(TestApp).collect(&app, draft));
    const notice_value = app.last_semantic_notice.?;
    try std.testing.expect(notice_value.body == .catalog);
    const reason = notice_value.body.catalog.args[0].text;
    try std.testing.expectEqualStrings("prompt_correction_reason_provider_error", reason.catalog.id);
    inline for (.{ i18n.Locale.en, .zh, .ja }) |locale| {
        const rendered = try notice_value.body.render(alloc, locale);
        defer alloc.free(rendered);
        const expected = try app_locale.alloc_format(alloc, locale, messages, .prompt_correction_failed_detail, .{ messages.text(locale, .prompt_correction_reason_provider_error), detail });
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, rendered);
        try std.testing.expect(std.mem.find(u8, rendered, detail) != null);
        if (locale == .zh) try std.testing.expectEqualStrings(rendered, app.last_notice.?);
    }
}
