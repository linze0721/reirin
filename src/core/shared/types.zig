const std = @import("std");
const mem_utils = @import("mem_utils.zig");
const text_utils = @import("text_utils.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const i18n = @import("../i18n/i18n.zig");
const localized_text = @import("../i18n/localized_text.zig");

pub const Layout = struct {
    rows: u16,
    cols: u16,
    content_bottom: u16,
    divider_top_row: u16,
    input_row: u16,
    divider_bottom_row: u16,
    hint_row: u16,
};

pub const Metrics = struct {
    ansi_bytes: usize = 0,
    full_redraws: usize = 0,
    debounced_resizes: usize = 0,
    footer_line_updates: usize = 0,
    stream_chunks: usize = 0,
};

pub const NoticeTone = enum {
    information,
    success,
    warning,
    @"error",
    cancelled,
    // Renders in the neutral body color so the line reads like a normal response.
    neutral,
};

pub const NoticeVisibility = enum {
    compact_and_full,
    full_only,
};

pub const SemanticNotice = struct {
    topic: []const u8,
    tone: NoticeTone,
    /// A body whose rendered text opens with '\n' is a block of aligned `label  value` rows:
    /// the renderer hangs each wrapped value under its own value column.
    body: localized_text.LocalizedText,
    visibility: NoticeVisibility = .compact_and_full,
};

/// Status glyph leading every semantic notice, keyed by tone. Tool activity
/// owns "●"; notices deliberately use distinct git-style status glyphs so the
/// two channels never read as the same raw marker. The neutral marker "*"
/// avoids the middot, which the footer already uses as a separator.
pub fn noticeGlyph(tone: NoticeTone) []const u8 {
    return switch (tone) {
        .information => "i",
        .success => "✓",
        .warning => "!",
        .@"error" => "✗",
        .cancelled => "⊘",
        .neutral => "*",
    };
}

/// Returns a duplicate with owned topic bytes and localized body data. The caller frees it
/// with `freeSemanticNotice` using the same allocator.
pub fn dupeSemanticNotice(alloc: std.mem.Allocator, notice: SemanticNotice) std.mem.Allocator.Error!SemanticNotice {
    const topic = try mem_utils.dupe(alloc, notice.topic);
    errdefer mem_utils.free(alloc, topic);
    return .{
        .topic = topic,
        .tone = notice.tone,
        .body = try notice.body.clone(alloc),
        .visibility = notice.visibility,
    };
}

pub fn freeSemanticNotice(alloc: std.mem.Allocator, notice: SemanticNotice) void {
    mem_utils.free(alloc, notice.topic);
    notice.body.deinit(alloc);
}

test "semantic notice cloning preserves catalog arguments for independent locale renders" {
    const alloc = std.testing.allocator;
    var topic = "images".*;
    var id = "image_attach_failed".*;
    var filename = "demo.png".*;
    var args = [_]localized_text.Arg{.{ .string = &filename }};
    const notice = try dupeSemanticNotice(alloc, .{
        .topic = &topic,
        .tone = .warning,
        .body = localized_text.format(.app_input, &id, &args),
        .visibility = .full_only,
    });
    defer freeSemanticNotice(alloc, notice);
    topic[0] = 'X';
    id[0] = 'X';
    filename[0] = 'X';
    args[0] = .{ .string = "changed" };

    try std.testing.expectEqualStrings("images", notice.topic);
    try std.testing.expectEqual(NoticeVisibility.full_only, notice.visibility);
    try std.testing.expectEqualStrings("image_attach_failed", notice.body.catalog.id);
    for ([_]struct { locale: i18n.Locale, expected: []const u8 }{
        .{ .locale = .en, .expected = "failed to attach image: demo.png" },
        .{ .locale = .zh, .expected = "添加图片附件失败：demo.png" },
        .{ .locale = .ja, .expected = "画像の添付に失敗しました: demo.png" },
    }) |case| {
        const rendered = try notice.body.render(alloc, case.locale);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(case.expected, rendered);
    }
}

test "semantic notice literal bodies are never recognized as catalog messages" {
    const alloc = std.testing.allocator;
    const notice = try dupeSemanticNotice(alloc, .{
        .topic = "provider",
        .tone = .information,
        .body = .{ .literal = "Cancelled" },
    });
    defer freeSemanticNotice(alloc, notice);
    const rendered = try notice.body.render(alloc, .zh);
    defer alloc.free(rendered);
    try std.testing.expectEqualStrings("Cancelled", rendered);
}

/// Converts legacy context-notice text into a semantic notice body while
/// preserving line structure. The caller owns the returned bytes.
pub fn renderContextNoticeBody(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&body);

    var lines = std.mem.splitScalar(u8, text, '\n');
    var needs_separator = false;
    while (lines.next()) |line| {
        if (needs_separator) try body.writer.writeByte('\n');
        needs_separator = true;
        if (std.mem.eql(u8, line, "[context]")) continue;
        const legacy_prefix = "[context] ";
        try body.writer.writeAll(if (std.mem.startsWith(u8, line, legacy_prefix)) line[legacy_prefix.len..] else line);
    }
    return body.toOwnedSlice();
}

pub const CredentialSource = enum {
    host_managed,
    configured,
};

pub const DirectCredentialLease = struct {
    secret_bytes: []const u8 = "",
    source: ?CredentialSource = null,
    account_id: ?[]const u8 = null,
    tenant_context: ?[]const u8 = null,
};

/// Borrowed authorization for one provider request. Host-managed requests
/// cannot carry credential or account bytes into the embedded runtime.
pub const CredentialLease = union(enum) {
    direct: DirectCredentialLease,
    host_managed,

    pub fn secret(self: CredentialLease) ?[]const u8 {
        return switch (self) {
            .direct => |direct| if (direct.secret_bytes.len > 0) direct.secret_bytes else null,
            .host_managed => null,
        };
    }

    pub fn credentialSource(self: CredentialLease) ?CredentialSource {
        return switch (self) {
            .direct => |direct| direct.source,
            .host_managed => .host_managed,
        };
    }

    pub fn accountId(self: CredentialLease) ?[]const u8 {
        return switch (self) {
            .direct => |direct| direct.account_id,
            .host_managed => null,
        };
    }

    pub fn tenant(self: CredentialLease) ?[]const u8 {
        return switch (self) {
            .direct => |direct| direct.tenant_context,
            .host_managed => null,
        };
    }
};

test "host-managed credential lease carries no local authority bytes" {
    const lease: CredentialLease = .host_managed;
    try std.testing.expect(lease.secret() == null);
    try std.testing.expect(lease.accountId() == null);
    try std.testing.expect(lease.tenant() == null);
    try std.testing.expectEqual(CredentialSource.host_managed, lease.credentialSource().?);
}

/// Credential sources are runtime-only authority tags. Removed legacy source
/// names (Gateway, subscription logins) decode to null and fail closed.
pub fn parseRuntimeCredentialSource(text: []const u8) ?CredentialSource {
    return std.meta.stringToEnum(CredentialSource, text);
}

test "removed credential sources fail closed" {
    for ([_][]const u8{ "ai_gateway_api_key", "reirin_login", "stored_key", "chatgpt_subscription", "grok_subscription", "vercel_oidc_token" }) |name| {
        try std.testing.expect(parseRuntimeCredentialSource(name) == null);
    }
    try std.testing.expectEqual(CredentialSource.configured, parseRuntimeCredentialSource("configured").?);
}

pub const TurnPresentationOutcome = enum {
    completed,
    interrupted,
    failed,
    paused,
};

pub const TurnFinished = struct {
    turn_id: u64,
    outcome: TurnPresentationOutcome,
};

pub const ToolLifecycleId = struct {
    turn_id: u64,
    call_id: []const u8,
};

pub const ToolPresentationGroupId = struct {
    turn_id: u64,
    anchor_step_id: u64,
};

pub const ToolOutcomeKind = enum {
    completed,
    denied,
    cancelled,
    failed,
    deferred,
};

pub const ToolOutcome = struct {
    kind: ToolOutcomeKind,
    summary: []const u8,
};

/// Internal observation metadata, never execution or provider input. A digest
/// identifies an immutable root source imported by the synchronous host reader;
/// child observers carry only sizes and already-persisted sidecar descriptors.
pub const ToolPresentation = struct {
    args_summary: ?[]const u8 = null,
    /// Runtime-resolved semantic target, never inferred from display text.
    display_target: ?[]const u8 = null,
    started_at_ms: ?i64 = null,
    finished_at_ms: ?i64 = null,
    /// Runtime proved this streamed call never crossed execution admission.
    interrupted_before_execution: bool = false,
    raw_input_bytes: ?usize = null,
    raw_result_bytes: ?usize = null,
    raw_input_sha256: ?[32]u8 = null,
    raw_result_sha256: ?[32]u8 = null,

    pub fn clone(self: ToolPresentation, alloc: std.mem.Allocator) !ToolPresentation {
        var copy = self;
        if (self.args_summary) |summary| copy.args_summary = try mem_utils.dupe(alloc, summary);
        errdefer if (copy.args_summary) |summary| mem_utils.free(alloc, summary);
        if (self.display_target) |target| copy.display_target = try mem_utils.dupe(alloc, target);
        return copy;
    }

    pub fn deinit(self: ToolPresentation, alloc: std.mem.Allocator) void {
        if (self.args_summary) |summary| mem_utils.free(alloc, summary);
        if (self.display_target) |target| mem_utils.free(alloc, target);
    }
};

test "tool presentation owns runtime-resolved target independently" {
    const alloc = std.testing.allocator;
    const source: ToolPresentation = .{ .args_summary = try alloc.dupe(u8, "launch command"), .display_target = try alloc.dupe(u8, "sleep 2; printf receipt") };
    const copy = try source.clone(alloc);
    source.deinit(alloc);
    defer copy.deinit(alloc);
    try std.testing.expectEqualStrings("launch command", copy.args_summary.?);
    try std.testing.expectEqualStrings("sleep 2; printf receipt", copy.display_target.?);
}

test "tool presentation cleans up partial target clone allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(alloc: std.mem.Allocator) !void {
            const copy = try (ToolPresentation{ .args_summary = "command", .display_target = "resolved command" }).clone(alloc);
            copy.deinit(alloc);
        }
    }.check, .{});
}

pub const ToolLifecycleEvent = union(enum) {
    provisional: struct {
        id: ToolLifecycleId,
        presentation_group_id: ?ToolPresentationGroupId = null,
        tool_name: ?[]const u8,
        activity_kind: ToolActivityKind,
    },
    authoritative_started: struct {
        id: ToolLifecycleId,
        presentation_group_id: ?ToolPresentationGroupId = null,
        /// Actual model request identity; presentation groups may span requests.
        model_step_id: ?u64 = null,
        reconciles_provisional_call_id: ?[]const u8,
        tool_name: []const u8,
        activity_kind: ToolActivityKind,
        arguments_json: ?[]const u8 = null,
        presentation: ?ToolPresentation = null,
        place_after_current_transcript: bool = false,
    },
    progress: struct {
        id: ToolLifecycleId,
        text: []const u8,
        /// Ephemeral full-transcript detail; never rendered inline or persisted.
        full_detail: ?[]const u8 = null,
        /// Display-only live state of a running subagent call; null for
        /// every other tool. Never persisted or sent to a model.
        subagent: ?SubagentLiveStatus = null,
        /// The tool's server reported this text (MCP notifications/progress);
        /// it replaces the row wording while the call runs.
        server_progress: bool = false,
    },
    terminal: struct {
        id: ToolLifecycleId,
        outcome: ToolOutcome,
        result: ?[]const u8 = null,
        result_memory: ?ToolResultMemory = null,
        presentation: ?ToolPresentation = null,
        command_artifact_handle: ?[]const u8 = null,
        /// How a subagent call's terminal relates to its child's work; other
        /// tools leave it `.settled`.
        subagent_result: SubagentResult = .settled,
        /// Exit code of a shell command that ran to completion (no signal,
        /// no timeout, termination known); null for every other tool and state.
        command_exit_code: ?i64 = null,
    },
    turn_finished: TurnFinished,
};

pub const SubagentResult = enum {
    /// The call's own work ended with this terminal.
    settled,
    /// The call returned while its child keeps working; the child's own
    /// finish settles its delegation.
    pending,
    /// A feedback receipt for a child's existing work, not new work.
    feedback,
};

pub const TurnPhase = enum {
    thinking,
    generating,
    running,
    waiting_for_subagent,
};

pub const TurnPhaseUpdate = struct {
    turn_id: u64,
    step_id: u64,
    phase: TurnPhase,
};

pub const StreamState = struct {
    active: bool = false,
    phase: TurnPhase = .thinking,
    phase_step_id: u64 = 0,
    chunks: usize = 0,
    read_count: usize = 0,
    list_count: usize = 0,
    write_count: usize = 0,
    edit_count: usize = 0,
    open_count: usize = 0,
    visual_count: usize = 0,
    command_count: usize = 0,
    /// Distinct children delegated to this turn, not subagent calls.
    subagents: SubagentChildSet = .{},
    token_progress: TurnTokenProgress = .{},
    last_activity_kind: ?ToolActivityKind = null,
    /// When the turn started; 0 hides the elapsed counter and activity blink.
    /// Monotonic for the whole turn: phase and tool boundaries never reset it.
    turn_started_ms: i64 = 0,
    /// When reirin started waiting on user input (approval or question); 0 means
    /// not waiting. While set, the turn clock freezes at this instant;
    /// on resume the wait is excluded by shifting turn_started_ms forward.
    waiting_since_ms: i64 = 0,
};

/// Distinct subagent children by identity: a persistent child's agent name, or
/// a one-off run's call id. Repeated `message` calls to one child count once.
/// Fixed storage keeps `StreamState` a plain value. `capacity` covers every
/// child one parent registry can hold (`child_state.max_children` asserts
/// it), so a real turn never addresses more distinct children; identities past
/// it can only be rejected calls and are not counted.
pub const SubagentChildSet = struct {
    pub const capacity = 256;
    const Identity = enum(u8) { persistent, one_off };

    hashes: [capacity]u64 = undefined,
    len: u16 = 0,

    pub fn count(self: *const SubagentChildSet) usize {
        return self.len;
    }

    /// Records one subagent call. `agent` is the persistent child it
    /// addresses; null for a one-off run, identified by `call_id`.
    pub fn record(self: *SubagentChildSet, agent: ?[]const u8, call_id: []const u8) void {
        const identity: Identity = if (agent != null) .persistent else .one_off;
        const hash = std.hash.Wyhash.hash(@intFromEnum(identity), agent orelse call_id);
        if (std.mem.findScalar(u64, self.hashes[0..self.len], hash) != null) return;
        if (self.len == capacity) return;
        self.hashes[self.len] = hash;
        self.len += 1;
    }
};

test "subagent child set counts repeated children once past 64 identities" {
    var set: SubagentChildSet = .{};
    var name_buf: [16]u8 = undefined;
    var call_buf: [16]u8 = undefined;
    // 100 named children, each messaged three times, interleaved so repeats
    // arrive long after the set holds more than 64 identities.
    for (0..3) |round| {
        for (0..100) |index| {
            const name = try std.fmt.bufPrint(&name_buf, "child{d}", .{index});
            const call = try std.fmt.bufPrint(&call_buf, "c{d}_{d}", .{ round, index });
            set.record(name, call);
        }
    }
    try std.testing.expectEqual(@as(usize, 100), set.count());
    // Each one-off run is its own child, even under a persistent child's name.
    for (0..100) |index| {
        const call = try std.fmt.bufPrint(&call_buf, "child{d}", .{index});
        set.record(null, call);
    }
    try std.testing.expectEqual(@as(usize, 200), set.count());
    set.record("child7", "again");
    set.record(null, "child7");
    try std.testing.expectEqual(@as(usize, 200), set.count());
}

pub const RouteRecoveryUnsafeReason = enum {
    assistant_output,
    tool_start,
};

pub const RouteRecoveryStatusTone = enum {
    warning,
    success,
    danger,
};

pub const ModelRecoveryCause = enum {
    network_interrupted,
    /// The network path is provably down; nothing was sent and the turn is
    /// waiting for connectivity instead of spending retry budget.
    connectivity_lost,
    response_interrupted,
    provider_stream_timeout,
    provider_unavailable,
    /// A gateway or reverse proxy closed the request before the model's first
    /// byte; the diagnostic carries how long the request waited.
    gateway_cutoff,
    rate_limited,
    system_resumed,
    authentication,
    request_limit_reached,
    compaction_prepared,
};

pub const ModelRecoveryAction = enum {
    retrying_request,
    continuing_response,
    regenerating_tool,
    continuing_after_tool,
    reconciling_tool,
    waiting_for_connectivity,
    /// Silence detected; checking liveness before doing anything else.
    checking_liveness,
    paused,
};

pub const ModelRecoveryRequiredAction = enum {
    none,
    continue_later,
    inspect_uncertain_tool,
    change_request,
    /// The same failure repeated at the same progress point; surfaced as a
    /// broken response instead of an endless restart loop.
    surface_stall,
};

pub const ModelFailureDiagnostic = struct {
    pub const max_bytes: usize = 256;

    bytes: [max_bytes]u8 = [_]u8{0} ** max_bytes,
    len: u16 = 0,

    pub fn defaultTextForCause(cause: ModelRecoveryCause) []const u8 {
        return switch (cause) {
            .network_interrupted => "NetworkInterrupted",
            .connectivity_lost => "ConnectionUnavailable",
            .response_interrupted => "StreamInterrupted",
            .provider_stream_timeout => "gateway_stream_timeout",
            .provider_unavailable => "provider_error",
            .gateway_cutoff => "gateway closed the request before the model responded",
            .rate_limited => "HTTP 429",
            .system_resumed => "SystemResumed",
            .authentication => "AuthenticationExpired",
            .request_limit_reached => "ProviderRequestLimitReached",
            .compaction_prepared => "CompactionPrepared",
        };
    }

    pub fn forCause(cause: ModelRecoveryCause) ModelFailureDiagnostic {
        return init(defaultTextForCause(cause));
    }

    pub fn init(text: []const u8) ModelFailureDiagnostic {
        var diagnostic: ModelFailureDiagnostic = .{};
        if (text.len <= max_bytes) {
            @memcpy(diagnostic.bytes[0..text.len], text);
            diagnostic.len = @intCast(text.len);
            return diagnostic;
        }

        const marker = "...";
        const prefix = text_utils.utf8PrefixByBytes(text, max_bytes - marker.len);
        @memcpy(diagnostic.bytes[0..prefix.len], prefix);
        @memcpy(diagnostic.bytes[prefix.len .. prefix.len + marker.len], marker);
        diagnostic.len = @intCast(prefix.len + marker.len);
        return diagnostic;
    }

    pub fn view(self: *const ModelFailureDiagnostic) []const u8 {
        return self.bytes[0..self.len];
    }

    // Machine transport identifiers are distinct from provider prose. Both the
    // immediate terminal label and retained metadata share this mapping.
    const human_messages = .{
        .{ "ReadFailed", i18n.output.Msg.activity_recovery_diagnostic_dropped },
        .{ "WriteFailed", i18n.output.Msg.activity_recovery_diagnostic_dropped },
        .{ "HttpConnectionClosing", i18n.output.Msg.activity_recovery_diagnostic_closed },
        .{ "TlsConnectionTruncated", i18n.output.Msg.activity_recovery_diagnostic_closed },
        .{ "SocketUnconnected", i18n.output.Msg.activity_recovery_diagnostic_dropped },
        .{ "ConnectionResetByPeer", i18n.output.Msg.activity_recovery_diagnostic_reset },
        .{ "ConnectionRefused", i18n.output.Msg.activity_recovery_diagnostic_refused },
        .{ "ConnectionTimedOut", i18n.output.Msg.activity_recovery_diagnostic_connection_timeout },
        .{ "Timeout", i18n.output.Msg.activity_recovery_diagnostic_timeout },
        .{ "ResponseHeadTimeout", i18n.output.Msg.activity_recovery_diagnostic_head_timeout },
        .{ "StreamStalled", i18n.output.Msg.activity_recovery_diagnostic_stalled },
        .{ "UnknownHostName", i18n.output.Msg.activity_recovery_diagnostic_resolve },
        .{ "NameServerFailure", i18n.output.Msg.activity_recovery_diagnostic_dns },
        .{ "NetworkUnreachable", i18n.output.Msg.activity_recovery_diagnostic_network_unreachable },
        .{ "NetworkDown", i18n.output.Msg.activity_recovery_diagnostic_network_down },
        .{ "HostUnreachable", i18n.output.Msg.activity_recovery_diagnostic_host_unreachable },
        .{ "NetworkInterrupted", i18n.output.Msg.activity_recovery_diagnostic_network_interrupted },
        .{ "StreamInterrupted", i18n.output.Msg.activity_recovery_diagnostic_stream_interrupted },
    };

    /// Provider-supplied prose passes through unchanged; only machine error
    /// identifiers have localized labels. Raw names remain available in logs.
    fn humanText(self: *const ModelFailureDiagnostic, locale: i18n.Locale) []const u8 {
        const raw = self.view();
        inline for (human_messages) |pair| {
            if (std.mem.eql(u8, raw, pair[0])) return i18n.output.text(locale, pair[1]);
        }
        return raw;
    }

    fn localizedHumanText(self: *const ModelFailureDiagnostic) localized_text.LocalizedText {
        const raw = self.view();
        inline for (human_messages) |pair| {
            if (std.mem.eql(u8, raw, pair[0])) return localized_text.text(.output, @tagName(pair[1]));
        }
        return .{ .literal = raw };
    }
};

pub const RouteRecoveryStatus = struct {
    pub const label_max_bytes: usize = 512;

    pub const Kind = enum {
        auto_retry,
        auto_recovered,
        manual_retry_without_fast,
        manual_recovered_without_fast,
        terminal_provider_error,
        unsafe_assistant_output,
        unsafe_tool_start,
        content_filter,
    };

    kind: Kind,
    failed_attempt: usize = 0,
    succeeded_attempt: usize = 0,
    attempt_limit: usize = 0,
    cause: ?ModelRecoveryCause = null,
    action: ?ModelRecoveryAction = null,
    required_action: ModelRecoveryRequiredAction = .none,
    delay_seconds: u64 = 0,
    retry_deadline: ?std.Io.Clock.Timestamp = null,
    diagnostic: ?ModelFailureDiagnostic = null,

    pub fn tone(self: RouteRecoveryStatus) RouteRecoveryStatusTone {
        return switch (self.kind) {
            .auto_recovered,
            .manual_recovered_without_fast,
            => .success,
            .terminal_provider_error,
            .unsafe_assistant_output,
            .unsafe_tool_start,
            .content_filter,
            => .danger,
            .auto_retry,
            .manual_retry_without_fast,
            => .warning,
        };
    }

    pub fn isRecovered(self: RouteRecoveryStatus) bool {
        return switch (self.kind) {
            .auto_recovered,
            .manual_recovered_without_fast,
            => true,
            else => false,
        };
    }

    pub fn reportedAttempt(self: RouteRecoveryStatus) usize {
        if (self.isRecovered() and self.succeeded_attempt != 0) {
            return self.succeeded_attempt;
        }
        return self.failed_attempt;
    }

    pub fn label(self: RouteRecoveryStatus, buf: []u8) []const u8 {
        return self.displayLabel(buf, .en);
    }

    /// Localizes presentation only; raw provider diagnostics remain unchanged.
    pub fn displayLabel(self: RouteRecoveryStatus, buf: []u8, locale: i18n.Locale) []const u8 {
        return switch (self.kind) {
            .auto_retry => self.recoveryLabel(buf, locale),
            .auto_recovered => i18n.output.bufPrint(
                buf,
                locale,
                .activity_recovery_recovered_attempt,
                .{self.succeeded_attempt},
            ) catch i18n.output.text(locale, .activity_recovery_recovered),
            .manual_retry_without_fast => self.manualRetryLabel(buf, locale),
            .manual_recovered_without_fast => i18n.output.text(locale, .activity_recovery_recovered_fast),
            .terminal_provider_error => self.pausedLabel(buf, locale),
            .unsafe_assistant_output => self.fixedFailureLabel(
                buf,
                i18n.output.text(locale, .activity_recovery_response_interrupted),
                i18n.output.text(locale, .activity_recovery_partial_preserved),
                locale,
            ),
            .unsafe_tool_start => self.fixedFailureLabel(
                buf,
                i18n.output.text(locale, .activity_recovery_tool_review),
                i18n.output.text(locale, .activity_recovery_context_preserved),
                locale,
            ),
            .content_filter => self.fixedFailureLabel(buf, i18n.output.text(locale, .activity_recovery_blocked), i18n.output.text(locale, .activity_recovery_content_filter), locale),
        };
    }

    /// Returns independently owned presentation metadata; render at the viewer's locale.
    pub fn localizedLabel(self: RouteRecoveryStatus, alloc: std.mem.Allocator) !localized_text.LocalizedText {
        switch (self.kind) {
            .auto_recovered => return localized_text.formatTuple(alloc, .output, "activity_recovery_recovered_attempt", .{self.succeeded_attempt}),
            .manual_recovered_without_fast => return localized_text.text(.output, "activity_recovery_recovered_fast").clone(alloc),
            .manual_retry_without_fast => {
                if (self.diagnostic) |diagnostic| return localized_text.formatTuple(alloc, .output, "activity_recovery_manual_retry_detail", .{diagnostic.view()});
                return localized_text.text(.output, "activity_recovery_manual_retry").clone(alloc);
            },
            .unsafe_assistant_output, .unsafe_tool_start, .content_filter => {
                const cause = localized_text.text(.output, switch (self.kind) {
                    .unsafe_assistant_output => "activity_recovery_response_interrupted",
                    .unsafe_tool_start => "activity_recovery_tool_review",
                    .content_filter => "activity_recovery_blocked",
                    else => unreachable,
                });
                const action = localized_text.text(.output, switch (self.kind) {
                    .unsafe_assistant_output => "activity_recovery_partial_preserved",
                    .unsafe_tool_start => "activity_recovery_context_preserved",
                    .content_filter => "activity_recovery_content_filter",
                    else => unreachable,
                });
                if (self.diagnostic) |diagnostic| return localized_text.formatTuple(alloc, .ui_transcript, "recovery_warning_detail", .{ cause, diagnostic.view(), action });
                return localized_text.formatTuple(alloc, .ui_transcript, "recovery_warning_pair", .{ cause, action });
            },
            .auto_retry => {
                if (self.cause == .gateway_cutoff) {
                    const what = if (self.diagnostic) |*diagnostic| localized_text.LocalizedText{ .literal = diagnostic.view() } else localized_text.text(.output, "activity_recovery_gateway_default");
                    const next = if (self.retry_deadline != null) self.failed_attempt + 1 else self.failed_attempt;
                    if (self.delay_seconds > 0) return localized_text.formatTuple(alloc, .output, "activity_recovery_gateway_retry_seconds", .{ what, next, self.attempt_limit, self.delay_seconds });
                    return localized_text.formatTuple(alloc, .output, "activity_recovery_gateway_retry", .{ what, next, self.attempt_limit });
                }
                const cause = localizedCause(self.cause orelse .provider_unavailable, false);
                const action_value = self.action orelse .retrying_request;
                const action = localized_text.text(.output, switch (action_value) {
                    .retrying_request => "activity_recovery_retrying",
                    .continuing_response => "activity_recovery_restarting",
                    .regenerating_tool => "activity_recovery_regenerating",
                    .continuing_after_tool => "activity_recovery_after_tool",
                    .reconciling_tool => "activity_recovery_reconciling",
                    .waiting_for_connectivity => "activity_recovery_waiting",
                    .checking_liveness => "activity_recovery_checking",
                    .paused => "activity_recovery_paused",
                });
                if (action_value == .waiting_for_connectivity or action_value == .checking_liveness) {
                    if (self.delay_seconds > 0) return localized_text.formatTuple(alloc, .output, "activity_recovery_wait_seconds", .{ cause, action, self.delay_seconds });
                    return localized_text.formatTuple(alloc, .ui_transcript, "recovery_warning_pair", .{ cause, action });
                }
                if (self.delay_seconds > 0) {
                    if (self.diagnostic) |diagnostic| return localized_text.formatTuple(alloc, .output, "activity_recovery_retry_detail_seconds", .{ cause, diagnostic.localizedHumanText(), action, self.delay_seconds });
                    return localized_text.formatTuple(alloc, .output, "activity_recovery_retry_seconds", .{ cause, action, self.delay_seconds });
                }
                if (self.diagnostic) |diagnostic| return localized_text.formatTuple(alloc, .ui_transcript, "recovery_warning_detail", .{ cause, diagnostic.localizedHumanText(), action });
                return localized_text.formatTuple(alloc, .ui_transcript, "recovery_warning_pair", .{ cause, action });
            },
            .terminal_provider_error => {
                const cause = if (self.cause) |value| localizedCause(value, true) else localized_text.text(.output, if (self.required_action == .surface_stall) "activity_recovery_response_failed" else "activity_recovery_provider_unavailable");
                if (self.required_action == .surface_stall) {
                    if (self.diagnostic) |diagnostic| return localized_text.formatTuple(alloc, .output, "activity_recovery_stall_detail", .{ cause, diagnostic.localizedHumanText() });
                    return localized_text.formatTuple(alloc, .output, "activity_recovery_stall", .{cause});
                }
                if (self.cause == .gateway_cutoff) {
                    const what = if (self.diagnostic) |*diagnostic| localized_text.LocalizedText{ .literal = diagnostic.view() } else localized_text.text(.output, "activity_recovery_gateway_default");
                    if (self.failed_attempt != 1) return localized_text.formatTuple(alloc, .ui_transcript, "recovery_gateway_stopped_many", .{ what, self.failed_attempt });
                    return localized_text.formatTuple(alloc, .output, "activity_recovery_gateway_stopped", .{ what, self.failed_attempt, "" });
                }
                if (self.cause == .rate_limited) {
                    if (self.diagnostic) |diagnostic| return localized_text.formatTuple(alloc, .output, "activity_recovery_rate_paused_detail", .{ diagnostic.view(), self.failed_attempt });
                    return localized_text.formatTuple(alloc, .output, "activity_recovery_rate_paused", .{self.failed_attempt});
                }
                if (self.cause == .system_resumed) {
                    if (self.diagnostic) |diagnostic| return localized_text.formatTuple(alloc, .output, "activity_recovery_wake_paused_detail", .{ diagnostic.view(), self.failed_attempt });
                    return localized_text.formatTuple(alloc, .output, "activity_recovery_wake_paused", .{self.failed_attempt});
                }
                if (self.cause == .provider_stream_timeout) {
                    if (self.diagnostic) |diagnostic| return localized_text.formatTuple(alloc, .output, "activity_recovery_timeout_paused_detail", .{ diagnostic.view(), self.failed_attempt });
                    return localized_text.formatTuple(alloc, .output, "activity_recovery_timeout_paused", .{self.failed_attempt});
                }
                if (self.cause == .request_limit_reached) {
                    if (self.diagnostic) |diagnostic| return localized_text.formatTuple(alloc, .output, "activity_recovery_limit_paused_detail", .{ diagnostic.view(), self.failed_attempt, self.attempt_limit });
                    return localized_text.formatTuple(alloc, .output, "activity_recovery_limit_paused", .{ self.failed_attempt, self.attempt_limit });
                }
                const state = localized_text.text(.output, if (self.action == .paused) "activity_recovery_paused" else "activity_recovery_stopped");
                if (self.diagnostic) |diagnostic| {
                    if (self.failed_attempt != 1) return localized_text.formatTuple(alloc, .ui_transcript, "recovery_ended_detail_many", .{ cause, diagnostic.localizedHumanText(), state, self.failed_attempt });
                    return localized_text.formatTuple(alloc, .output, "activity_recovery_ended_detail", .{ cause, diagnostic.localizedHumanText(), state, self.failed_attempt, "" });
                }
                if (self.failed_attempt != 1) return localized_text.formatTuple(alloc, .ui_transcript, "recovery_ended_many", .{ cause, state, self.failed_attempt });
                return localized_text.formatTuple(alloc, .output, "activity_recovery_ended", .{ cause, state, self.failed_attempt, "" });
            },
        }
    }

    fn localizedCause(cause: ModelRecoveryCause, paused: bool) localized_text.LocalizedText {
        return localized_text.text(.output, switch (cause) {
            .network_interrupted => "activity_recovery_network_interrupted",
            .connectivity_lost => "activity_recovery_connection_lost",
            .response_interrupted => "activity_recovery_response_ended",
            .provider_stream_timeout => "activity_recovery_stream_timeout",
            .provider_unavailable => "activity_recovery_provider_unavailable",
            .gateway_cutoff => "activity_recovery_gateway_cutoff",
            .rate_limited => "activity_recovery_rate_limited",
            .system_resumed => "activity_recovery_system_resumed",
            .authentication => if (paused) "activity_recovery_auth_expired" else "activity_recovery_auth_refreshed",
            .request_limit_reached => "activity_recovery_request_limit",
            .compaction_prepared => if (paused) "activity_recovery_compaction_saved" else "activity_recovery_compaction_resuming",
        });
    }

    fn manualRetryLabel(self: RouteRecoveryStatus, buf: []u8, locale: i18n.Locale) []const u8 {
        if (self.diagnostic) |diagnostic| {
            return i18n.output.bufPrint(
                buf,
                locale,
                .activity_recovery_manual_retry_detail,
                .{diagnostic.view()},
            ) catch i18n.output.text(locale, .activity_recovery_manual_retry);
        }
        return i18n.output.text(locale, .activity_recovery_manual_retry);
    }

    fn fixedFailureLabel(
        self: RouteRecoveryStatus,
        buf: []u8,
        cause: []const u8,
        action: []const u8,
        locale: i18n.Locale,
    ) []const u8 {
        if (self.diagnostic) |diagnostic| {
            return std.fmt.bufPrint(
                buf,
                "⚠ {s}  {s}  {s}",
                .{ cause, diagnostic.view(), action },
            ) catch i18n.output.text(locale, .activity_recovery_failed);
        }
        return std.fmt.bufPrint(buf, "⚠ {s}  {s}", .{ cause, action }) catch i18n.output.text(locale, .activity_recovery_failed);
    }

    fn recoveryLabel(self: RouteRecoveryStatus, buf: []u8, locale: i18n.Locale) []const u8 {
        if (self.cause == .gateway_cutoff) return self.gatewayCutoffRetryLabel(buf, locale);
        const cause = switch (self.cause orelse .provider_unavailable) {
            .network_interrupted => i18n.output.text(locale, .activity_recovery_network_interrupted),
            .connectivity_lost => i18n.output.text(locale, .activity_recovery_connection_lost),
            .response_interrupted => i18n.output.text(locale, .activity_recovery_response_ended),
            .provider_stream_timeout => i18n.output.text(locale, .activity_recovery_stream_timeout),
            .provider_unavailable => i18n.output.text(locale, .activity_recovery_provider_unavailable),
            .gateway_cutoff => unreachable,
            .rate_limited => i18n.output.text(locale, .activity_recovery_rate_limited),
            .system_resumed => i18n.output.text(locale, .activity_recovery_system_resumed),
            .authentication => i18n.output.text(locale, .activity_recovery_auth_refreshed),
            .request_limit_reached => i18n.output.text(locale, .activity_recovery_request_limit),
            .compaction_prepared => i18n.output.text(locale, .activity_recovery_compaction_resuming),
        };
        const action_value = self.action orelse .retrying_request;
        const action = switch (action_value) {
            .retrying_request => i18n.output.text(locale, .activity_recovery_retrying),
            .continuing_response => i18n.output.text(locale, .activity_recovery_restarting),
            .regenerating_tool => i18n.output.text(locale, .activity_recovery_regenerating),
            .continuing_after_tool => i18n.output.text(locale, .activity_recovery_after_tool),
            .reconciling_tool => i18n.output.text(locale, .activity_recovery_reconciling),
            .waiting_for_connectivity => i18n.output.text(locale, .activity_recovery_waiting),
            .checking_liveness => i18n.output.text(locale, .activity_recovery_checking),
            .paused => i18n.output.text(locale, .activity_recovery_paused),
        };
        // Connectivity waits and liveness probes are un-budgeted: no attempt
        // counter and no raw error names, just the honest current state.
        if (action_value == .waiting_for_connectivity or action_value == .checking_liveness) {
            if (self.delay_seconds > 0) {
                return i18n.output.bufPrint(
                    buf,
                    locale,
                    .activity_recovery_wait_seconds,
                    .{ cause, action, self.delay_seconds },
                ) catch i18n.output.text(locale, .activity_recovery_recovering);
            }
            return std.fmt.bufPrint(
                buf,
                "⚠ {s}  {s}",
                .{ cause, action },
            ) catch i18n.output.text(locale, .activity_recovery_recovering);
        }
        if (self.delay_seconds > 0) {
            if (self.diagnostic) |diagnostic| {
                return i18n.output.bufPrint(
                    buf,
                    locale,
                    .activity_recovery_retry_detail_seconds,
                    .{ cause, diagnostic.humanText(locale), action, self.delay_seconds },
                ) catch i18n.output.text(locale, .activity_recovery_recovering);
            }
            return i18n.output.bufPrint(
                buf,
                locale,
                .activity_recovery_retry_seconds,
                .{ cause, action, self.delay_seconds },
            ) catch i18n.output.text(locale, .activity_recovery_recovering);
        }
        if (self.diagnostic) |diagnostic| {
            return std.fmt.bufPrint(
                buf,
                "⚠ {s}  {s}  {s}",
                .{ cause, diagnostic.humanText(locale), action },
            ) catch i18n.output.text(locale, .activity_recovery_recovering);
        }
        return std.fmt.bufPrint(
            buf,
            "⚠ {s}  {s}",
            .{ cause, action },
        ) catch i18n.output.text(locale, .activity_recovery_recovering);
    }

    /// The wait row names the attempt about to run; the in-flight beat (no
    /// deadline) already carries the attempt it is running.
    fn gatewayCutoffRetryLabel(self: RouteRecoveryStatus, buf: []u8, locale: i18n.Locale) []const u8 {
        const what = if (self.diagnostic) |*diagnostic| diagnostic.view() else i18n.output.text(locale, .activity_recovery_gateway_default);
        const next_attempt = if (self.retry_deadline != null) self.failed_attempt + 1 else self.failed_attempt;
        if (self.delay_seconds > 0) {
            return i18n.output.bufPrint(
                buf,
                locale,
                .activity_recovery_gateway_retry_seconds,
                .{ what, next_attempt, self.attempt_limit, self.delay_seconds },
            ) catch i18n.output.text(locale, .activity_recovery_gateway_retry_fallback);
        }
        return i18n.output.bufPrint(
            buf,
            locale,
            .activity_recovery_gateway_retry,
            .{ what, next_attempt, self.attempt_limit },
        ) catch i18n.output.text(locale, .activity_recovery_gateway_retry_fallback);
    }

    // Display names for paused and terminal recovery states; single source so
    // the stall and generic branches cannot drift. In-progress resume copy
    // stays in recoveryLabel, where the wording reads differently mid-flight.
    fn pausedCauseDisplayName(cause: ModelRecoveryCause, locale: i18n.Locale) []const u8 {
        return switch (cause) {
            .network_interrupted => i18n.output.text(locale, .activity_recovery_network_interrupted),
            .connectivity_lost => i18n.output.text(locale, .activity_recovery_connection_lost),
            .response_interrupted => i18n.output.text(locale, .activity_recovery_response_ended),
            .provider_stream_timeout => i18n.output.text(locale, .activity_recovery_stream_timeout),
            .provider_unavailable => i18n.output.text(locale, .activity_recovery_provider_unavailable),
            .gateway_cutoff => i18n.output.text(locale, .activity_recovery_gateway_cutoff),
            .rate_limited => i18n.output.text(locale, .activity_recovery_rate_limited),
            .system_resumed => i18n.output.text(locale, .activity_recovery_system_resumed),
            .authentication => i18n.output.text(locale, .activity_recovery_auth_expired),
            .request_limit_reached => i18n.output.text(locale, .activity_recovery_request_limit),
            .compaction_prepared => i18n.output.text(locale, .activity_recovery_compaction_saved),
        };
    }

    fn pausedLabel(self: RouteRecoveryStatus, buf: []u8, locale: i18n.Locale) []const u8 {
        if (self.required_action == .surface_stall) {
            const cause_text: []const u8 = if (self.cause) |cause|
                pausedCauseDisplayName(cause, locale)
            else
                i18n.output.text(locale, .activity_recovery_response_failed);
            if (self.diagnostic) |diagnostic| {
                return i18n.output.bufPrint(
                    buf,
                    locale,
                    .activity_recovery_stall_detail,
                    .{ cause_text, diagnostic.humanText(locale) },
                ) catch i18n.output.text(locale, .activity_recovery_stall_fallback);
            }
            return i18n.output.bufPrint(
                buf,
                locale,
                .activity_recovery_stall,
                .{cause_text},
            ) catch i18n.output.text(locale, .activity_recovery_stall_fallback);
        }
        const cause = self.cause orelse return self.pausedCauseLabel(buf, i18n.output.text(locale, .activity_recovery_provider_unavailable), locale);
        if (cause == .gateway_cutoff) {
            const what = if (self.diagnostic) |*diagnostic| diagnostic.view() else i18n.output.text(locale, .activity_recovery_gateway_default);
            const plural: []const u8 = if (locale != .en or self.failed_attempt == 1) "" else "s";
            return i18n.output.bufPrint(
                buf,
                locale,
                .activity_recovery_gateway_stopped,
                .{ what, self.failed_attempt, plural },
            ) catch i18n.output.text(locale, .activity_recovery_gateway_stopped_fallback);
        }
        if (cause == .rate_limited) {
            if (self.diagnostic) |diagnostic| {
                return i18n.output.bufPrint(
                    buf,
                    locale,
                    .activity_recovery_rate_paused_detail,
                    .{ diagnostic.view(), self.failed_attempt },
                ) catch i18n.output.text(locale, .activity_recovery_rate_paused_fallback);
            }
            return i18n.output.bufPrint(
                buf,
                locale,
                .activity_recovery_rate_paused,
                .{self.failed_attempt},
            ) catch i18n.output.text(locale, .activity_recovery_rate_paused_fallback);
        }
        if (cause == .system_resumed) {
            if (self.diagnostic) |diagnostic| {
                return i18n.output.bufPrint(
                    buf,
                    locale,
                    .activity_recovery_wake_paused_detail,
                    .{ diagnostic.view(), self.failed_attempt },
                ) catch i18n.output.text(locale, .activity_recovery_connection_paused);
            }
            return i18n.output.bufPrint(
                buf,
                locale,
                .activity_recovery_wake_paused,
                .{self.failed_attempt},
            ) catch i18n.output.text(locale, .activity_recovery_connection_paused);
        }
        if (cause == .provider_stream_timeout) {
            if (self.diagnostic) |diagnostic| {
                return i18n.output.bufPrint(
                    buf,
                    locale,
                    .activity_recovery_timeout_paused_detail,
                    .{ diagnostic.view(), self.failed_attempt },
                ) catch i18n.output.text(locale, .activity_recovery_timeout_paused_fallback);
            }
            return i18n.output.bufPrint(
                buf,
                locale,
                .activity_recovery_timeout_paused,
                .{self.failed_attempt},
            ) catch i18n.output.text(locale, .activity_recovery_timeout_paused_fallback);
        }
        if (cause == .request_limit_reached) {
            if (self.diagnostic) |diagnostic| {
                return i18n.output.bufPrint(
                    buf,
                    locale,
                    .activity_recovery_limit_paused_detail,
                    .{ diagnostic.view(), self.failed_attempt, self.attempt_limit },
                ) catch i18n.output.text(locale, .activity_recovery_limit_paused_fallback);
            }
            return i18n.output.bufPrint(
                buf,
                locale,
                .activity_recovery_limit_paused,
                .{ self.failed_attempt, self.attempt_limit },
            ) catch i18n.output.text(locale, .activity_recovery_limit_paused_fallback);
        }
        return self.pausedCauseLabel(buf, pausedCauseDisplayName(cause, locale), locale);
    }

    fn pausedCauseLabel(
        self: RouteRecoveryStatus,
        buf: []u8,
        name: []const u8,
        locale: i18n.Locale,
    ) []const u8 {
        // A lifecycle/safety pause (.paused action) can resume; a terminal
        // stop (no action) is honest about ending.
        const state_text: []const u8 = if (self.action == .paused)
            i18n.output.text(locale, .activity_recovery_paused)
        else
            i18n.output.text(locale, .activity_recovery_stopped);
        const plural: []const u8 = if (locale != .en or self.failed_attempt == 1) "" else "s";
        if (self.diagnostic) |diagnostic| {
            return i18n.output.bufPrint(
                buf,
                locale,
                .activity_recovery_ended_detail,
                .{ name, diagnostic.humanText(locale), state_text, self.failed_attempt, plural },
            ) catch i18n.output.text(locale, .activity_recovery_ended_fallback);
        }
        return i18n.output.bufPrint(
            buf,
            locale,
            .activity_recovery_ended,
            .{ name, state_text, self.failed_attempt, plural },
        ) catch i18n.output.text(locale, .activity_recovery_ended_fallback);
    }
};

test "localized recovery labels retain display semantics independently per locale" {
    const alloc = std.testing.allocator;
    const cases = [_]RouteRecoveryStatus{
        .{ .kind = .auto_recovered, .succeeded_attempt = 2 },
        .{ .kind = .manual_retry_without_fast },
        .{ .kind = .manual_retry_without_fast, .diagnostic = ModelFailureDiagnostic.init("provider detail") },
        .{ .kind = .manual_recovered_without_fast },
        .{ .kind = .unsafe_assistant_output },
        .{ .kind = .unsafe_tool_start, .diagnostic = ModelFailureDiagnostic.init("provider detail") },
        .{ .kind = .content_filter },
        .{ .kind = .auto_retry, .cause = .network_interrupted, .action = .waiting_for_connectivity },
        .{ .kind = .auto_retry, .cause = .connectivity_lost, .action = .checking_liveness, .delay_seconds = 5 },
        .{ .kind = .auto_retry, .cause = .authentication, .diagnostic = ModelFailureDiagnostic.init("ReadFailed") },
        .{ .kind = .auto_retry, .cause = .provider_unavailable, .delay_seconds = 5 },
        .{ .kind = .auto_retry, .cause = .response_interrupted, .delay_seconds = 5, .diagnostic = ModelFailureDiagnostic.init("ReadFailed") },
        .{ .kind = .auto_retry, .cause = .gateway_cutoff, .failed_attempt = 2, .attempt_limit = 3, .delay_seconds = 5 },
        .{ .kind = .terminal_provider_error, .required_action = .surface_stall },
        .{ .kind = .terminal_provider_error, .cause = .response_interrupted, .required_action = .surface_stall, .diagnostic = ModelFailureDiagnostic.init("ReadFailed") },
        .{ .kind = .terminal_provider_error, .cause = .gateway_cutoff, .failed_attempt = 1 },
        .{ .kind = .terminal_provider_error, .cause = .gateway_cutoff, .failed_attempt = 3 },
        .{ .kind = .terminal_provider_error, .cause = .rate_limited, .failed_attempt = 2, .diagnostic = ModelFailureDiagnostic.init("HTTP 429") },
        .{ .kind = .terminal_provider_error, .cause = .system_resumed, .failed_attempt = 2 },
        .{ .kind = .terminal_provider_error, .cause = .provider_stream_timeout, .failed_attempt = 2 },
        .{ .kind = .terminal_provider_error, .cause = .request_limit_reached, .failed_attempt = 3, .attempt_limit = 3 },
        .{ .kind = .terminal_provider_error, .cause = .compaction_prepared, .failed_attempt = 2, .action = .paused },
        .{ .kind = .terminal_provider_error, .cause = .network_interrupted, .failed_attempt = 1, .diagnostic = ModelFailureDiagnostic.init("ReadFailed") },
        .{ .kind = .terminal_provider_error, .cause = .network_interrupted, .failed_attempt = 3, .diagnostic = ModelFailureDiagnostic.init("external provider message") },
    };
    for (cases) |status| {
        const label = try status.localizedLabel(alloc);
        defer label.deinit(alloc);
        for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
            var buffer: [RouteRecoveryStatus.label_max_bytes]u8 = undefined;
            const rendered = try label.render(alloc, locale);
            defer alloc.free(rendered);
            try std.testing.expectEqualStrings(status.displayLabel(&buffer, locale), rendered);
        }
    }
}

test "model failure diagnostic truncation is bounded and utf8 safe" {
    const long = "provider_error: " ++ ("é" ** 200);
    const diagnostic = ModelFailureDiagnostic.init(long);

    try std.testing.expect(diagnostic.view().len <= ModelFailureDiagnostic.max_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(diagnostic.view()));
    try std.testing.expect(std.mem.endsWith(u8, diagnostic.view(), "..."));
}

pub const ChatRole = enum {
    system,
    user,
    assistant,
    tool,
};

pub const FinalToolIdentity = enum {
    valid,
    absent,
    empty,
    wrong_type,
};

pub const ToolExecutionProvenance = enum {
    reirin_local,
    provider_executed,
};

pub const ProviderResultIdentityFailure = enum {
    absent,
    empty,
    wrong_type,
    unmatched,
    ambiguous,
    missing_result,
    incomplete_streamed_input,
    invalid_tool_input,
    conflicting_tool_name,
    malformed_provider_executed,
    provenance_contradiction,
    malformed_preliminary,
    duplicate_result,
};

pub const ToolArgumentIntegrity = enum {
    valid,
    malformed_json,
    non_object_json,

    pub fn classifySerialized(
        alloc: std.mem.Allocator,
        serialized: []const u8,
    ) std.mem.Allocator.Error!ToolArgumentIntegrity {
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, serialized, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .malformed_json,
        };
        defer parsed.deinit();
        return .valid;
    }

    pub fn classifyFunctionInput(
        alloc: std.mem.Allocator,
        serialized: []const u8,
    ) std.mem.Allocator.Error!ToolArgumentIntegrity {
        const integrity = try classifySerialized(alloc, serialized);
        if (integrity != .valid) return integrity;
        // A complete JSON root is nonempty; only an object can start with '{'.
        return if (std.mem.trimStart(u8, serialized, " \t\r\n")[0] == '{') .valid else .non_object_json;
    }
};

/// Explains why raw function arguments were `malformed_json`, captured before
/// reirin replaces them with `{}`. It carries positions only: rejected argument
/// bytes never leave the parse step.
pub const ToolArgumentDiagnostic = struct {
    pub const Failure = enum {
        /// The input ended before the JSON value was complete.
        truncated,
        /// The scanner rejected the input at `error_offset`.
        syntax_error,
        /// The syntax was complete, but the parsed value was refused, such as
        /// an object that repeats a key.
        rejected_value,
    };

    failure: Failure,
    input_bytes: usize,
    /// Byte offset where scanning stopped; null when no single byte is at fault.
    error_offset: ?usize,

    /// Diagnoses raw input that failed `ToolArgumentIntegrity` classification.
    /// `scratch` backs only the scanner's nesting stack, released before return.
    pub fn diagnose(scratch: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error!ToolArgumentDiagnostic {
        var scanner = std.json.Scanner.initCompleteInput(scratch, raw);
        defer scanner.deinit();
        var position: std.json.Diagnostics = .{};
        scanner.enableDiagnostics(&position);
        while (true) {
            const token = scanner.next() catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                // Complete input cannot underrun; treat it as the same missing tail.
                error.UnexpectedEndOfInput, error.BufferUnderrun => .{
                    .failure = .truncated,
                    .input_bytes = raw.len,
                    .error_offset = raw.len,
                },
                error.SyntaxError => .{
                    .failure = .syntax_error,
                    .input_bytes = raw.len,
                    .error_offset = @min(raw.len, std.math.cast(usize, position.getByteOffset()) orelse raw.len),
                },
            };
            if (token == .end_of_document) return .{
                .failure = .rejected_value,
                .input_bytes = raw.len,
                .error_offset = null,
            };
        }
    }
};

/// Identifies the server and catalog offered to one model step.
pub const McpToolBinding = struct {
    runtime_generation: u64,
    connection_generation: u64,
    catalog_generation: u64,
    auth_generation: u64,
    authority_id: u64 = 0,
    definition_digest: [32]u8 = .{0} ** 32,
    /// Derived from explicit server annotations; old pins fail closed.
    speculation_eligible: bool = false,

    /// Transport renewal may change epochs without changing the advertised action.
    pub fn sameDefinition(self: McpToolBinding, other: McpToolBinding) bool {
        return self.runtime_generation == other.runtime_generation and
            self.authority_id == other.authority_id and
            std.mem.eql(u8, &self.definition_digest, &other.definition_digest);
    }
};

pub const CodeCallOrigin = struct {
    action_id: u64,
    ordinal: u32,
};

pub const NativeComputerKind = enum {
    anthropic_toolset,
    anthropic_20251124,
    openai_computer,
};

pub const NativeToolCall = struct {
    kind: NativeComputerKind,
    raw_json: []const u8,
};

pub const NativeToolResult = struct {
    kind: NativeComputerKind,
    acknowledged_safety_checks_json: ?[]const u8 = null,
};

pub const ToolCall = struct {
    /// Provider transports accept streamed and replayed arguments up to this
    /// size. It exceeds the 4 MiB write_file/edit_file content limit plus JSON
    /// escaping, so those tools, not the transport, reject oversized content.
    pub const max_arguments_bytes: usize = 16 * 1024 * 1024;
    /// Host-generated code child provenance, never a provider-issued call.
    code_origin: ?CodeCallOrigin = null,
    id: []const u8,
    name: []const u8,
    arguments_json: []const u8,
    argument_integrity: ToolArgumentIntegrity = .valid,
    /// Set when reirin rejected the raw arguments as `malformed_json`. Copies keep
    /// it; durable and provider encodings omit it.
    argument_diagnostic: ?ToolArgumentDiagnostic = null,
    provisional_id: ?[]const u8 = null,
    provider_result: ?[]const u8 = null,
    native: ?NativeToolCall = null,
    final_identity: FinalToolIdentity = .valid,
    provenance: ToolExecutionProvenance = .reirin_local,
    /// Borrowed only for this action. Copies and durable/provider encodings omit it.
    resolved_skill: ?*const skill_contract.PreparedSkill = null,
};

pub const WebSearchProgress = union(enum) {
    query_started: []const u8,
    results_received: struct {
        query: []const u8,
        result_count: usize,
    },
};

pub const WebSearchCompletion = struct {
    searches: u32,
    duration_ms: u64,
};

pub const WebFetchProgress = union(enum) {
    fetching: []const u8,
    converting: []const u8,
};

pub const WebFetchArtifactState = enum {
    none,
    stored,
    unavailable,
};

pub const WebFetchCompletion = struct {
    pub const max_url_len: usize = 192;

    url_buf: [max_url_len]u8 = [_]u8{0} ** max_url_len,
    url_len: u8 = 0,
    bytes: u64 = 0,
    status: u16 = 0,
    duration_ms: u64 = 0,
    cache_hit: bool = false,
    artifact_state: WebFetchArtifactState = .none,

    pub fn setUrl(self: *WebFetchCompletion, url_value: []const u8) void {
        const n = @min(url_value.len, max_url_len);
        @memcpy(self.url_buf[0..n], url_value[0..n]);
        self.url_len = @intCast(n);
    }

    pub fn url(self: *const WebFetchCompletion) []const u8 {
        return self.url_buf[0..self.url_len];
    }
};

/// A bounded value snapshot: safe to copy from a child worker to its parent.
/// Counts are tool attempts with terminal outcomes, not a percentage of a task.
pub const SubagentProgress = struct {
    phase: enum { queued, thinking, generating, running, awaiting_approval, finished } = .thinking,
    finished_tools: u64 = 0,
    failed_tools: u64 = 0,
    activity_buf: [160]u8 = @splat(0),
    activity_len: u8 = 0,
    /// Last sentence of the child's rendered answer, masked, one line.
    /// Display-only: cleared before any completion status leaves the host.
    output_buf: [160]u8 = @splat(0),
    output_len: u8 = 0,

    pub fn activity(self: *const SubagentProgress) []const u8 {
        return self.activity_buf[0..self.activity_len];
    }

    pub fn output(self: *const SubagentProgress) []const u8 {
        return self.output_buf[0..self.output_len];
    }
};

/// Live state of one running subagent call as the status band shows it.
/// A plain value carried on tool progress events; never persisted, never
/// part of any model context or permission review evidence.
pub const SubagentLiveStatus = struct {
    phase: @FieldType(SubagentProgress, "phase") = .thinking,
    /// Display name: the persistent agent name or `agent N`.
    name_buf: [32]u8 = @splat(0),
    name_len: u8 = 0,
    elapsed_ms: u64 = 0,
    /// Tool calls that reached a terminal outcome.
    steps: u64 = 0,
    failed_steps: u64 = 0,
    tokens: ?u64 = null,
    cost_usd: ?f64 = null,
    /// Current action, already masked and localized.
    activity_buf: [160]u8 = @splat(0),
    activity_len: u8 = 0,
    /// Last answer sentence, already masked.
    output_buf: [160]u8 = @splat(0),
    output_len: u8 = 0,

    pub fn name(self: *const SubagentLiveStatus) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn activity(self: *const SubagentLiveStatus) []const u8 {
        return self.activity_buf[0..self.activity_len];
    }

    pub fn output(self: *const SubagentLiveStatus) []const u8 {
        return self.output_buf[0..self.output_len];
    }
};

pub const PersistedToolStatus = enum {
    success,
    failure,
};

pub const FileEvidenceAction = enum {
    read,
    write,
    edit,
    delete,
    rename,
    copy,
    search,
    list,
    unknown,
};

pub const CommittedFilePresentationKind = enum {
    added,
    edited,
};

pub const CommittedFilePresentationLineKind = enum {
    context,
    addition,
    deletion,
    elision,
    notice,
};

pub const CommittedFilePresentationLine = struct {
    kind: CommittedFilePresentationLineKind,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []const u8,
};

pub const CommittedFilePresentation = struct {
    path: []const u8,
    kind: CommittedFilePresentationKind,
    lines: []const CommittedFilePresentationLine,
    additions: usize,
    deletions: usize,
    truncated: bool,
    previous_content: ?[]const u8 = null,
    after_content: ?[]const u8 = null,
    lifecycle_id: ?ToolLifecycleId = null,
    /// Content-addressed artifact handle holding the previous/after content
    /// pack in the session result store. When present, the durable record
    /// omits the inline contents and readers load them through the handle.
    /// In-memory live-turn presentations keep contents inline and leave this
    /// null; only the persistence projection sets it.
    content_handle: ?[]const u8 = null,
};

/// Rejects competing or wrongly typed durable content authorities. A
/// preview-only presentation may have neither inline snapshots nor a handle.
pub fn committedFilePresentationContentSourceValid(
    presentation: CommittedFilePresentation,
) bool {
    const handle = presentation.content_handle orelse return true;
    return presentation.previous_content == null and
        presentation.after_content == null and
        std.mem.startsWith(u8, handle, "diff-") and
        std.mem.endsWith(u8, handle, ".json");
}

pub const PersistedToolResult = struct {
    tool_images: []ToolImage = &.{},
    tool_image_handle: ?[]u8 = null,
    tool_call_id: []u8,
    tool_name: []u8,
    status: PersistedToolStatus,
    output: []u8,
    output_handle: ?[]u8 = null,
    preview: ?[]u8 = null,
    output_bytes: usize,
    stored_output_bytes: usize,
    truncated: bool = false,
    provider_native: bool = false,
    native: ?NativeToolResult = null,
    review_feedback: bool = false,
    created_at_ms: i64 = 0,
    permission_feedback: [][]u8 = &.{},
    committed_file_presentation: ?CommittedFilePresentation = null,
    command_output_replay: ?CommandOutputReplay = null,
    command_process_presentation: ?CommandProcessPresentation = null,
    terminal_action_presentation: ?TerminalActionPresentation = null,
};

pub const CommandOutputReplayDescriptor = struct {
    handle: []const u8,
    framed_bytes: usize,
};

pub const CommandOutputReplay = union(enum) {
    available: CommandOutputReplayDescriptor,
    unavailable,
};

pub const CancelledCommandPresentation = struct {
    output_replay: ?CommandOutputReplay = null,
    command_artifact_handle: ?[]const u8 = null,
};

pub const CommandProcessPresentation = union(enum) {
    exit_code: i64,
    signal: u32,
    timed_out,
    output_capture_failed,

    /// Display omits successful exits without discarding the raw host evidence.
    pub fn displayed(value: ?CommandProcessPresentation) ?CommandProcessPresentation {
        return switch (value orelse return null) {
            .exit_code => |code| if (code == 0) null else value,
            else => value,
        };
    }
};

test "evidence command process display omits only an observed zero exit" {
    try std.testing.expect(CommandProcessPresentation.displayed(null) == null);
    try std.testing.expect(CommandProcessPresentation.displayed(.{ .exit_code = 0 }) == null);
    const cases = [_]CommandProcessPresentation{
        .{ .exit_code = -1 },
        .{ .exit_code = 7 },
        .{ .signal = 9 },
        .timed_out,
        .output_capture_failed,
    };
    for (cases) |value| {
        try std.testing.expectEqual(value, CommandProcessPresentation.displayed(value).?);
    }
}

pub const TerminalReturnPresentation = union(enum) {
    started,
    condition_met,
    safety_ceiling,
    cancelled,
    exited: i32,
    signal: u32,
};

pub const TerminalFailurePresentation = enum {
    invalid_request,
    path_outside_workspace,
    unsupported_host,
    shell_unavailable,
    pty_unavailable,
    startup_failed,
    process_identity_unavailable,
    session_lost,
    session_not_found,
    invalid_lifecycle,
    authority_denied,
    authority_retired,
    lease_conflict,
    cursor_gap,
    screen_unavailable,
    protocol_incompatible,
    capacity_exceeded,
    cancelled,

    pub fn detail(self: TerminalFailurePresentation) []const u8 {
        return switch (self) {
            .invalid_request => "invalid request",
            .path_outside_workspace => "path is outside the workspace",
            .unsupported_host => "terminal host is unavailable",
            .shell_unavailable => "terminal shell is unavailable",
            .pty_unavailable => "terminal PTY is unavailable",
            .startup_failed => "terminal startup failed",
            .process_identity_unavailable => "terminal process identity is unavailable",
            .session_lost => "terminal session was lost",
            .session_not_found => "terminal session not found",
            .invalid_lifecycle => "terminal session is in an invalid lifecycle state",
            .authority_denied => "terminal authority denied",
            .authority_retired => "saved terminal authority is from an older reirin version; start a new terminal",
            .lease_conflict => "terminal control lease conflict",
            .cursor_gap => "terminal output cursor gap",
            .screen_unavailable => "terminal screen is unavailable",
            .protocol_incompatible => "terminal protocol is incompatible",
            .capacity_exceeded => "terminal capacity exceeded",
            .cancelled => "terminal action was cancelled",
        };
    }
};

pub const TerminalActionPresentation = union(enum) {
    returned: TerminalReturnPresentation,
    failed: TerminalFailurePresentation,

    pub fn outcomeKind(self: TerminalActionPresentation) ToolOutcomeKind {
        return switch (self) {
            .returned => |returned| switch (returned) {
                .started, .condition_met, .safety_ceiling => .completed,
                .cancelled => .cancelled,
                .exited => |code| if (code == 0) .completed else .failed,
                .signal => .failed,
            },
            .failed => |failed| if (failed == .cancelled)
                .cancelled
            else
                .failed,
        };
    }
};

pub const deferred_tool_result_output = "Not executed";
pub const context_deferred_tool_result_output = "Scoped project instructions were added before execution. Review them and reissue this tool call if it is still appropriate.";
pub const context_deferred_tool_status_label = "Reading project instructions before continuing:";

pub fn isContextDeferredToolResult(result: PersistedToolResult) bool {
    return result.status == .failure and
        std.mem.eql(u8, result.output, context_deferred_tool_result_output);
}

pub fn isDeferredToolResult(result: PersistedToolResult) bool {
    return result.status == .failure and
        (std.mem.eql(u8, result.output, deferred_tool_result_output) or
            std.mem.eql(u8, result.output, context_deferred_tool_result_output));
}

test "persisted deferred tool result classifier is exact" {
    var result = PersistedToolResult{
        .tool_call_id = @constCast("call_deferred"),
        .tool_name = @constCast("read_file"),
        .status = .failure,
        .output = @constCast(deferred_tool_result_output),
        .output_bytes = deferred_tool_result_output.len,
        .stored_output_bytes = deferred_tool_result_output.len,
    };

    try std.testing.expect(isDeferredToolResult(result));
    try std.testing.expect(!isContextDeferredToolResult(result));

    result.status = .success;
    try std.testing.expect(!isDeferredToolResult(result));
    try std.testing.expect(!isContextDeferredToolResult(result));

    result.status = .failure;
    result.output = @constCast("Not executed\n");
    try std.testing.expect(!isDeferredToolResult(result));

    result.output = @constCast("not executed");
    try std.testing.expect(!isDeferredToolResult(result));

    result.output = @constCast("tool failed");
    try std.testing.expect(!isDeferredToolResult(result));

    result.output = @constCast(context_deferred_tool_result_output);
    try std.testing.expect(isDeferredToolResult(result));
    try std.testing.expect(isContextDeferredToolResult(result));
}

pub const ToolResultMemory = struct {
    /// Host review feedback is retained for the agent, not security evidence.
    review_feedback: bool = false,
    native: ?NativeToolResult = null,
    tool_images: []const ToolImage = &.{},
    tool_image_handle: ?[]const u8 = null,
    output_handle: ?[]const u8 = null,
    preview: ?[]const u8 = null,
    output_bytes: usize = 0,
    stored_output_bytes: usize = 0,
    truncated: bool = false,
    model_view_covers_full_file: ?bool = null,
    /// One owned path per returned read_file span, including repeated paths.
    /// Non-null replaces argument-derived read evidence, even when empty.
    /// These reads are always partial; omitted spans have no entry.
    partial_read_paths: ?[]const []const u8 = null,
    committed_file_presentation: ?CommittedFilePresentation = null,
    command_output_replay: ?CommandOutputReplay = null,
    command_process_presentation: ?CommandProcessPresentation = null,
    terminal_action_presentation: ?TerminalActionPresentation = null,
    /// JSON object for code-mode children; never persisted.
    code_result: ?[]const u8 = null,
};

pub const ToolExecutionStep = struct {
    assistant: ?[]u8 = null,
    /// Tool-call group occurrence time, shared by parallel calls in this step.
    created_at_ms: ?i64 = null,
    /// Actual assistant event time, never the turn start or persistence time.
    assistant_created_at_ms: ?i64 = null,
    tool_calls: []ToolCall = &.{},
    tool_results: []PersistedToolResult = &.{},
    provider_replay: ?ProviderReplay = null,
};

/// Model framing for raw steering text, independent of permission authority.
/// Unmarked historical records replay exactly as stored.
pub const SteeringDeliveryForm = enum {
    plain,
    root_user,
    parent_agent,

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !SteeringDeliveryForm {
        const token = try source.nextAllocMax(alloc, .alloc_if_needed, options.max_value_len.?);
        defer switch (token) {
            .allocated_string, .allocated_number => |bytes| mem_utils.free(alloc, bytes),
            else => {},
        };
        const name = switch (token) {
            .string, .allocated_string => |bytes| bytes,
            else => return error.UnexpectedToken,
        };
        return std.meta.stringToEnum(SteeringDeliveryForm, name) orelse error.InvalidEnumTag;
    }

    pub fn jsonParseFromValue(_: std.mem.Allocator, source: std.json.Value, _: std.json.ParseOptions) !SteeringDeliveryForm {
        if (source != .string) return error.UnexpectedToken;
        return std.meta.stringToEnum(SteeringDeliveryForm, source.string) orelse error.InvalidEnumTag;
    }
};

/// A review correction is transcript/audit data, never model or user authority.
pub const CotReviewSignals = struct {
    conflict: f64,
    overthinking: f64,
};

pub const CotReviewProblemType = enum {
    unauthorized_action,
    inquiry_as_authorization,
    premature_stop,
    needless_permission_request,
    scope_substitution,
    guess_instead_of_evidence,
    unsupported_claim,
    git_history_without_intent,
    circular,
    speculation_instead_of_tool,
    over_planning,
    rederiving_context,
    other,

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !CotReviewProblemType {
        const token = try source.nextAllocMax(alloc, .alloc_if_needed, options.max_value_len.?);
        defer switch (token) {
            .allocated_string, .allocated_number => |bytes| mem_utils.free(alloc, bytes),
            else => {},
        };
        const name = switch (token) {
            .string, .allocated_string => |bytes| bytes,
            else => return error.UnexpectedToken,
        };
        return std.meta.stringToEnum(CotReviewProblemType, name) orelse error.InvalidEnumTag;
    }

    pub fn jsonParseFromValue(_: std.mem.Allocator, source: std.json.Value, _: std.json.ParseOptions) !CotReviewProblemType {
        if (source != .string) return error.UnexpectedToken;
        return std.meta.stringToEnum(CotReviewProblemType, source.string) orelse error.InvalidEnumTag;
    }
};

pub const CotReviewProblem = struct {
    type: CotReviewProblemType,
    quote: []const u8,
    evidence: []const u8,
};

pub const CotReview = struct {
    signals: CotReviewSignals,
    problems: []const CotReviewProblem,
    original_reasoning: []const u8,
    revised_reasoning: []const u8,
};

pub const PersistedCotReview = struct {
    review: CotReview,
    after_tool_step_count: usize = 0,
    created_at_ms: ?i64 = null,
};

/// Returns an owned deep copy; release with freeCotReview using the same allocator.
pub fn dupeCotReview(alloc: std.mem.Allocator, review: CotReview) !CotReview {
    const original = try mem_utils.dupe(alloc, review.original_reasoning);
    errdefer mem_utils.free(alloc, original);
    const revised = try mem_utils.dupe(alloc, review.revised_reasoning);
    errdefer mem_utils.free(alloc, revised);
    const problems = try alloc.alloc(CotReviewProblem, review.problems.len);
    var copied: usize = 0;
    errdefer {
        for (problems[0..copied]) |problem| {
            mem_utils.free(alloc, problem.quote);
            mem_utils.free(alloc, problem.evidence);
        }
        mem_utils.free(alloc, problems);
    }
    for (review.problems, problems) |problem, *copy| {
        const quote = try mem_utils.dupe(alloc, problem.quote);
        errdefer mem_utils.free(alloc, quote);
        copy.* = .{ .type = problem.type, .quote = quote, .evidence = try mem_utils.dupe(alloc, problem.evidence) };
        copied += 1;
    }
    return .{ .signals = review.signals, .problems = problems, .original_reasoning = original, .revised_reasoning = revised };
}

pub fn freeCotReview(alloc: std.mem.Allocator, review: CotReview) void {
    for (review.problems) |problem| {
        mem_utils.free(alloc, problem.quote);
        mem_utils.free(alloc, problem.evidence);
    }
    mem_utils.free(alloc, review.problems);
    mem_utils.free(alloc, review.original_reasoning);
    mem_utils.free(alloc, review.revised_reasoning);
}

pub fn dupePersistedCotReviews(alloc: std.mem.Allocator, reviews: []const PersistedCotReview) ![]PersistedCotReview {
    if (reviews.len == 0) return &.{};
    const copy = try alloc.alloc(PersistedCotReview, reviews.len);
    var copied: usize = 0;
    errdefer {
        for (copy[0..copied]) |item| freeCotReview(alloc, item.review);
        mem_utils.free(alloc, copy);
    }
    for (reviews, copy) |item, *dest| {
        dest.* = .{ .review = try dupeCotReview(alloc, item.review), .after_tool_step_count = item.after_tool_step_count, .created_at_ms = item.created_at_ms };
        copied += 1;
    }
    return copy;
}

pub fn freePersistedCotReviews(alloc: std.mem.Allocator, reviews: []const PersistedCotReview) void {
    for (reviews) |item| freeCotReview(alloc, item.review);
    mem_utils.free(alloc, reviews);
}

pub const PersistedSteering = struct {
    /// Raw steering bytes before delivery framing. Host reminders and older
    /// plain records retain their exact stored model-visible bytes.
    text: []u8,
    /// Transcript admission identity only; never model input or user authority.
    presentation_id: ?[]const u8 = null,
    created_at_ms: ?i64 = null,
    assistant_prefix: ?[]u8 = null,
    assistant_prefix_created_at_ms: ?i64 = null,
    after_tool_step_count: usize,
    delivery: SteeringDeliveryForm = .plain,
    /// Proven external-user steering. Older unmarked records may include
    /// parent-agent guidance and must not acquire authority from their text.
    root_user_authority: bool = false,
    /// Set when this entry is a host reminder, not user steering. It never
    /// carries user authority.
    host_reminder: ?HostReminderMeta = null,
    /// Exact live-published neutral continuation notice, not model instructions.
    /// Absent for reminders that were never published as transcript notices.
    host_reminder_notice: ?[]const u8 = null,
};

/// What a host reminder reports. Extend as new host state is delivered.
pub const HostReminderKind = enum {
    setting_change,
    /// Historical reminder kinds kept for persisted sessions; no new reminders use them.
    methodology,
    role,
    project_context,
    runtime_access,
    skill,
    mcp,
    child_result,
    background_turn_result,
    continuation,
    code_review,
    /// Historical reminder kinds in saved transcripts; no new reminders use them.
    intent_check,
    second_opinion,
    dream,
    kata,
    navigator,
    supervision,
};

/// Identity of a durable host reminder. `id` is the stable delivery id.
pub const HostReminderMeta = struct {
    kind: HostReminderKind,
    id: []const u8,
};

pub const host_reminder_open = "<system-reminder>\n";
pub const host_reminder_close = "\n</system-reminder>";

/// The exact model-visible bytes of a host reminder. Caller owns the result.
pub fn hostReminderText(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    return std.mem.concat(alloc, u8, &.{ host_reminder_open, text, host_reminder_close });
}

/// The reminder body without its envelope; the input when it has none.
pub fn hostReminderBody(wrapped: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, wrapped, host_reminder_open) or !std.mem.endsWith(u8, wrapped, host_reminder_close)) return wrapped;
    return wrapped[host_reminder_open.len .. wrapped.len - host_reminder_close.len];
}

pub const SteeringDelivery = enum(u8) { queued, applied, not_applied };

pub const FileEvidence = struct {
    path: []u8,
    new_path: ?[]u8 = null,
    tool_call_id: []u8,
    tool_name: []u8,
    action: FileEvidenceAction = .unknown,
    status: PersistedToolStatus = .success,
    model_view_covers_full_file: bool = false,
    stale: bool = false,
};

/// Planner checklist state; `pending` is the persisted name of a queued step.
pub const TurnChecklistState = enum { pending, active, done, failed };

/// Stable side-planner scale; never a continuation or stopping signal.
pub fn validWorkPoints(points: u8) bool {
    return switch (points) {
        1, 2, 3, 5, 8, 13, 21 => true,
        else => false,
    };
}

pub fn parseWorkPoints(raw: ?std.json.Value) ?u8 {
    const value = raw orelse return null;
    if (value != .integer or value.integer < 1 or value.integer > 21) return null;
    const points: u8 = @intCast(value.integer);
    return if (validWorkPoints(points)) points else null;
}

pub const TurnChecklistStep = struct {
    key: []const u8,
    label: []const u8,
    state: TurnChecklistState,
    /// Keys of the steps that must finish before this one starts.
    after: []const []const u8 = &.{},
    points: ?u8 = null,

    const Wire = struct {
        key: []const u8,
        label: []const u8,
        state: TurnChecklistState,
        after: []const []const u8 = &.{},
        points: ?std.json.Value = null,
    };

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !TurnChecklistStep {
        return fromWire(try std.json.innerParse(Wire, alloc, source, options));
    }

    pub fn jsonParseFromValue(alloc: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !TurnChecklistStep {
        return fromWire(try std.json.innerParseFromValue(Wire, alloc, source, options));
    }

    fn fromWire(wire: Wire) TurnChecklistStep {
        return .{ .key = wire.key, .label = wire.label, .state = wire.state, .after = wire.after, .points = parseWorkPoints(wire.points) };
    }

    // `after` is omitted when empty so records without dependencies keep their bytes.
    pub fn jsonStringify(self: TurnChecklistStep, writer: anytype) !void {
        try writer.beginObject();
        try writer.objectField("key");
        try writer.write(self.key);
        try writer.objectField("label");
        try writer.write(self.label);
        try writer.objectField("state");
        try writer.write(self.state);
        if (self.after.len > 0) {
            try writer.objectField("after");
            try writer.write(self.after);
        }
        if (self.points) |points| {
            try writer.objectField("points");
            try writer.write(points);
        }
        try writer.endObject();
    }
};

/// The progress tracker's checklist and runtime task lifecycle as it stood
/// when the turn ended. Owned by the containing `ExecutionMemory` when that
/// memory is owned.
pub const TurnChecklist = struct {
    pub const TaskKind = enum { other, coding, computer_use };

    /// Orthogonal task lifecycle owned by host/runtime continuation policy.
    /// Never overwritten by a latest-utterance surface form like a question mark.
    pub const Lifecycle = enum {
        idle,
        active,
        indefinite_active,
        waiting_user,
        blocked,
        completed,
        failed,
        cancelled,
    };

    lifecycle: Lifecycle = .active,
    task_kind: TaskKind = .other,
    goal: []const u8,
    steps: []const TurnChecklistStep,

    const Wire = struct {
        goal: []const u8,
        steps: []const TurnChecklistStep,
        lifecycle: ?Lifecycle = null,
        task_kind: TaskKind = .other,
        // Legacy persisted fields accepted and ignored so old sessions remain readable.
        mode: ?std.json.Value = null,
        methodology: ?std.json.Value = null,
        methodology_step: ?std.json.Value = null,
        role: ?std.json.Value = null,
        role_step: ?std.json.Value = null,
    };

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !TurnChecklist {
        return fromWire(try std.json.innerParse(Wire, alloc, source, options));
    }

    pub fn jsonParseFromValue(alloc: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !TurnChecklist {
        return fromWire(try std.json.innerParseFromValue(Wire, alloc, source, options));
    }

    fn fromWire(wire: Wire) TurnChecklist {
        const default_lifecycle: Lifecycle = blk: {
            for (wire.steps) |step| {
                if (step.state == .pending or step.state == .active) break :blk .active;
            }
            break :blk .completed;
        };
        return .{
            .lifecycle = wire.lifecycle orelse default_lifecycle,
            .task_kind = wire.task_kind,
            .goal = wire.goal,
            .steps = wire.steps,
        };
    }

    /// True while any step is still pending or active.
    pub fn hasOpenSteps(self: TurnChecklist) bool {
        for (self.steps) |step| {
            if (step.state == .pending or step.state == .active) return true;
        }
        return false;
    }

    pub fn jsonStringify(self: TurnChecklist, writer: anytype) !void {
        try writer.beginObject();
        try writer.objectField("goal");
        try writer.write(self.goal);
        if (self.lifecycle != .active) {
            try writer.objectField("lifecycle");
            try writer.write(self.lifecycle);
        }
        if (self.task_kind != .other) {
            try writer.objectField("task_kind");
            try writer.write(self.task_kind);
        }
        try writer.objectField("steps");
        try writer.write(self.steps);
        try writer.endObject();
    }
};

fn dupeKeys(alloc: std.mem.Allocator, keys: []const []const u8) ![]const []const u8 {
    if (keys.len == 0) return &.{};
    const out = try alloc.alloc([]const u8, keys.len);
    var copied: usize = 0;
    errdefer {
        for (out[0..copied]) |key| mem_utils.free(alloc, key);
        mem_utils.free(alloc, out);
    }
    for (keys, out) |key, *dest| {
        dest.* = try mem_utils.dupe(alloc, key);
        copied += 1;
    }
    return out;
}

fn freeKeys(alloc: std.mem.Allocator, keys: []const []const u8) void {
    for (keys) |key| mem_utils.free(alloc, key);
    mem_utils.free(alloc, keys);
}

pub fn dupeTurnChecklist(alloc: std.mem.Allocator, checklist: TurnChecklist) !TurnChecklist {
    const goal = try mem_utils.dupe(alloc, checklist.goal);
    errdefer mem_utils.free(alloc, goal);
    const steps = try alloc.alloc(TurnChecklistStep, checklist.steps.len);
    var copied: usize = 0;
    errdefer {
        for (steps[0..copied]) |step| {
            mem_utils.free(alloc, step.key);
            mem_utils.free(alloc, step.label);
            freeKeys(alloc, step.after);
        }
        mem_utils.free(alloc, steps);
    }
    for (checklist.steps, steps) |step, *dest| {
        const key = try mem_utils.dupe(alloc, step.key);
        errdefer mem_utils.free(alloc, key);
        const label = try mem_utils.dupe(alloc, step.label);
        errdefer mem_utils.free(alloc, label);
        dest.* = .{ .key = key, .label = label, .state = step.state, .after = try dupeKeys(alloc, step.after), .points = step.points };
        copied += 1;
    }
    return .{ .lifecycle = checklist.lifecycle, .task_kind = checklist.task_kind, .goal = goal, .steps = steps };
}

pub fn freeTurnChecklist(alloc: std.mem.Allocator, checklist: TurnChecklist) void {
    mem_utils.free(alloc, checklist.goal);
    for (checklist.steps) |step| {
        mem_utils.free(alloc, step.key);
        mem_utils.free(alloc, step.label);
        freeKeys(alloc, step.after);
    }
    mem_utils.free(alloc, checklist.steps);
}

test "turn checklist JSON omits empty dependencies and round-trips them" {
    const alloc = std.testing.allocator;
    const steps = [_]TurnChecklistStep{
        .{ .key = "a", .label = "Inspect", .state = .done },
        .{ .key = "b", .label = "Patch", .state = .pending, .after = &.{"a"}, .points = 3 },
        .{ .key = "c", .label = "Docs", .state = .pending },
    };
    const checklist: TurnChecklist = .{ .goal = "Fix", .steps = &steps };
    const json = try std.json.Stringify.valueAlloc(alloc, checklist, .{});
    defer alloc.free(json);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, json, "\"after\""));
    try std.testing.expect(std.mem.find(u8, json, "\"after\":[\"a\"]") != null);
    var parsed = try std.json.parseFromSlice(TurnChecklist, alloc, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("a", parsed.value.steps[1].after[0]);
    try std.testing.expectEqual(@as(?u8, 3), parsed.value.steps[1].points);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.steps[2].after.len);
    const copy = try dupeTurnChecklist(alloc, parsed.value);
    defer freeTurnChecklist(alloc, copy);
    try std.testing.expectEqualStrings("a", copy.steps[1].after[0]);
    try std.testing.expectEqual(@as(?u8, 3), copy.steps[1].points);
}

test "turn checklist task kind round-trips and copies" {
    const alloc = std.testing.allocator;
    for ([_]TurnChecklist.TaskKind{ .other, .coding, .computer_use }) |kind| {
        const saved: TurnChecklist = .{ .task_kind = kind, .goal = "Continue", .steps = &.{} };
        const json = try std.json.Stringify.valueAlloc(alloc, saved, .{});
        defer alloc.free(json);
        var parsed = try std.json.parseFromSlice(TurnChecklist, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(kind, parsed.value.task_kind);
        const copy = try dupeTurnChecklist(alloc, parsed.value);
        defer freeTurnChecklist(alloc, copy);
        try std.testing.expectEqual(kind, copy.task_kind);
    }
}

pub const ConversationPins = @import("conversation_pins.zig").ConversationPins;

pub const ExecutionMemory = struct {
    tool_steps: []ToolExecutionStep = &.{},
    files: []FileEvidence = &.{},
    /// User guidance consumed between model steps, with its chronological tool boundary.
    steering: []PersistedSteering = &.{},
    /// Display-only corrections; never projected into chat, steering, or security evidence.
    cot_reviews: []PersistedCotReview = &.{},
    turn_summary: ?TurnSummary = null,
    /// Bounded, sanitized display text for a terminal provider HTTP failure.
    /// Never included in model context or tool evidence.
    provider_error: ?localized_text.LocalizedText = null,
    /// Root-turn planner checklist at turn end; null when planning was off.
    checklist: ?TurnChecklist = null,
    /// Exact prefix and last-announced overlays at this history boundary.
    /// Null is a legacy or deliberately unpinned boundary.
    conversation_pins: ?ConversationPins = null,

    pub fn isEmpty(self: ExecutionMemory) bool {
        return self.tool_steps.len == 0 and self.files.len == 0 and self.steering.len == 0 and self.cot_reviews.len == 0;
    }
};

/// Image bytes returned by a tool; never a grant to read a user file.
pub const ToolImage = struct {
    data: []u8,
    mime_type: []u8,
    /// Host-authenticated paired-machine provenance; null is the legacy unnamed bucket.
    /// Owned like data and mime_type, and never sent as provider image content.
    machine: ?[]u8 = null,
};

pub fn freeToolImages(alloc: std.mem.Allocator, images: []const ToolImage) void {
    for (images) |image| {
        mem_utils.free(alloc, image.data);
        mem_utils.free(alloc, image.mime_type);
        if (image.machine) |machine| mem_utils.free(alloc, machine);
    }
    mem_utils.free(alloc, images);
}

pub fn dupeToolImages(alloc: std.mem.Allocator, images: []const ToolImage) ![]ToolImage {
    const copies = try alloc.alloc(ToolImage, images.len);
    var initialized: usize = 0;
    errdefer {
        for (copies[0..initialized]) |image| {
            mem_utils.free(alloc, image.data);
            mem_utils.free(alloc, image.mime_type);
            if (image.machine) |machine| mem_utils.free(alloc, machine);
        }
        mem_utils.free(alloc, copies);
    }
    for (images, 0..) |image, index| {
        const data = try mem_utils.dupe(alloc, image.data);
        errdefer mem_utils.free(alloc, data);
        const mime_type = try mem_utils.dupe(alloc, image.mime_type);
        errdefer mem_utils.free(alloc, mime_type);
        const machine = if (image.machine) |value| try mem_utils.dupe(alloc, value) else null;
        copies[index] = .{ .data = data, .mime_type = mime_type, .machine = machine };
        initialized += 1;
    }
    return copies;
}

/// Deep-copies every slice-bearing field of a ToolResultMemory so the caller's
/// copy is independent of the source's backing allocations. Use when the
/// source memory is owned by a shorter-lived scope (for example a parallel
/// tool attempt whose run result is deinitialized after assembly).
pub fn dupeToolResultMemory(alloc: std.mem.Allocator, memory: ToolResultMemory) !ToolResultMemory {
    const native = if (memory.native) |value| try dupeNativeToolResult(alloc, value) else null;
    errdefer if (native) |value| freeNativeToolResult(alloc, value);
    const tool_images = try dupeToolImages(alloc, memory.tool_images);
    errdefer freeToolImages(alloc, tool_images);
    const tool_image_handle = if (memory.tool_image_handle) |handle| try mem_utils.dupe(alloc, handle) else null;
    errdefer if (tool_image_handle) |handle| mem_utils.free(alloc, handle);
    const output_handle = if (memory.output_handle) |handle| try mem_utils.dupe(alloc, handle) else null;
    errdefer if (output_handle) |handle| mem_utils.free(alloc, handle);
    const preview = if (memory.preview) |value| try mem_utils.dupe(alloc, value) else null;
    errdefer if (preview) |value| mem_utils.free(alloc, value);
    const committed_file_presentation = if (memory.committed_file_presentation) |presentation|
        try dupeCommittedFilePresentation(alloc, presentation)
    else
        null;
    errdefer if (committed_file_presentation) |presentation| freeCommittedFilePresentation(alloc, presentation);
    const command_output_replay = if (memory.command_output_replay) |replay|
        try dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    const partial_read_paths = if (memory.partial_read_paths) |paths| blk: {
        const copies = try alloc.alloc([]const u8, paths.len);
        var initialized: usize = 0;
        errdefer {
            for (copies[0..initialized]) |path| mem_utils.free(alloc, path);
            mem_utils.free(alloc, copies);
        }
        for (paths, 0..) |path, index| {
            copies[index] = try mem_utils.dupe(alloc, path);
            initialized += 1;
        }
        break :blk copies;
    } else null;
    errdefer if (partial_read_paths) |paths| {
        for (paths) |path| mem_utils.free(alloc, path);
        mem_utils.free(alloc, paths);
    };
    const code_result = if (memory.code_result) |value| try mem_utils.dupe(alloc, value) else null;
    return .{
        .review_feedback = memory.review_feedback,
        .native = native,
        .tool_images = tool_images,
        .tool_image_handle = tool_image_handle,
        .output_handle = output_handle,
        .preview = preview,
        .output_bytes = memory.output_bytes,
        .stored_output_bytes = memory.stored_output_bytes,
        .truncated = memory.truncated,
        .model_view_covers_full_file = memory.model_view_covers_full_file,
        .partial_read_paths = partial_read_paths,
        .committed_file_presentation = committed_file_presentation,
        .command_output_replay = command_output_replay,
        .command_process_presentation = memory.command_process_presentation,
        .terminal_action_presentation = memory.terminal_action_presentation,
        .code_result = code_result,
    };
}

/// Frees the slice-bearing fields of a ToolResultMemory owned by the caller,
/// as produced by dupeToolResultMemory.
pub fn freeToolResultMemory(alloc: std.mem.Allocator, memory: ToolResultMemory) void {
    if (memory.native) |value| freeNativeToolResult(alloc, value);
    freeToolImages(alloc, memory.tool_images);
    if (memory.tool_image_handle) |handle| mem_utils.free(alloc, handle);
    if (memory.output_handle) |handle| mem_utils.free(alloc, handle);
    if (memory.preview) |value| mem_utils.free(alloc, value);
    if (memory.partial_read_paths) |paths| {
        for (paths) |path| mem_utils.free(alloc, path);
        mem_utils.free(alloc, paths);
    }
    if (memory.committed_file_presentation) |presentation| freeCommittedFilePresentation(alloc, presentation);
    if (memory.command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    if (memory.code_result) |value| mem_utils.free(alloc, value);
}

test "dupeToolResultMemory copies survive teardown of every source allocation" {
    const alloc = std.testing.allocator;
    const source_images = try alloc.alloc(ToolImage, 1);
    source_images[0] = .{
        .data = try alloc.dupe(u8, "aW1hZ2UtZGF0YQ=="),
        .mime_type = try alloc.dupe(u8, "image/png"),
        .machine = try alloc.dupe(u8, "buildbox"),
    };
    const source_paths = try alloc.alloc([]const u8, 2);
    source_paths[0] = try alloc.dupe(u8, "src/first.zig");
    source_paths[1] = try alloc.dupe(u8, "src/second.zig");
    const source: ToolResultMemory = .{
        .review_feedback = true,
        .native = .{ .kind = .openai_computer, .acknowledged_safety_checks_json = try alloc.dupe(u8, "[{\"id\":\"check_1\"}]") },
        .tool_images = source_images,
        .tool_image_handle = try alloc.dupe(u8, "image-result-1"),
        .output_handle = try alloc.dupe(u8, "result-1"),
        .preview = try alloc.dupe(u8, "preview text"),
        .output_bytes = 128,
        .stored_output_bytes = 64,
        .truncated = true,
        .model_view_covers_full_file = false,
        .partial_read_paths = source_paths,
        .command_output_replay = .{ .available = .{ .handle = try alloc.dupe(u8, "cmd-replay-1"), .framed_bytes = 42 } },
        .command_process_presentation = .{ .exit_code = 3 },
        .code_result = try alloc.dupe(u8, "{\"ok\":1}"),
    };
    const copy = try dupeToolResultMemory(alloc, source);
    // Tear down every source allocation; the testing allocator scribbles
    // freed memory, so an aliased copy reads garbage below.
    freeToolImages(alloc, source_images);
    alloc.free(source.tool_image_handle.?);
    alloc.free(source.output_handle.?);
    alloc.free(source.preview.?);
    freeCommandOutputReplay(alloc, source.command_output_replay.?);
    alloc.free(source.code_result.?);
    freeNativeToolResult(alloc, source.native.?);
    for (source_paths) |path| alloc.free(path);
    alloc.free(source_paths);

    try std.testing.expect(copy.review_feedback);
    try std.testing.expectEqual(NativeComputerKind.openai_computer, copy.native.?.kind);
    try std.testing.expectEqualStrings("[{\"id\":\"check_1\"}]", copy.native.?.acknowledged_safety_checks_json.?);
    try std.testing.expectEqual(@as(usize, 1), copy.tool_images.len);
    try std.testing.expectEqualStrings("aW1hZ2UtZGF0YQ==", copy.tool_images[0].data);
    try std.testing.expectEqualStrings("image/png", copy.tool_images[0].mime_type);
    try std.testing.expectEqualStrings("buildbox", copy.tool_images[0].machine.?);
    try std.testing.expectEqualStrings("image-result-1", copy.tool_image_handle.?);
    try std.testing.expectEqualStrings("result-1", copy.output_handle.?);
    try std.testing.expectEqualStrings("preview text", copy.preview.?);
    try std.testing.expectEqual(@as(usize, 128), copy.output_bytes);
    try std.testing.expectEqual(@as(usize, 64), copy.stored_output_bytes);
    try std.testing.expect(copy.truncated);
    try std.testing.expectEqual(@as(?bool, false), copy.model_view_covers_full_file);
    try std.testing.expectEqual(@as(usize, 2), copy.partial_read_paths.?.len);
    try std.testing.expectEqualStrings("src/first.zig", copy.partial_read_paths.?[0]);
    try std.testing.expectEqualStrings("src/second.zig", copy.partial_read_paths.?[1]);
    switch (copy.command_output_replay.?) {
        .available => |descriptor| {
            try std.testing.expectEqualStrings("cmd-replay-1", descriptor.handle);
            try std.testing.expectEqual(@as(usize, 42), descriptor.framed_bytes);
        },
        .unavailable => return error.TestUnexpectedResult,
    }
    try std.testing.expect(copy.command_process_presentation.? == .exit_code);
    try std.testing.expectEqualStrings("{\"ok\":1}", copy.code_result.?);

    freeToolResultMemory(alloc, copy);
}

test "dupeToolResultMemory frees only its own copies on allocation failure" {
    const source: ToolResultMemory = .{
        .native = .{ .kind = .openai_computer, .acknowledged_safety_checks_json = "[{\"id\":\"check_1\"}]" },
        .tool_images = &.{.{ .data = @constCast("aW1hZ2U="), .mime_type = @constCast("image/png"), .machine = @constCast("buildbox") }},
        .tool_image_handle = "image-result-1",
        .output_handle = "result-1",
        .preview = "preview",
        .partial_read_paths = &.{ "src/first.zig", "src/second.zig", "src/first.zig" },
        .command_output_replay = .{ .available = .{ .handle = "cmd-replay-1", .framed_bytes = 7 } },
        .code_result = "{}",
    };
    // Every allocation failure point must leave the source's slices untouched
    // and release exactly what the partial copy allocated.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(alloc: std.mem.Allocator) !void {
            const copy = try dupeToolResultMemory(alloc, source);
            freeToolResultMemory(alloc, copy);
        }
    }.check, .{});
}

/// A cut in the active context, not a second persisted history.
pub const ContextHistoryCut = struct {
    turns: usize = 0,
    tool_steps: usize = 0,
    steering: usize = 0,
};

pub const ImageAttachment = struct {
    id: usize = 0,
    path: []u8,
    media_type: []u8,
    snapshot_path: ?[]u8 = null,
    snapshot_sha256: ?[]u8 = null,
    /// Owned decoded image bytes for sessions without a filesystem snapshot
    /// backend (libreirin kernel sessions on native and wasm). When set, the
    /// attachment loads from memory instead of `snapshot_path`, and durable
    /// serializers embed the bytes so checkpoint/restore round-trips them.
    inline_data: ?[]u8 = null,
};

/// One applied prompt correction span. Borrowed by default; inside an owning
/// `PromptCorrection` both strings are owned (see `dupePromptCorrection`).
pub const PromptEdit = struct {
    from: []const u8,
    to: []const u8,
};

/// UI and persistence metadata for a corrected user prompt. `original` is the
/// text the user typed; the corrected text lives in the owning turn or draft.
/// When attached to an owning `UserTurn` or draft, `original`, every edit
/// string, and the `edits` slice are owned; free with `freePromptCorrection`.
/// Model projections never include this metadata.
pub const PromptCorrection = struct {
    /// Durable decoders reject metadata with more edits than this.
    pub const max_edits: usize = 1024;

    original: []const u8,
    edits: []const PromptEdit = &.{},
};

/// Caller owns the result; free with `freePromptCorrection`.
pub fn dupePromptCorrection(alloc: std.mem.Allocator, value: PromptCorrection) !PromptCorrection {
    const original = try mem_utils.dupe(alloc, value.original);
    errdefer mem_utils.free(alloc, original);
    const edits = try alloc.alloc(PromptEdit, value.edits.len);
    var filled: usize = 0;
    errdefer {
        for (edits[0..filled]) |edit| {
            mem_utils.free(alloc, edit.from);
            mem_utils.free(alloc, edit.to);
        }
        mem_utils.free(alloc, edits);
    }
    for (value.edits, edits) |source, *target| {
        const from = try mem_utils.dupe(alloc, source.from);
        errdefer mem_utils.free(alloc, from);
        target.* = .{ .from = from, .to = try mem_utils.dupe(alloc, source.to) };
        filled += 1;
    }
    return .{ .original = original, .edits = edits };
}

pub fn freePromptCorrection(alloc: std.mem.Allocator, value: PromptCorrection) void {
    mem_utils.free(alloc, value.original);
    for (value.edits) |edit| {
        mem_utils.free(alloc, edit.from);
        mem_utils.free(alloc, edit.to);
    }
    mem_utils.free(alloc, value.edits);
}

/// Heap bytes retained by an owned correction.
pub fn promptCorrectionRetainedBytes(value: PromptCorrection) usize {
    var total = value.original.len + value.edits.len * @sizeOf(PromptEdit);
    for (value.edits) |edit| total += edit.from.len + edit.to.len;
    return total;
}

test "prompt correction deep copy frees under allocation failure" {
    const edits = [_]PromptEdit{ .{ .from = "teh", .to = "the" }, .{ .from = "fiel", .to = "file" } };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator, source: []const PromptEdit) !void {
            const copy = try dupePromptCorrection(alloc, .{ .original = "open teh fiel", .edits = source });
            defer freePromptCorrection(alloc, copy);
            try std.testing.expectEqualStrings("open teh fiel", copy.original);
            try std.testing.expectEqual(@as(usize, 2), copy.edits.len);
            try std.testing.expectEqualStrings("file", copy.edits[1].to);
            try std.testing.expect(copy.edits[0].from.ptr != source[0].from.ptr);
        }
    }.run, .{edits[0..]});
}

pub const UserTurn = struct {
    /// Effective text: the corrected prompt when `correction` is set. This is
    /// the only user text model projections see.
    text: []u8,
    images: []ImageAttachment = &.{},
    /// Authoritative admitted skill names. The slice and each name are owned;
    /// never infer selections from prompt text or include them in model text.
    skills: []const []const u8 = &.{},
    /// Transcript presentation join only, separate from work and user authority.
    presentation_id: ?[]const u8 = null,
    /// Owning host root for transcript attribution; absent in older sessions.
    root_turn_id: ?u64 = null,
    /// Queued live steering promoted into its own turn. Model framing is
    /// replayed from this marker, never inferred from the raw prompt text.
    continuation: bool = false,
    /// Host-generated turn purpose, not fresh user authority. Preserve this
    /// provenance through history and recovery; never infer it from `text`.
    host_continuation: bool = false,
    /// Durable join key for manager-owned child work. This is metadata only;
    /// model projections never include it.
    work_id: ?[]u8 = null,
    /// Host-authored runtime context block (date, git branch/worktree, cwd,
    /// stale-shell note) stamped onto this durable user turn only when it
    /// changed since the previous stamp. Owned like `text`. Model projections
    /// append it after `text` via `userTurnModelText`; UI transcripts, titles,
    /// and public exports use `text` alone.
    runtime_context: ?[]u8 = null,
    /// Typed-original and applied edits when the prompt was corrected before
    /// submission. Owned like `text`; UI and persistence metadata only.
    correction: ?PromptCorrection = null,
};

/// Borrows both strings; use dupeProviderReplay/freeProviderReplay for ownership.
pub const ProviderReplay = struct {
    pub const max_bytes: usize = 4 * 1024 * 1024;
    source: @import("../config/model_provider.zig").ProviderSelection,
    parts_json: []const u8,

    pub fn matches(self: ProviderReplay, source: @import("../config/model_provider.zig").ProviderSelection) bool {
        return self.source.provider.same_authority(source.provider) and std.mem.eql(u8, self.source.model, source.model);
    }
};

pub fn dupeProviderReplay(alloc: std.mem.Allocator, value: ProviderReplay) !ProviderReplay {
    const model = try mem_utils.dupe(alloc, value.source.model);
    errdefer mem_utils.free(alloc, model);
    const parts = try mem_utils.dupe(alloc, value.parts_json);
    return .{ .source = .{ .provider = value.source.provider, .model = model }, .parts_json = parts };
}

pub fn freeProviderReplay(alloc: std.mem.Allocator, value: ProviderReplay) void {
    mem_utils.free(alloc, value.source.model);
    mem_utils.free(alloc, value.parts_json);
}

/// Private compaction metadata. Only rendered images and the reading guide are
/// provider-visible; source survives session persistence for re-pagination.
pub const SnapcompactArchive = struct {
    source_text: []const u8,
    initial_request: []const u8,
    legacy_frames: usize = 0,
    older_summary: []const u8 = "",
    dropped_bytes: usize = 0,
    dropped_frames: usize = 0,
};

pub fn dupeSnapcompactArchive(alloc: std.mem.Allocator, value: SnapcompactArchive) !SnapcompactArchive {
    const source_text = try mem_utils.dupe(alloc, value.source_text);
    errdefer mem_utils.free(alloc, source_text);
    const initial_request = try mem_utils.dupe(alloc, value.initial_request);
    errdefer mem_utils.free(alloc, initial_request);
    return .{
        .source_text = source_text,
        .initial_request = initial_request,
        .legacy_frames = value.legacy_frames,
        .older_summary = try mem_utils.dupe(alloc, value.older_summary),
        .dropped_bytes = value.dropped_bytes,
        .dropped_frames = value.dropped_frames,
    };
}

pub fn freeSnapcompactArchive(alloc: std.mem.Allocator, value: SnapcompactArchive) void {
    mem_utils.free(alloc, value.source_text);
    mem_utils.free(alloc, value.initial_request);
    mem_utils.free(alloc, value.older_summary);
}

pub const ChatMessage = struct {
    role: ChatRole,
    content: ?[]const u8 = null,
    /// Occurrence time captured at live ingress; restored unknowns stay null.
    created_at_ms: ?i64 = null,
    /// Separate tool-call frame time when assistant prose has its own frame.
    tool_step_created_at_ms: ?i64 = null,
    images: []const ImageAttachment = &.{},
    tool_call_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},
    provider_replay: ?ProviderReplay = null,
    tool_result_status: ?PersistedToolStatus = null,
    tool_result_memory: ?ToolResultMemory = null,
    permission_feedback: bool = false,
    /// Host-generated note (checklist continuation or durable host
    /// reminder). It carries no user authority: permission review, steering
    /// classification, and trusted root context never read it.
    host_continuation: bool = false,
    /// Durable host reminder identity when this message is one.
    host_reminder: ?HostReminderMeta = null,
    host_reminder_notice: ?[]const u8 = null,
    /// Checkpoint steering already carries its recorded delivery framing.
    restored_steering: bool = false,
    /// Typed framing keeps plain historical text from being reinterpreted.
    steering_delivery: SteeringDeliveryForm = .plain,
    /// Exact external-user steering before model framing. Only the trusted
    /// steering ingress or a marked durable entry may populate this lane.
    root_user_steering: ?[]const u8 = null,
    /// Transcript-only identity carried while steering becomes durable history.
    presentation_id: ?[]const u8 = null,
    // Source provenance for compaction, never permission authority.
    context_origin: enum { ordinary, user_turn, handoff } = .ordinary,
    snapcompact_archive: ?SnapcompactArchive = null,
    standalone_response: bool = false,
};

/// Returns a caller-owned shallow projection only when incompatible replay exists.
pub fn projectProviderReplay(
    alloc: std.mem.Allocator,
    messages: []const ChatMessage,
    source: @import("../config/model_provider.zig").ProviderSelection,
) !?[]ChatMessage {
    var projected: ?[]ChatMessage = null;
    errdefer if (projected) |owned| mem_utils.free(alloc, owned);
    for (messages, 0..) |message, index| {
        const replay = message.provider_replay orelse continue;
        if (replay.matches(source)) continue;
        if (projected == null) projected = try alloc.dupe(ChatMessage, messages);
        projected.?[index].provider_replay = null;
    }
    return projected;
}

test "provider replay projection preserves matching origin and excludes other routes" {
    const alloc = std.testing.allocator;
    const source = @import("../config/model_provider.zig").ProviderSelection{ .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"), .model = "model" };
    const messages = [_]ChatMessage{.{ .role = .assistant, .content = "answer", .provider_replay = .{ .source = source, .parts_json = "[]" } }};
    try std.testing.expect(try projectProviderReplay(alloc, &messages, source) == null);
    for ([_]@import("../config/model_provider.zig").ProviderSelection{
        .{ .provider = @import("../config/model_provider.zig").ProviderId.named("remote"), .model = "model" },
        .{ .provider = @import("../config/model_provider.zig").ProviderId.named("other"), .model = "model" },
        .{ .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"), .model = "different" },
    }) |other| {
        const projected = (try projectProviderReplay(alloc, &messages, other)).?;
        defer alloc.free(projected);
        try std.testing.expect(projected[0].provider_replay == null);
        try std.testing.expectEqualStrings("answer", projected[0].content.?);
        try std.testing.expect(messages[0].provider_replay != null);
        try std.testing.expect(try projectProviderReplay(alloc, projected, other) == null);
    }
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(a: std.mem.Allocator) !void {
            const input = [_]ChatMessage{.{ .role = .assistant, .provider_replay = .{ .source = .{ .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"), .model = "model" }, .parts_json = "[]" } }};
            const projected = (try projectProviderReplay(a, &input, .{ .provider = @import("../config/model_provider.zig").ProviderId.named("remote"), .model = "model" })).?;
            defer a.free(projected);
            const copy = try dupeProviderReplay(a, input[0].provider_replay.?);
            defer freeProviderReplay(a, copy);
        }
    }.check, .{});
}

pub const Usage = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_tokens: ?u64 = null,
    cache_write_tokens: ?u64 = null,
    reasoning_tokens: ?u64 = null,
};

/// Measured usage returned by a completed provider stream or recorded by the host.
/// `model` is owned by the completion carrying this value.
pub const ProviderBilling = struct {
    created_at_ms: i64,
    model: []const u8,
    /// Null when tokens were measured but no billing or usable price is known.
    total_cost: ?f64,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    reasoning_tokens: ?u64,
    billable_web_search_calls: u64,
    /// Set by the host when `total_cost` is estimated from catalog prices
    /// because the provider reported tokens but no billing.
    estimated: bool = false,
};

/// Absolute per-turn token totals. Input covers only user-submitted prompt text
/// and stays estimated; output may become exact from provider usage. Cache
/// counts sum provider-reported values across the turn's completed requests;
/// null means no request reported them, never zero.
pub const TurnTokenProgress = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    input_exact: bool = true,
    output_exact: bool = true,
    cache_read_tokens: ?u64 = null,
    cache_write_tokens: ?u64 = null,

    // Unreported cache counts are omitted so records without them keep their bytes.
    pub fn jsonStringify(self: TurnTokenProgress, writer: anytype) !void {
        try writer.beginObject();
        try writer.objectField("input_tokens");
        try writer.write(self.input_tokens);
        try writer.objectField("output_tokens");
        try writer.write(self.output_tokens);
        try writer.objectField("input_exact");
        try writer.write(self.input_exact);
        try writer.objectField("output_exact");
        try writer.write(self.output_exact);
        if (self.cache_read_tokens) |tokens| {
            try writer.objectField("cache_read_tokens");
            try writer.write(tokens);
        }
        if (self.cache_write_tokens) |tokens| {
            try writer.objectField("cache_write_tokens");
            try writer.write(tokens);
        }
        try writer.endObject();
    }
};

pub const ToolUsage = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    web_search_requests: u32 = 0,
};

pub const TurnSummary = struct {
    started_at_ms: i64 = 0,
    completed_at_ms: i64 = 0,
    thinking_duration_ms: u64 = 0,
    turn_duration_ms: u64 = 0,
    token_progress: TurnTokenProgress = .{},
};

pub const ProviderFinishReason = enum {
    stop,
    length,
    content_filter,
    tool_calls,
    provider_error,
    other,

    pub fn parse_unified(raw: []const u8) ?ProviderFinishReason {
        if (std.mem.eql(u8, raw, "stop")) return .stop;
        if (std.mem.eql(u8, raw, "length")) return .length;
        if (std.mem.eql(u8, raw, "content-filter")) return .content_filter;
        if (std.mem.eql(u8, raw, "tool-calls")) return .tool_calls;
        if (std.mem.eql(u8, raw, "error")) return .provider_error;
        if (std.mem.eql(u8, raw, "other")) return .other;
        return null;
    }

    pub fn label(self: ProviderFinishReason) []const u8 {
        return switch (self) {
            .stop => "stop",
            .length => "length",
            .content_filter => "content-filter",
            .tool_calls => "tool-calls",
            .provider_error => "error",
            .other => "other",
        };
    }
};

pub const ProviderFailureCause = enum {
    gateway_stream_timeout,
    non_retryable,
    rate_limited,
};

pub const ModelCompletion = struct {
    content: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},
    generation_id: ?[]const u8 = null,
    /// Owned gateway provider slug that actually served the request (the
    /// gateway's routing finalProvider/resolvedProvider). Null when the
    /// provider did not report routing metadata.
    resolved_provider: ?[]const u8 = null,
    billing: ?ProviderBilling = null,
    /// Gateway generation or resolved-model metadata was malformed or conflicting.
    generation_metadata_invalid: bool = false,
    /// An earlier delivery may have billed outside this generation identity.
    delivery_ambiguous: bool = false,
    provider_result_identity_failure: ?ProviderResultIdentityFailure = null,
    provider_failure_cause: ?ProviderFailureCause = null,
    provider_failure_detail: ?[]const u8 = null,
    /// Provider-owned opaque response items for the next stateless request in this turn.
    provider_state_json: ?[]const u8 = null,
    finish_reason: ?ProviderFinishReason = null,
    usage: Usage = .{},
};

pub fn parseGatewayTimestamp(text: []const u8) error{InvalidGatewayTimestamp}!i64 {
    if (text.len < 20 or
        text[4] != '-' or
        text[7] != '-' or
        text[10] != 'T' or
        text[13] != ':' or
        text[16] != ':')
    {
        return error.InvalidGatewayTimestamp;
    }
    const year = try parseTimestampDigits(text[0..4]);
    const month = try parseTimestampDigits(text[5..7]);
    const day = try parseTimestampDigits(text[8..10]);
    const hour = try parseTimestampDigits(text[11..13]);
    const minute = try parseTimestampDigits(text[14..16]);
    const second = try parseTimestampDigits(text[17..19]);
    if (year < 1970 or
        month < 1 or
        month > 12 or
        day < 1 or
        day > daysInMonth(year, month) or
        hour > 23 or
        minute > 59 or
        second > 59)
    {
        return error.InvalidGatewayTimestamp;
    }

    var cursor: usize = 19;
    var fractional_ms: i64 = 0;
    if (cursor < text.len and text[cursor] == '.') {
        cursor += 1;
        const fraction_start = cursor;
        while (cursor < text.len and std.ascii.isDigit(text[cursor])) cursor += 1;
        const fraction = text[fraction_start..cursor];
        if (fraction.len == 0 or fraction.len > 9) {
            return error.InvalidGatewayTimestamp;
        }
        const digits = @min(fraction.len, 3);
        fractional_ms = @intCast(try parseTimestampDigits(fraction[0..digits]));
        if (digits == 1) fractional_ms *= 100;
        if (digits == 2) fractional_ms *= 10;
    }
    if (cursor + 1 != text.len or text[cursor] != 'Z') {
        return error.InvalidGatewayTimestamp;
    }

    const days = daysFromCivil(year, month, day);
    const seconds = days * std.time.s_per_day +
        @as(i64, @intCast(hour * std.time.s_per_hour + minute * std.time.s_per_min + second));
    return seconds * std.time.ms_per_s + fractional_ms;
}

fn parseTimestampDigits(text: []const u8) error{InvalidGatewayTimestamp}!u32 {
    var result: u32 = 0;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidGatewayTimestamp;
        result = result * 10 + byte - '0';
    }
    return result;
}

fn daysInMonth(year: u32, month: u32) u32 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)) 29 else 28,
        else => unreachable,
    };
}

fn daysFromCivil(year_value: u32, month_value: u32, day_value: u32) i64 {
    var year: i64 = year_value;
    const month: i64 = month_value;
    const day: i64 = day_value;
    year -= @intFromBool(month <= 2);
    const era = @divFloor(year, 400);
    const year_of_era = year - era * 400;
    const shifted_month = month + (if (month > 2) @as(i64, -3) else 9);
    const day_of_year = @divFloor(153 * shifted_month + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

pub fn validGatewayGenerationId(id: []const u8) bool {
    if (id.len != 30 or !std.mem.startsWith(u8, id, "gen_")) return false;
    for (id[4..]) |char| switch (char) {
        '0'...'9', 'A'...'H', 'J'...'K', 'M'...'N', 'P'...'T', 'V'...'Z' => {},
        else => return false,
    };
    return true;
}

test "Gateway timestamps parse UTC fractions strictly" {
    try std.testing.expectEqual(
        @as(i64, 1_775_045_467_000),
        try parseGatewayTimestamp("2026-04-01T12:11:07Z"),
    );
    try std.testing.expectEqual(
        @as(i64, 1_775_045_467_123),
        try parseGatewayTimestamp("2026-04-01T12:11:07.123456Z"),
    );
    try std.testing.expectError(
        error.InvalidGatewayTimestamp,
        parseGatewayTimestamp("2026-02-30T12:11:07Z"),
    );
    try std.testing.expectError(
        error.InvalidGatewayTimestamp,
        parseGatewayTimestamp("2026-04-01T12:11:07+00:00"),
    );
}

pub const ProviderCompletionDisposition = enum {
    completed,
    length_limited,
    interrupted,
    provider_failure,
    invalid_completion,
};

pub fn allToolCallsProviderExecuted(tool_calls: []const ToolCall) bool {
    if (tool_calls.len == 0) return false;
    for (tool_calls) |call| {
        if (call.provenance != .provider_executed) return false;
    }
    return true;
}

pub fn classifyProviderCompletion(completion: ModelCompletion) ProviderCompletionDisposition {
    const finish_reason = completion.finish_reason orelse return .interrupted;
    return switch (finish_reason) {
        .provider_error, .content_filter => .provider_failure,
        .length => .length_limited,
        .tool_calls => if (completion.tool_calls.len > 0) .completed else .invalid_completion,
        .stop => if (completion.tool_calls.len == 0 or allToolCallsProviderExecuted(completion.tool_calls)) .completed else .invalid_completion,
        .other => if (completion.tool_calls.len == 0) .completed else .invalid_completion,
    };
}

test "provider completion disposition classifies finish reason and tool presence" {
    const call = ToolCall{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{}",
    };
    const cases = [_]struct {
        finish_reason: ?ProviderFinishReason,
        has_tool_calls: bool,
        expected: ProviderCompletionDisposition,
    }{
        .{ .finish_reason = null, .has_tool_calls = false, .expected = .interrupted },
        .{ .finish_reason = null, .has_tool_calls = true, .expected = .interrupted },
        .{ .finish_reason = .provider_error, .has_tool_calls = false, .expected = .provider_failure },
        .{ .finish_reason = .provider_error, .has_tool_calls = true, .expected = .provider_failure },
        .{ .finish_reason = .content_filter, .has_tool_calls = false, .expected = .provider_failure },
        .{ .finish_reason = .content_filter, .has_tool_calls = true, .expected = .provider_failure },
        .{ .finish_reason = .length, .has_tool_calls = false, .expected = .length_limited },
        .{ .finish_reason = .length, .has_tool_calls = true, .expected = .length_limited },
        .{ .finish_reason = .tool_calls, .has_tool_calls = true, .expected = .completed },
        .{ .finish_reason = .tool_calls, .has_tool_calls = false, .expected = .invalid_completion },
        .{ .finish_reason = .stop, .has_tool_calls = true, .expected = .invalid_completion },
        .{ .finish_reason = .other, .has_tool_calls = true, .expected = .invalid_completion },
        .{ .finish_reason = .stop, .has_tool_calls = false, .expected = .completed },
        .{ .finish_reason = .other, .has_tool_calls = false, .expected = .completed },
    };

    for (cases) |case| {
        try std.testing.expectEqual(
            case.expected,
            classifyProviderCompletion(.{
                .finish_reason = case.finish_reason,
                .tool_calls = if (case.has_tool_calls) &.{call} else &.{},
            }),
        );
    }
}

test "provider completion disposition allows terminal provider-executed tool calls" {
    const provider_call = ToolCall{
        .id = "provider_search",
        .name = "perplexity_search",
        .arguments_json = "{}",
        .provider_result = "{\"results\":[]}",
        .provenance = .provider_executed,
    };
    const local_call = ToolCall{
        .id = "local_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
    };
    const mixed_calls = [_]ToolCall{ provider_call, local_call };

    try std.testing.expectEqual(
        ProviderCompletionDisposition.completed,
        classifyProviderCompletion(.{
            .finish_reason = .stop,
            .tool_calls = &.{provider_call},
        }),
    );
    try std.testing.expectEqual(
        ProviderCompletionDisposition.invalid_completion,
        classifyProviderCompletion(.{
            .finish_reason = .stop,
            .tool_calls = &.{local_call},
        }),
    );
    try std.testing.expectEqual(
        ProviderCompletionDisposition.invalid_completion,
        classifyProviderCompletion(.{
            .finish_reason = .stop,
            .tool_calls = &mixed_calls,
        }),
    );
    try std.testing.expectEqual(
        ProviderCompletionDisposition.invalid_completion,
        classifyProviderCompletion(.{
            .finish_reason = .other,
            .tool_calls = &.{provider_call},
        }),
    );
}

test "ProviderFinishReason accepts only the canonical provider domain" {
    const cases = [_]struct {
        raw: []const u8,
        reason: ProviderFinishReason,
    }{
        .{ .raw = "stop", .reason = .stop },
        .{ .raw = "length", .reason = .length },
        .{ .raw = "content-filter", .reason = .content_filter },
        .{ .raw = "tool-calls", .reason = .tool_calls },
        .{ .raw = "error", .reason = .provider_error },
        .{ .raw = "other", .reason = .other },
    };

    for (cases) |case| {
        try std.testing.expectEqual(case.reason, ProviderFinishReason.parse_unified(case.raw).?);
        try std.testing.expectEqualStrings(case.raw, case.reason.label());
    }
    try std.testing.expect(ProviderFinishReason.parse_unified("") == null);
    try std.testing.expect(ProviderFinishReason.parse_unified("future-reason") == null);
}

pub const ConversationIdentity = struct {
    pub const max_bytes: usize = 256;
    pub const Failure = enum { empty, too_long, invalid_utf8 };

    pub fn invalidReason(value: []const u8) ?Failure {
        if (value.len == 0) return .empty;
        if (value.len > max_bytes) return .too_long;
        if (!std.unicode.utf8ValidateSlice(value)) return .invalid_utf8;
        return null;
    }
};

pub const AuthoritativeToolAdmission = union(enum) {
    admitted,
    reject_malformed_identity: FinalToolIdentity,
    reject_unstorable_identity: struct {
        field: enum { id, name, provisional_id },
        reason: ConversationIdentity.Failure,
    },
    reject_malformed_provider_result: ProviderResultIdentityFailure,
    reject_malformed_provider_arguments,
    reject_duplicate_identity,
};

pub fn authoritativeToolAdmission(completion: ModelCompletion) AuthoritativeToolAdmission {
    if (completion.provider_result_identity_failure) |failure| {
        return .{ .reject_malformed_provider_result = failure };
    }

    for (completion.tool_calls) |call| {
        const final_identity = if (call.final_identity == .valid and std.mem.trim(u8, call.id, " \t\r\n").len == 0)
            FinalToolIdentity.empty
        else
            call.final_identity;
        if (final_identity != .valid) {
            return if (call.provenance == .provider_executed)
                .{ .reject_malformed_provider_result = switch (final_identity) {
                    .absent => .absent,
                    .empty => .empty,
                    .wrong_type => .wrong_type,
                    .valid => unreachable,
                } }
            else
                .{ .reject_malformed_identity = final_identity };
        }
    }

    for (completion.tool_calls, 0..) |call, i| {
        for (completion.tool_calls[0..i]) |prior| {
            if (std.mem.eql(u8, prior.id, call.id)) return .reject_duplicate_identity;
        }
    }

    for (completion.tool_calls) |call| {
        if (ConversationIdentity.invalidReason(call.id)) |reason| {
            return .{ .reject_unstorable_identity = .{ .field = .id, .reason = reason } };
        }
        if (ConversationIdentity.invalidReason(call.name)) |reason| {
            return .{ .reject_unstorable_identity = .{ .field = .name, .reason = reason } };
        }
        if (call.provisional_id) |id| {
            if (ConversationIdentity.invalidReason(id)) |reason| {
                return .{ .reject_unstorable_identity = .{ .field = .provisional_id, .reason = reason } };
            }
        }
    }

    for (completion.tool_calls) |call| {
        if (call.provenance == .provider_executed and
            call.argument_integrity == .malformed_json)
        {
            return .reject_malformed_provider_arguments;
        }
    }

    for (completion.tool_calls) |call| {
        if (call.provenance == .provider_executed and call.provider_result == null) {
            return .{ .reject_malformed_provider_result = .missing_result };
        }
    }

    return .admitted;
}

test "authoritative tool admission rejects blank current call ids" {
    for ([_][]const u8{ "", " ", "\t\r\n" }) |id| {
        const calls = [_]ToolCall{.{ .id = id, .name = "read_file", .arguments_json = "{}" }};
        try std.testing.expectEqualDeep(
            AuthoritativeToolAdmission{ .reject_malformed_identity = .empty },
            authoritativeToolAdmission(.{ .tool_calls = &calls }),
        );
    }
}

test "authoritative tool admission rejects unstorable names" {
    const oversized = [_]u8{'n'} ** 257;
    const cases = [_]struct { value: []const u8, reason: ConversationIdentity.Failure }{
        .{ .value = "", .reason = .empty },
        .{ .value = &oversized, .reason = .too_long },
        .{ .value = "\xff", .reason = .invalid_utf8 },
    };
    for ([_]ToolExecutionProvenance{ .reirin_local, .provider_executed }) |provenance| {
        for (cases) |case| {
            const calls = [_]ToolCall{.{ .id = "call", .name = case.value, .arguments_json = "{}", .provenance = provenance, .provider_result = "result" }};
            try std.testing.expectEqualDeep(
                AuthoritativeToolAdmission{ .reject_unstorable_identity = .{ .field = .name, .reason = case.reason } },
                authoritativeToolAdmission(.{ .tool_calls = &calls }),
            );
        }
    }
}

test "authoritative tool admission rejects unstorable correlation identities" {
    const oversized = [_]u8{'i'} ** 257;
    const cases = [_]struct { value: []const u8, reason: ConversationIdentity.Failure }{
        .{ .value = &oversized, .reason = .too_long },
        .{ .value = "\xff", .reason = .invalid_utf8 },
    };
    for (cases) |case| {
        const calls = [_]ToolCall{.{ .id = case.value, .name = "read_file", .arguments_json = "{}" }};
        try std.testing.expectEqualDeep(
            AuthoritativeToolAdmission{ .reject_unstorable_identity = .{ .field = .id, .reason = case.reason } },
            authoritativeToolAdmission(.{ .tool_calls = &calls }),
        );
        const provisional = [_]ToolCall{.{ .id = "call", .name = "read_file", .arguments_json = "{}", .provisional_id = case.value }};
        try std.testing.expectEqualDeep(
            AuthoritativeToolAdmission{ .reject_unstorable_identity = .{ .field = .provisional_id, .reason = case.reason } },
            authoritativeToolAdmission(.{ .tool_calls = &provisional }),
        );
    }
    const empty_provisional = [_]ToolCall{.{ .id = "call", .name = "read_file", .arguments_json = "{}", .provisional_id = "" }};
    try std.testing.expectEqualDeep(
        AuthoritativeToolAdmission{ .reject_unstorable_identity = .{ .field = .provisional_id, .reason = .empty } },
        authoritativeToolAdmission(.{ .tool_calls = &empty_provisional }),
    );
}

test "authoritative tool admission preserves bounded canonical identity formats" {
    const boundary = [_]u8{'i'} ** 256;
    const unicode_boundary = "é" ** 128;
    for ([_][]const u8{ &boundary, unicode_boundary, "functions.read_file:0", "unknown/tool" }) |identity| {
        for ([_]ToolExecutionProvenance{ .reirin_local, .provider_executed }) |provenance| {
            const calls = [_]ToolCall{.{ .id = identity, .name = identity, .provisional_id = identity, .arguments_json = "{}", .provenance = provenance, .provider_result = "result" }};
            try std.testing.expectEqual(AuthoritativeToolAdmission.admitted, authoritativeToolAdmission(.{ .tool_calls = &calls }));
        }
    }
}

test "authoritative tool admission rejects duplicate final ids across provenance" {
    const local_calls = [_]ToolCall{
        .{ .id = "duplicate_1", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" },
        .{ .id = "duplicate_1", .name = "read_file", .arguments_json = "{\"path\":\"b\"}" },
    };
    const provider_calls = [_]ToolCall{
        .{
            .id = "duplicate_1",
            .name = "parallel_search",
            .arguments_json = "{}",
            .provider_result = "{\"results\":[]}",
            .provenance = .provider_executed,
        },
        .{
            .id = "duplicate_1",
            .name = "parallel_search",
            .arguments_json = "{}",
            .provider_result = "{\"results\":[]}",
            .provenance = .provider_executed,
        },
    };
    const mixed_calls = [_]ToolCall{
        .{
            .id = "duplicate_1",
            .name = "parallel_search",
            .arguments_json = "{}",
            .provider_result = "{\"results\":[]}",
            .provenance = .provider_executed,
        },
        .{ .id = "duplicate_1", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" },
    };
    const cases = [_][]const ToolCall{
        &local_calls,
        &provider_calls,
        &mixed_calls,
    };

    for (cases) |calls| {
        switch (authoritativeToolAdmission(.{ .tool_calls = calls })) {
            .reject_duplicate_identity => {},
            else => return error.TestUnexpectedResult,
        }
    }
}

test "authoritative tool admission rejects malformed provider arguments but admits local recovery" {
    const local_call = ToolCall{
        .id = "local_1",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    };
    try std.testing.expectEqual(
        AuthoritativeToolAdmission.admitted,
        authoritativeToolAdmission(.{ .tool_calls = &.{local_call} }),
    );

    const provider_call = ToolCall{
        .id = "provider_1",
        .name = "parallel_search",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
        .provider_result = "{\"results\":[]}",
        .provenance = .provider_executed,
    };
    try std.testing.expectEqual(
        AuthoritativeToolAdmission.reject_malformed_provider_arguments,
        authoritativeToolAdmission(.{ .tool_calls = &.{provider_call} }),
    );
}

pub const ConversationLanguage = struct {
    pub const max_len: usize = 24;

    bytes: [max_len]u8 = [_]u8{0} ** max_len,
    len: u8 = 0,

    pub fn default() ConversationLanguage {
        return literal("und");
    }

    pub fn literal(comptime tag: []const u8) ConversationLanguage {
        if (tag.len == 0 or tag.len > max_len) @compileError("invalid conversation language literal");

        var value: ConversationLanguage = .{};
        value.len = @intCast(tag.len);
        @memcpy(value.bytes[0..tag.len], tag);
        return value;
    }

    pub fn fromSlice(tag: []const u8) !ConversationLanguage {
        const trimmed = std.mem.trim(u8, tag, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > max_len) return error.InvalidConversationLanguage;

        var value: ConversationLanguage = .{};
        value.len = @intCast(trimmed.len);
        @memcpy(value.bytes[0..trimmed.len], trimmed);
        return value;
    }

    pub fn view(self: *const ConversationLanguage) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const AssistantHistoryTurn = struct {
    user: UserTurn,
    assistant: []u8,
    assistant_created_at_ms: ?i64 = null,
    execution: ExecutionMemory = .{},
    provider_replay: ?ProviderReplay = null,
};

pub const InterruptedTerminalReason = enum {
    cancelled,
    failed,
};

pub const CancellationOrigin = enum {
    turn,
    compaction,
};

pub const InterruptedHistoryTurn = struct {
    user: UserTurn,
    assistant: ?[]u8 = null,
    assistant_created_at_ms: ?i64 = null,
    tool_call: ?ToolCall = null,
    completed_tool_names: [][]u8 = &.{},
    execution: ExecutionMemory = .{},
    cancelled_command: ?CancelledCommandPresentation = null,
    terminal_reason: InterruptedTerminalReason = .cancelled,
    cancellation_origin: CancellationOrigin = .turn,
};

pub const context_handoff_open = "<context_handoff>";
pub const context_handoff_close = "</context_handoff>";
/// Appended to a restored handoff whose snapcompact archive pages could not
/// be loaded or failed digest verification; the pages are dropped.
pub const snapcompact_frames_unavailable_note =
    "\n\nNote: the archived conversation images for this checkpoint are unavailable. " ++
    "Re-derive earlier details from the workspace (re-read files, re-run commands) instead of guessing.";

pub const CompactedSummaryHistoryTurn = struct {
    summary: []u8,
    removed_turn_count: usize,
    compaction_count: usize,
    /// Legacy compacted root text retained for storage compatibility. It is
    /// model context only and never permission authority.
    root_user_messages: [][]u8 = &.{},
    /// Legacy completeness marker retained for storage compatibility.
    root_user_messages_complete: bool = true,
    /// Legacy compacted feedback retained for storage compatibility. It is not
    /// permission authority.
    permission_feedback: [][]u8 = &.{},
    /// Legacy completeness marker retained for storage compatibility.
    permission_feedback_complete: bool = true,
    /// Snapcompact archive pages attached to the handoff in reading order.
    /// Empty for text summaries. Owned image attachments (PNG).
    frames: []ImageAttachment = &.{},
    snapcompact_archive: ?SnapcompactArchive = null,
    /// Count of retained pre-compaction full turns immediately following this
    /// checkpoint in active history (in-memory & restored from log).
    retained_turn_count: usize = 0,
    /// Count of retained pre-compaction tool steps at the start of the active
    /// turn immediately following `retained_turn_count` (restored from log).
    retained_active_tool_steps: usize = 0,
};

pub const HistoryTurn = union(enum) {
    compacted_summary: CompactedSummaryHistoryTurn,
    assistant: AssistantHistoryTurn,
    interrupted: InterruptedHistoryTurn,
};

pub fn setHistoryTurnSummary(turn: *HistoryTurn, summary: TurnSummary) void {
    switch (turn.*) {
        .assistant => |*entry| entry.execution.turn_summary = summary,
        .interrupted => |*entry| entry.execution.turn_summary = summary,
        .compacted_summary => {},
    }
}

pub fn historyTurnSummary(turn: HistoryTurn) ?TurnSummary {
    return switch (turn) {
        .assistant => |entry| entry.execution.turn_summary,
        .interrupted => |entry| entry.execution.turn_summary,
        .compacted_summary => null,
    };
}

pub const FinishedPromptProjection = enum {
    history_default,
    assistant_text,
};

pub const SnapshotFileOwnership = struct {
    /// Shared lifetime for snapshot files after worker completion. Copies must
    /// retain/release; accepted history transfers deletion responsibility.
    ctx: *anyopaque,
    retain_fn: *const fn (*anyopaque) void,
    release_fn: *const fn (*anyopaque) void,
    transfer_fn: *const fn (*anyopaque) void,

    pub fn retain(self: SnapshotFileOwnership) void {
        self.retain_fn(self.ctx);
    }

    pub fn release(self: SnapshotFileOwnership) void {
        self.release_fn(self.ctx);
    }

    pub fn transfer(self: SnapshotFileOwnership) void {
        self.transfer_fn(self.ctx);
    }
};

/// Transient UI delivery identity for an already-durable root history update.
pub const RootHistoryDelivery = struct {
    turn_id: u64,
    sequence: u64,
};

pub const FinishedPrompt = struct {
    turn: HistoryTurn,
    /// Owned display-only text; never serialized as conversation history.
    presentation_text: ?[]const u8 = null,
    summary: ?TurnSummary = null,
    terminal_projection: FinishedPromptProjection = .history_default,
    terminal_outcome: ?TurnPresentationOutcome = null,
    snapshot_file_ownership: ?SnapshotFileOwnership = null,
    root_delivery: ?RootHistoryDelivery = null,
};

pub const PermissionMode = enum {
    ask,
    auto,
    full_access,

    pub fn id(self: PermissionMode) []const u8 {
        return switch (self) {
            .ask => "ask",
            .auto => "auto",
            .full_access => "full-access",
        };
    }

    pub fn parse(raw: []const u8) ?PermissionMode {
        if (std.ascii.eqlIgnoreCase(raw, PermissionMode.ask.id())) return .ask;
        if (std.ascii.eqlIgnoreCase(raw, PermissionMode.auto.id())) return .auto;
        if (std.ascii.eqlIgnoreCase(raw, PermissionMode.full_access.id())) return .full_access;
        return null;
    }
};

pub const RuleDecision = enum {
    none,
    allow,
    ask,
    deny,
};

pub const ContentHash = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub const ToolChoice = enum {
    auto,
    none,
    required,

    pub fn label(self: ToolChoice) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?ToolChoice {
        if (std.ascii.eqlIgnoreCase(raw, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(raw, "none")) return .none;
        return null;
    }
};

pub const ReasoningEffort = union(enum) {
    auto,
    named: Name,

    pub const max_name_bytes = 64;
    pub const max_options = 16;

    pub const Name = struct {
        bytes: [max_name_bytes]u8,
        len: u8,

        fn parse(raw: []const u8) ?Name {
            if (raw.len == 0 or raw.len > max_name_bytes) return null;
            for (raw) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return null;
            }

            var name = Name{
                .bytes = [_]u8{0} ** max_name_bytes,
                .len = @intCast(raw.len),
            };
            @memcpy(name.bytes[0..raw.len], raw);
            return name;
        }

        fn literal(comptime raw: []const u8) Name {
            const parsed = comptime Name.parse(raw);
            if (parsed) |name| return name;
            @compileError("invalid reasoning effort literal: " ++ raw);
        }

        fn view(self: *const Name) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    pub fn literal(comptime raw: []const u8) ReasoningEffort {
        return .{ .named = Name.literal(raw) };
    }

    pub fn label(self: *const ReasoningEffort) []const u8 {
        return switch (self.*) {
            .auto => "auto",
            .named => |*name| name.view(),
        };
    }

    pub fn displayLabel(self: *const ReasoningEffort) []const u8 {
        return switch (self.*) {
            .auto => "default",
            .named => self.label(),
        };
    }

    pub fn gatewayValue(self: *const ReasoningEffort) ?[]const u8 {
        return switch (self.*) {
            .auto => null,
            .named => self.label(),
        };
    }

    pub fn parse(raw: []const u8) ?ReasoningEffort {
        if (std.ascii.eqlIgnoreCase(raw, "auto") or
            std.ascii.eqlIgnoreCase(raw, "adaptive") or
            std.ascii.eqlIgnoreCase(raw, "default")) return .auto;
        return .{ .named = Name.parse(raw) orelse return null };
    }

    pub fn parseDisplayLabel(raw: []const u8) ?ReasoningEffort {
        return parse(raw);
    }

    pub fn eql(a: ReasoningEffort, b: ReasoningEffort) bool {
        return switch (a) {
            .auto => b == .auto,
            .named => |a_name| switch (b) {
                .auto => false,
                .named => |b_name| std.mem.eql(u8, a_name.view(), b_name.view()),
            },
        };
    }

    pub fn isDefault(self: ReasoningEffort) bool {
        return self == .auto;
    }
};

pub const ToolPermissionDenialReason = enum {
    user_denied,
    auto_denied,
    review_caution,
    review_evidence_incomplete,
    review_unavailable,
    policy_denied,
    permission_required,
};

pub const ToolPermissionDecision = enum {
    once,
    always,
    deny,
    policy_denied,
    permission_required,

    pub fn isDenied(self: ToolPermissionDecision) bool {
        return switch (self) {
            .deny, .policy_denied, .permission_required => true,
            .once, .always => false,
        };
    }

    pub fn denialReason(self: ToolPermissionDecision) ?ToolPermissionDenialReason {
        return switch (self) {
            .deny => .user_denied,
            .policy_denied => .policy_denied,
            .permission_required => .permission_required,
            .once, .always => null,
        };
    }
};

pub const PermissionGrant = struct {
    tool_name: []u8,
    target_path: []u8,
};

pub const PermissionAction = enum {
    allow,
    ask,
    deny,
};

pub const PermissionRule = struct {
    permission: []u8,
    pattern: []u8,
    action: PermissionAction,
};

pub const PermissionRuleSet = struct {
    rules: []PermissionRule = &.{},

    pub fn deinit(self: *PermissionRuleSet, alloc: std.mem.Allocator) void {
        freePermissionRuleSlice(alloc, self.rules);
        self.* = .{};
    }
};

pub const ToolActivityKind = enum {
    read,
    list,
    write,
    edit,
    open,
    visual,
    command,
    subagent,
    ask,
    desktop,
};

pub const QuestionOption = struct {
    label: []const u8,
    description: ?[]const u8 = null,
};

pub const QuestionBatchEntry = struct {
    question: []const u8,
    options: []const QuestionOption,
    /// Submission prompts return JSON {"value": string} or {"option": index},
    /// keeping typed text distinct from action labels such as Decline.
    submission: enum { none, input, choice } = .none,
    /// Freeform input is secret: rendered as bullets and wiped on release.
    masked: bool = false,
};

/// One persisted answer from an interactive question batch. The strings are
/// borrowed from the short-lived arena that decodes the completed tool result.
pub const QuestionAnswer = struct {
    question: []const u8,
    answer: []const u8,
};

pub const ResolveMode = enum {
    existing,
    create,
};

pub fn freeHistoryTurn(alloc: std.mem.Allocator, turn: HistoryTurn) void {
    switch (turn) {
        .compacted_summary => |entry| {
            mem_utils.free(alloc, entry.summary);
            freeCompletedToolNames(alloc, entry.root_user_messages);
            freePermissionFeedback(alloc, entry.permission_feedback);
            freeImageAttachmentSlice(alloc, entry.frames);
            if (entry.snapcompact_archive) |archive| freeSnapcompactArchive(alloc, archive);
        },
        .assistant => |entry| {
            freeUserTurn(alloc, entry.user);
            mem_utils.free(alloc, entry.assistant);
            if (entry.provider_replay) |replay| freeProviderReplay(alloc, replay);
            freeExecutionMemory(alloc, entry.execution);
        },
        .interrupted => |entry| {
            freeUserTurn(alloc, entry.user);
            if (entry.assistant) |assistant| mem_utils.free(alloc, assistant);
            if (entry.tool_call) |tool_call| freeToolCall(alloc, tool_call);
            freeCompletedToolNames(alloc, entry.completed_tool_names);
            freeExecutionMemory(alloc, entry.execution);
            if (entry.cancelled_command) |presentation| {
                freeCancelledCommandPresentation(alloc, presentation);
            }
        },
    }
}

pub fn freeHistoryTurnSlice(alloc: std.mem.Allocator, turns: []HistoryTurn) void {
    for (turns) |turn| {
        freeHistoryTurn(alloc, turn);
    }
    mem_utils.free(alloc, turns);
}

pub fn freeFinishedPrompt(alloc: std.mem.Allocator, finished: FinishedPrompt) void {
    freeHistoryTurn(alloc, finished.turn);
    if (finished.presentation_text) |text| mem_utils.free(alloc, text);
    if (finished.snapshot_file_ownership) |ownership| ownership.release();
}

pub fn dupeHistoryTurn(alloc: std.mem.Allocator, turn: HistoryTurn) !HistoryTurn {
    return switch (turn) {
        .compacted_summary => |entry| blk: {
            const summary = try mem_utils.dupe(alloc, entry.summary);
            errdefer mem_utils.free(alloc, summary);
            const root_user_messages = try dupeCompletedToolNames(
                alloc,
                entry.root_user_messages,
            );
            errdefer freeCompletedToolNames(alloc, root_user_messages);
            const permission_feedback = try dupePermissionFeedback(
                alloc,
                entry.permission_feedback,
            );
            errdefer freePermissionFeedback(alloc, permission_feedback);
            const frames = try dupeImageAttachmentSlice(alloc, entry.frames);
            errdefer freeImageAttachmentSlice(alloc, frames);
            const archive = if (entry.snapcompact_archive) |value| try dupeSnapcompactArchive(alloc, value) else null;
            break :blk .{ .compacted_summary = .{
                .summary = summary,
                .removed_turn_count = entry.removed_turn_count,
                .compaction_count = entry.compaction_count,
                .root_user_messages = root_user_messages,
                .root_user_messages_complete = entry.root_user_messages_complete,
                .permission_feedback = permission_feedback,
                .permission_feedback_complete = entry.permission_feedback_complete,
                .frames = frames,
                .snapcompact_archive = archive,
                .retained_turn_count = entry.retained_turn_count,
                .retained_active_tool_steps = entry.retained_active_tool_steps,
            } };
        },
        .assistant => |entry| blk: {
            const user = try dupeUserTurn(alloc, entry.user);
            errdefer freeUserTurn(alloc, user);

            const assistant = try mem_utils.dupe(alloc, entry.assistant);
            errdefer mem_utils.free(alloc, assistant);

            const execution = try dupeExecutionMemory(alloc, entry.execution);
            errdefer freeExecutionMemory(alloc, execution);
            const replay = if (entry.provider_replay) |value| try dupeProviderReplay(alloc, value) else null;
            break :blk .{ .assistant = .{
                .user = user,
                .assistant = assistant,
                .assistant_created_at_ms = entry.assistant_created_at_ms,
                .execution = execution,
                .provider_replay = replay,
            } };
        },
        .interrupted => |entry| blk: {
            const user = try dupeUserTurn(alloc, entry.user);
            errdefer freeUserTurn(alloc, user);

            const assistant = if (entry.assistant) |text| try mem_utils.dupe(alloc, text) else null;
            errdefer if (assistant) |text| mem_utils.free(alloc, text);

            const tool_call = if (entry.tool_call) |call| try dupeToolCall(alloc, call) else null;
            errdefer if (tool_call) |call| freeToolCall(alloc, call);

            const completed_tool_names = try dupeCompletedToolNames(alloc, entry.completed_tool_names);
            errdefer freeCompletedToolNames(alloc, completed_tool_names);

            const cancelled_command = if (entry.cancelled_command) |presentation|
                try dupeCancelledCommandPresentation(alloc, presentation)
            else
                null;
            errdefer if (cancelled_command) |presentation| {
                freeCancelledCommandPresentation(alloc, presentation);
            };

            const execution = try dupeExecutionMemory(alloc, entry.execution);

            break :blk .{ .interrupted = .{
                .user = user,
                .assistant = assistant,
                .assistant_created_at_ms = entry.assistant_created_at_ms,
                .tool_call = tool_call,
                .completed_tool_names = completed_tool_names,
                .execution = execution,
                .cancelled_command = cancelled_command,
                .terminal_reason = entry.terminal_reason,
                .cancellation_origin = entry.cancellation_origin,
            } };
        },
    };
}

pub fn dupeCancelledCommandPresentation(
    alloc: std.mem.Allocator,
    presentation: CancelledCommandPresentation,
) !CancelledCommandPresentation {
    const output_replay = if (presentation.output_replay) |replay|
        try dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    return .{
        .output_replay = output_replay,
        .command_artifact_handle = if (presentation.command_artifact_handle) |handle|
            try mem_utils.dupe(alloc, handle)
        else
            null,
    };
}

pub fn freeCancelledCommandPresentation(
    alloc: std.mem.Allocator,
    presentation: CancelledCommandPresentation,
) void {
    if (presentation.output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    if (presentation.command_artifact_handle) |handle| mem_utils.free(alloc, @constCast(handle));
}

pub fn dupeFinishedPrompt(alloc: std.mem.Allocator, finished: FinishedPrompt) !FinishedPrompt {
    const turn = try dupeHistoryTurn(alloc, finished.turn);
    errdefer freeHistoryTurn(alloc, turn);
    const presentation_text = if (finished.presentation_text) |text| try mem_utils.dupe(alloc, text) else null;
    if (finished.snapshot_file_ownership) |ownership| ownership.retain();
    return .{
        .turn = turn,
        .presentation_text = presentation_text,
        .summary = finished.summary,
        .terminal_projection = finished.terminal_projection,
        .terminal_outcome = finished.terminal_outcome,
        .snapshot_file_ownership = finished.snapshot_file_ownership,
        .root_delivery = finished.root_delivery,
    };
}

pub fn dupeCompletedToolNames(alloc: std.mem.Allocator, items: []const []u8) ![][]u8 {
    if (items.len == 0) return &.{};

    const copy = try alloc.alloc([]u8, items.len);
    errdefer mem_utils.free(alloc, copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            mem_utils.free(alloc, copy[i]);
        }
    }

    for (items, 0..) |item, i| {
        copy[i] = try mem_utils.dupe(alloc, item);
        copied += 1;
    }
    return copy;
}

pub fn freeCompletedToolNames(alloc: std.mem.Allocator, items: [][]u8) void {
    for (items) |item| mem_utils.free(alloc, item);
    mem_utils.free(alloc, items);
}

pub fn dupeExecutionMemory(alloc: std.mem.Allocator, memory: ExecutionMemory) !ExecutionMemory {
    const tool_steps = try dupeToolExecutionSteps(alloc, memory.tool_steps);
    errdefer freeToolExecutionSteps(alloc, tool_steps);
    const files = try dupeFileEvidenceSlice(alloc, memory.files);
    errdefer freeFileEvidenceSlice(alloc, files);
    const steering = try dupePersistedSteering(alloc, memory.steering);
    errdefer freePersistedSteering(alloc, steering);
    const cot_reviews = try dupePersistedCotReviews(alloc, memory.cot_reviews);
    errdefer freePersistedCotReviews(alloc, cot_reviews);
    const checklist = if (memory.checklist) |value| try dupeTurnChecklist(alloc, value) else null;
    errdefer if (checklist) |value| freeTurnChecklist(alloc, value);
    const provider_error = if (memory.provider_error) |message| try message.clone(alloc) else null;
    errdefer if (provider_error) |message| message.deinit(alloc);
    const pins = if (memory.conversation_pins) |value| try value.dupe(alloc) else null;
    return .{
        .tool_steps = tool_steps,
        .files = files,
        .steering = steering,
        .cot_reviews = cot_reviews,
        .turn_summary = memory.turn_summary,
        .provider_error = provider_error,
        .checklist = checklist,
        .conversation_pins = pins,
    };
}

pub fn freeExecutionMemory(alloc: std.mem.Allocator, memory: ExecutionMemory) void {
    freeToolExecutionSteps(alloc, memory.tool_steps);
    freeFileEvidenceSlice(alloc, memory.files);
    freePersistedSteering(alloc, memory.steering);
    freePersistedCotReviews(alloc, memory.cot_reviews);
    if (memory.provider_error) |message| message.deinit(alloc);
    if (memory.checklist) |checklist| freeTurnChecklist(alloc, checklist);
    if (memory.conversation_pins) |pins| pins.deinit(alloc);
}

pub fn dupePersistedSteering(
    alloc: std.mem.Allocator,
    steering: []const PersistedSteering,
) ![]PersistedSteering {
    if (steering.len == 0) return &.{};
    const copy = try alloc.alloc(PersistedSteering, steering.len);
    errdefer mem_utils.free(alloc, copy);
    var copied: usize = 0;
    errdefer for (copy[0..copied]) |item| freePersistedSteeringItem(alloc, item);
    for (steering, copy) |item, *dest| {
        const text = try mem_utils.dupe(alloc, item.text);
        errdefer mem_utils.free(alloc, text);
        const presentation_id = if (item.presentation_id) |value| try mem_utils.dupe(alloc, value) else null;
        errdefer if (presentation_id) |value| mem_utils.free(alloc, value);
        const assistant_prefix = if (item.assistant_prefix) |prefix|
            try mem_utils.dupe(alloc, prefix)
        else
            null;
        errdefer if (assistant_prefix) |prefix| mem_utils.free(alloc, prefix);
        const notice = if (item.host_reminder_notice) |text_value| try mem_utils.dupe(alloc, text_value) else null;
        errdefer if (notice) |text_value| mem_utils.free(alloc, text_value);
        const host_reminder: ?HostReminderMeta = if (item.host_reminder) |meta|
            .{ .kind = meta.kind, .id = try mem_utils.dupe(alloc, meta.id) }
        else
            null;
        dest.* = .{
            .text = text,
            .presentation_id = presentation_id,
            .created_at_ms = item.created_at_ms,
            .assistant_prefix = assistant_prefix,
            .assistant_prefix_created_at_ms = item.assistant_prefix_created_at_ms,
            .after_tool_step_count = item.after_tool_step_count,
            .delivery = item.delivery,
            .root_user_authority = item.root_user_authority,
            .host_reminder = host_reminder,
            .host_reminder_notice = notice,
        };
        copied += 1;
    }
    return copy;
}

/// Frees one owned steering entry's payloads (not the slice).
pub fn freePersistedSteeringItem(alloc: std.mem.Allocator, item: PersistedSteering) void {
    mem_utils.free(alloc, item.text);
    if (item.presentation_id) |value| mem_utils.free(alloc, value);
    if (item.assistant_prefix) |prefix| mem_utils.free(alloc, prefix);
    if (item.host_reminder) |meta| mem_utils.free(alloc, meta.id);
    if (item.host_reminder_notice) |notice| mem_utils.free(alloc, notice);
}

pub fn freePersistedSteering(alloc: std.mem.Allocator, steering: []PersistedSteering) void {
    for (steering) |item| freePersistedSteeringItem(alloc, item);
    mem_utils.free(alloc, steering);
}

pub fn dupeToolExecutionSteps(alloc: std.mem.Allocator, steps: []const ToolExecutionStep) ![]ToolExecutionStep {
    if (steps.len == 0) return &.{};

    const copy = try alloc.alloc(ToolExecutionStep, steps.len);
    errdefer mem_utils.free(alloc, copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freeToolExecutionStep(alloc, copy[i]);
    }

    for (steps, 0..) |step, i| {
        copy[i] = try dupeToolExecutionStep(alloc, step);
        copied += 1;
    }
    return copy;
}

pub fn freeToolExecutionSteps(alloc: std.mem.Allocator, steps: []ToolExecutionStep) void {
    for (steps) |step| freeToolExecutionStep(alloc, step);
    mem_utils.free(alloc, steps);
}

fn dupeToolExecutionStep(alloc: std.mem.Allocator, step: ToolExecutionStep) !ToolExecutionStep {
    const assistant = if (step.assistant) |text| try mem_utils.dupe(alloc, text) else null;
    errdefer if (assistant) |text| mem_utils.free(alloc, text);
    const tool_calls = try dupeToolCallSlice(alloc, step.tool_calls);
    errdefer freeToolCallSlice(alloc, tool_calls);
    const tool_results = try dupePersistedToolResults(alloc, step.tool_results);
    errdefer freePersistedToolResults(alloc, tool_results);
    const replay = if (step.provider_replay) |value| try dupeProviderReplay(alloc, value) else null;

    return .{
        .assistant = assistant,
        .created_at_ms = step.created_at_ms,
        .assistant_created_at_ms = step.assistant_created_at_ms,
        .provider_replay = replay,
        .tool_calls = tool_calls,
        .tool_results = tool_results,
    };
}

fn freeToolExecutionStep(alloc: std.mem.Allocator, step: ToolExecutionStep) void {
    if (step.assistant) |assistant| mem_utils.free(alloc, assistant);
    if (step.provider_replay) |replay| freeProviderReplay(alloc, replay);
    freeToolCallSlice(alloc, step.tool_calls);
    freePersistedToolResults(alloc, step.tool_results);
}

pub fn dupeToolCallSlice(alloc: std.mem.Allocator, calls: []const ToolCall) ![]ToolCall {
    if (calls.len == 0) return &.{};

    const copy = try alloc.alloc(ToolCall, calls.len);
    errdefer mem_utils.free(alloc, copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freeToolCall(alloc, copy[i]);
    }

    for (calls, 0..) |call, i| {
        copy[i] = try dupeToolCall(alloc, call);
        copied += 1;
    }
    return copy;
}

pub fn freeToolCallSlice(alloc: std.mem.Allocator, calls: []ToolCall) void {
    for (calls) |call| freeToolCall(alloc, call);
    mem_utils.free(alloc, calls);
}

pub fn dupePersistedToolResults(alloc: std.mem.Allocator, results: []const PersistedToolResult) ![]PersistedToolResult {
    if (results.len == 0) return &.{};

    const copy = try alloc.alloc(PersistedToolResult, results.len);
    errdefer mem_utils.free(alloc, copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freePersistedToolResult(alloc, copy[i]);
    }

    for (results, 0..) |result, i| {
        copy[i] = try dupePersistedToolResult(alloc, result);
        copied += 1;
    }
    return copy;
}

pub fn freePersistedToolResults(alloc: std.mem.Allocator, results: []PersistedToolResult) void {
    for (results) |result| freePersistedToolResult(alloc, result);
    mem_utils.free(alloc, results);
}

pub fn dupeCommittedFilePresentation(
    alloc: std.mem.Allocator,
    presentation: CommittedFilePresentation,
) !CommittedFilePresentation {
    const path = try mem_utils.dupe(alloc, presentation.path);
    errdefer mem_utils.free(alloc, path);
    const lines = try alloc.alloc(CommittedFilePresentationLine, presentation.lines.len);
    errdefer mem_utils.free(alloc, lines);
    var copied_lines: usize = 0;
    errdefer {
        for (lines[0..copied_lines]) |line| mem_utils.free(alloc, @constCast(line.text));
    }
    for (presentation.lines, 0..) |line, index| {
        lines[index] = .{
            .kind = line.kind,
            .old_line = line.old_line,
            .new_line = line.new_line,
            .text = try mem_utils.dupe(alloc, line.text),
        };
        copied_lines += 1;
    }
    const previous_content = if (presentation.previous_content) |content|
        try mem_utils.dupe(alloc, content)
    else
        null;
    errdefer if (previous_content) |content| mem_utils.free(alloc, content);
    const after_content = if (presentation.after_content) |content|
        try mem_utils.dupe(alloc, content)
    else
        null;
    errdefer if (after_content) |content| mem_utils.free(alloc, content);
    const lifecycle_id: ?ToolLifecycleId = if (presentation.lifecycle_id) |id| .{
        .turn_id = id.turn_id,
        .call_id = try mem_utils.dupe(alloc, id.call_id),
    } else null;
    errdefer if (lifecycle_id) |id| mem_utils.free(alloc, @constCast(id.call_id));
    const content_handle = if (presentation.content_handle) |handle|
        try mem_utils.dupe(alloc, handle)
    else
        null;
    errdefer if (content_handle) |handle| mem_utils.free(alloc, handle);
    return .{
        .path = path,
        .kind = presentation.kind,
        .lines = lines,
        .additions = presentation.additions,
        .deletions = presentation.deletions,
        .truncated = presentation.truncated,
        .previous_content = previous_content,
        .after_content = after_content,
        .lifecycle_id = lifecycle_id,
        .content_handle = content_handle,
    };
}

pub fn freeCommittedFilePresentation(
    alloc: std.mem.Allocator,
    presentation: CommittedFilePresentation,
) void {
    mem_utils.free(alloc, @constCast(presentation.path));
    for (presentation.lines) |line| mem_utils.free(alloc, @constCast(line.text));
    mem_utils.free(alloc, @constCast(presentation.lines));
    if (presentation.previous_content) |content| mem_utils.free(alloc, @constCast(content));
    if (presentation.after_content) |content| mem_utils.free(alloc, @constCast(content));
    if (presentation.lifecycle_id) |id| mem_utils.free(alloc, @constCast(id.call_id));
    if (presentation.content_handle) |handle| mem_utils.free(alloc, @constCast(handle));
}

fn dupePersistedToolResult(alloc: std.mem.Allocator, result: PersistedToolResult) !PersistedToolResult {
    const tool_call_id = try mem_utils.dupe(alloc, result.tool_call_id);
    errdefer mem_utils.free(alloc, tool_call_id);
    const tool_name = try mem_utils.dupe(alloc, result.tool_name);
    errdefer mem_utils.free(alloc, tool_name);
    const output = try mem_utils.dupe(alloc, result.output);
    errdefer mem_utils.free(alloc, output);
    const output_handle = if (result.output_handle) |handle| try mem_utils.dupe(alloc, handle) else null;
    errdefer if (output_handle) |handle| mem_utils.free(alloc, handle);
    const preview = if (result.preview) |text| try mem_utils.dupe(alloc, text) else null;
    errdefer if (preview) |text| mem_utils.free(alloc, text);
    const permission_feedback = try dupePermissionFeedback(alloc, result.permission_feedback);
    errdefer freePermissionFeedback(alloc, permission_feedback);
    const committed_file_presentation = if (result.committed_file_presentation) |presentation|
        try dupeCommittedFilePresentation(alloc, presentation)
    else
        null;
    errdefer if (committed_file_presentation) |presentation| freeCommittedFilePresentation(alloc, presentation);
    const command_output_replay = if (result.command_output_replay) |replay|
        try dupeCommandOutputReplay(alloc, replay)
    else
        null;
    errdefer if (command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
    const tool_image_handle = if (result.tool_image_handle) |handle| try mem_utils.dupe(alloc, handle) else null;
    errdefer if (tool_image_handle) |handle| mem_utils.free(alloc, handle);
    const native = if (result.native) |value| try dupeNativeToolResult(alloc, value) else null;
    errdefer if (native) |value| freeNativeToolResult(alloc, value);
    const tool_images = try dupeToolImages(alloc, result.tool_images);
    return .{
        .tool_images = tool_images,
        .tool_image_handle = tool_image_handle,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .status = result.status,
        .output = output,
        .output_handle = output_handle,
        .preview = preview,
        .output_bytes = result.output_bytes,
        .stored_output_bytes = result.stored_output_bytes,
        .truncated = result.truncated,
        .provider_native = result.provider_native,
        .native = native,
        .review_feedback = result.review_feedback,
        .created_at_ms = result.created_at_ms,
        .permission_feedback = permission_feedback,
        .committed_file_presentation = committed_file_presentation,
        .command_output_replay = command_output_replay,
        .command_process_presentation = result.command_process_presentation,
        .terminal_action_presentation = result.terminal_action_presentation,
    };
}

fn freePersistedToolResult(alloc: std.mem.Allocator, result: PersistedToolResult) void {
    if (result.native) |value| freeNativeToolResult(alloc, value);
    mem_utils.free(alloc, result.tool_call_id);
    mem_utils.free(alloc, result.tool_name);
    mem_utils.free(alloc, result.output);
    freeToolImages(alloc, result.tool_images);
    if (result.tool_image_handle) |handle| mem_utils.free(alloc, handle);
    if (result.output_handle) |handle| mem_utils.free(alloc, handle);
    if (result.preview) |preview| mem_utils.free(alloc, preview);
    freePermissionFeedback(alloc, result.permission_feedback);
    if (result.committed_file_presentation) |presentation| {
        freeCommittedFilePresentation(alloc, presentation);
    }
    if (result.command_output_replay) |replay| freeCommandOutputReplay(alloc, replay);
}

pub fn dupeCommandOutputReplay(
    alloc: std.mem.Allocator,
    replay: CommandOutputReplay,
) !CommandOutputReplay {
    return switch (replay) {
        .available => |descriptor| .{ .available = .{
            .handle = try mem_utils.dupe(alloc, descriptor.handle),
            .framed_bytes = descriptor.framed_bytes,
        } },
        .unavailable => .unavailable,
    };
}

pub fn freeCommandOutputReplay(
    alloc: std.mem.Allocator,
    replay: CommandOutputReplay,
) void {
    switch (replay) {
        .available => |descriptor| mem_utils.free(alloc, @constCast(descriptor.handle)),
        .unavailable => {},
    }
}

pub fn dupePermissionFeedback(
    alloc: std.mem.Allocator,
    feedback: []const []const u8,
) ![][]u8 {
    if (feedback.len == 0) return &.{};

    const copy = try alloc.alloc([]u8, feedback.len);
    errdefer mem_utils.free(alloc, copy);

    var copied: usize = 0;
    errdefer {
        for (copy[0..copied]) |text| mem_utils.free(alloc, text);
    }
    for (feedback, 0..) |text, i| {
        copy[i] = try mem_utils.dupe(alloc, text);
        copied += 1;
    }
    return copy;
}

pub fn freePermissionFeedback(alloc: std.mem.Allocator, feedback: [][]u8) void {
    for (feedback) |text| mem_utils.free(alloc, text);
    mem_utils.free(alloc, feedback);
}

pub fn dupeFileEvidenceSlice(alloc: std.mem.Allocator, files: []const FileEvidence) ![]FileEvidence {
    if (files.len == 0) return &.{};

    const copy = try alloc.alloc(FileEvidence, files.len);
    errdefer mem_utils.free(alloc, copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) freeFileEvidence(alloc, copy[i]);
    }

    for (files, 0..) |file, i| {
        copy[i] = try dupeFileEvidence(alloc, file);
        copied += 1;
    }
    return copy;
}

pub fn freeFileEvidenceSlice(alloc: std.mem.Allocator, files: []FileEvidence) void {
    for (files) |file| freeFileEvidence(alloc, file);
    mem_utils.free(alloc, files);
}

fn dupeFileEvidence(alloc: std.mem.Allocator, file: FileEvidence) !FileEvidence {
    const path = try mem_utils.dupe(alloc, file.path);
    errdefer mem_utils.free(alloc, path);
    const new_path = if (file.new_path) |value| try mem_utils.dupe(alloc, value) else null;
    errdefer if (new_path) |value| mem_utils.free(alloc, value);
    const tool_call_id = try mem_utils.dupe(alloc, file.tool_call_id);
    errdefer mem_utils.free(alloc, tool_call_id);
    const tool_name = try mem_utils.dupe(alloc, file.tool_name);
    return .{
        .path = path,
        .new_path = new_path,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .action = file.action,
        .status = file.status,
        .model_view_covers_full_file = file.model_view_covers_full_file,
        .stale = file.stale,
    };
}

/// Frees one entry's owned strings, not its containing slice.
pub fn freeFileEvidence(alloc: std.mem.Allocator, file: FileEvidence) void {
    mem_utils.free(alloc, file.path);
    if (file.new_path) |new_path| mem_utils.free(alloc, new_path);
    mem_utils.free(alloc, file.tool_call_id);
    mem_utils.free(alloc, file.tool_name);
}

pub fn dupeNativeToolResult(alloc: std.mem.Allocator, native: NativeToolResult) !NativeToolResult {
    return .{
        .kind = native.kind,
        .acknowledged_safety_checks_json = if (native.acknowledged_safety_checks_json) |json| try mem_utils.dupe(alloc, json) else null,
    };
}

pub fn freeNativeToolResult(alloc: std.mem.Allocator, native: NativeToolResult) void {
    if (native.acknowledged_safety_checks_json) |json| mem_utils.free(alloc, json);
}

pub fn dupeToolCall(alloc: std.mem.Allocator, call: ToolCall) !ToolCall {
    const id = try mem_utils.dupe(alloc, call.id);
    errdefer mem_utils.free(alloc, id);
    const name = try mem_utils.dupe(alloc, call.name);
    errdefer mem_utils.free(alloc, name);
    const arguments_json = try mem_utils.dupe(alloc, call.arguments_json);
    errdefer mem_utils.free(alloc, arguments_json);
    const provisional_id = if (call.provisional_id) |value| try mem_utils.dupe(alloc, value) else null;
    errdefer if (provisional_id) |value| mem_utils.free(alloc, value);
    const provider_result = if (call.provider_result) |result| try mem_utils.dupe(alloc, result) else null;
    errdefer if (provider_result) |result| mem_utils.free(alloc, result);
    const native: ?NativeToolCall = if (call.native) |value| .{ .kind = value.kind, .raw_json = try mem_utils.dupe(alloc, value.raw_json) } else null;
    return .{
        .id = id,
        .name = name,
        .arguments_json = arguments_json,
        .argument_integrity = call.argument_integrity,
        .argument_diagnostic = call.argument_diagnostic,
        .provisional_id = provisional_id,
        .provider_result = provider_result,
        .native = native,
        .final_identity = call.final_identity,
        .provenance = call.provenance,
        .code_origin = call.code_origin,
    };
}

pub fn freeToolCall(alloc: std.mem.Allocator, call: ToolCall) void {
    mem_utils.free(alloc, call.id);
    mem_utils.free(alloc, call.name);
    mem_utils.free(alloc, call.arguments_json);
    if (call.provisional_id) |provisional_id| mem_utils.free(alloc, provisional_id);
    if (call.provider_result) |provider_result| mem_utils.free(alloc, provider_result);
    if (call.native) |native| mem_utils.free(alloc, native.raw_json);
}

test "dupeToolCall drops action scoped skill bindings" {
    const skill: skill_contract.PreparedSkill = .{ .skill = .{ .name = "workflow", .description = "", .path = "/skills/workflow", .source = .global_reirin } };
    const source: ToolCall = .{ .id = "skill", .name = "skill", .arguments_json = "{\"location\":\"/skills/workflow\"}", .resolved_skill = &skill };
    const copy = try dupeToolCall(std.testing.allocator, source);
    defer freeToolCall(std.testing.allocator, copy);
    try std.testing.expect(copy.resolved_skill == null);
    try std.testing.expectEqualStrings(source.arguments_json, copy.arguments_json);
}

test "native tool call metadata owns exact provider payload bytes" {
    const alloc = std.testing.allocator;
    const raw_json = try alloc.dupe(u8, "{ \"type\": \"computer_call\", \"call_id\": \"call:1\", \"actions\": [] }");
    const copy = try dupeToolCall(alloc, .{ .id = "call:1", .name = "computer", .arguments_json = "{}", .native = .{ .kind = .openai_computer, .raw_json = raw_json } });
    defer freeToolCall(alloc, copy);
    alloc.free(raw_json);
    try std.testing.expectEqual(NativeComputerKind.openai_computer, copy.native.?.kind);
    try std.testing.expectEqualStrings("{ \"type\": \"computer_call\", \"call_id\": \"call:1\", \"actions\": [] }", copy.native.?.raw_json);
    try std.testing.expectEqual(ToolExecutionProvenance.reirin_local, copy.provenance);
}

test "native tool call metadata frees partial copies on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(alloc: std.mem.Allocator) !void {
            const copy = try dupeToolCall(alloc, .{ .id = "call:1", .name = "computer", .arguments_json = "{}", .native = .{ .kind = .openai_computer, .raw_json = "{\"call_id\":\"call:1\"}" } });
            freeToolCall(alloc, copy);
        }
    }.check, .{});
}

test "tool argument classification distinguishes syntax object shape and allocation failures" {
    const cases = [_]struct { input: []const u8, expected: ToolArgumentIntegrity }{
        .{ .input = "{}", .expected = .valid },
        .{ .input = " \n{\"nested\":[1,null,{}]}\t", .expected = .valid },
        .{ .input = "  {\"first\":1,\"second\":1e+02} \n", .expected = .valid },
        .{ .input = "[]", .expected = .non_object_json },
        .{ .input = "[1,{\"nested\":true}]", .expected = .non_object_json },
        .{ .input = "42", .expected = .non_object_json },
        .{ .input = "null", .expected = .non_object_json },
        .{ .input = "true", .expected = .non_object_json },
        .{ .input = "\"text\"", .expected = .non_object_json },
        .{ .input = "", .expected = .malformed_json },
        .{ .input = "{]", .expected = .malformed_json },
        .{ .input = "{} trailing", .expected = .malformed_json },
        .{ .input = "{\"a\":1,\"a\":2}", .expected = .malformed_json },
        .{ .input = "{\"depth\":1,\"depth\":2}", .expected = .malformed_json },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, try ToolArgumentIntegrity.classifyFunctionInput(std.testing.allocator, case.input));
        const serialized_expected: ToolArgumentIntegrity = if (case.expected == .non_object_json) .valid else case.expected;
        try std.testing.expectEqual(serialized_expected, try ToolArgumentIntegrity.classifySerialized(std.testing.allocator, case.input));
    }
    var function_failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, ToolArgumentIntegrity.classifyFunctionInput(function_failing.allocator(), "{\"path\":\"file\"}"));
    var serialized_failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, ToolArgumentIntegrity.classifySerialized(serialized_failing.allocator(), "{\"path\":\"src/main.zig\"}"));
}

test "tool argument diagnostic locates truncated, syntax, and rejected input" {
    const alloc = std.testing.allocator;
    const cut = "{\"request\":{\"action\":\"run\",\"task\":\"Investigate the \\\"slow exit\\\" path and report";
    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .truncated, .input_bytes = cut.len, .error_offset = cut.len },
        try ToolArgumentDiagnostic.diagnose(alloc, cut),
    );

    const unescaped = "{\"task\":\"say \"hi\" now\"}";
    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .syntax_error, .input_bytes = unescaped.len, .error_offset = std.mem.find(u8, unescaped, "hi").? },
        try ToolArgumentDiagnostic.diagnose(alloc, unescaped),
    );

    const trailing = "{\"path\":\"a\",}";
    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .syntax_error, .input_bytes = trailing.len, .error_offset = trailing.len - 1 },
        try ToolArgumentDiagnostic.diagnose(alloc, trailing),
    );

    const repeated = "{\"path\":\"a\",\"path\":\"b\"}";
    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .rejected_value, .input_bytes = repeated.len, .error_offset = null },
        try ToolArgumentDiagnostic.diagnose(alloc, repeated),
    );

    try std.testing.expectEqual(
        ToolArgumentDiagnostic{ .failure = .truncated, .input_bytes = 0, .error_offset = 0 },
        try ToolArgumentDiagnostic.diagnose(alloc, ""),
    );

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, ToolArgumentDiagnostic.diagnose(failing.allocator(), "[" ** 4096));
}

fn fuzzToolArgumentDiagnostic(_: void, smith: *std.testing.Smith) anyerror!void {
    var input_buffer: [1024]u8 = undefined;
    const input_len: usize = @intCast(smith.slice(&input_buffer));
    const input = input_buffer[0..input_len];
    if (try ToolArgumentIntegrity.classifyFunctionInput(std.testing.allocator, input) != .malformed_json) return;
    const diagnostic = try ToolArgumentDiagnostic.diagnose(std.testing.allocator, input);
    try std.testing.expectEqual(input.len, diagnostic.input_bytes);
    if (diagnostic.error_offset) |offset| try std.testing.expect(offset <= input.len);
    try std.testing.expectEqual(diagnostic.failure == .rejected_value, diagnostic.error_offset == null);
}

test "fuzz tool argument diagnostic" {
    try std.testing.fuzz({}, fuzzToolArgumentDiagnostic, .{
        .corpus = &.{
            "{\"request\":{\"task\":\"cut",
            "{\"a\":1,}",
            "{\"a\":1,\"a\":2}",
            "{\"t\":\"\xc3\xa9\xe2\x82",
            "\xff\x00{",
        },
    });
}

pub fn freeUserTurn(alloc: std.mem.Allocator, user: UserTurn) void {
    mem_utils.free(alloc, user.text);
    freeImageAttachmentSlice(alloc, user.images);
    freeKeys(alloc, user.skills);
    if (user.presentation_id) |id| mem_utils.free(alloc, id);
    if (user.work_id) |work_id| mem_utils.free(alloc, work_id);
    if (user.runtime_context) |context| mem_utils.free(alloc, context);
    if (user.correction) |correction| freePromptCorrection(alloc, correction);
}

pub fn dupeUserTurn(alloc: std.mem.Allocator, user: UserTurn) !UserTurn {
    const text = try mem_utils.dupe(alloc, user.text);
    errdefer mem_utils.free(alloc, text);

    const images = try dupeImageAttachmentSlice(alloc, user.images);
    errdefer freeImageAttachmentSlice(alloc, images);

    const skills = try dupeKeys(alloc, user.skills);
    errdefer freeKeys(alloc, skills);

    const presentation_id = if (user.presentation_id) |id| try mem_utils.dupe(alloc, id) else null;
    errdefer if (presentation_id) |id| mem_utils.free(alloc, id);

    const work_id = if (user.work_id) |value| try mem_utils.dupe(alloc, value) else null;
    errdefer if (work_id) |value| mem_utils.free(alloc, value);

    const runtime_context = if (user.runtime_context) |value| try mem_utils.dupe(alloc, value) else null;
    errdefer if (runtime_context) |value| mem_utils.free(alloc, value);

    const correction = if (user.correction) |value| try dupePromptCorrection(alloc, value) else null;

    return .{
        .text = text,
        .images = images,
        .skills = skills,
        .presentation_id = presentation_id,
        .root_turn_id = user.root_turn_id,
        .continuation = user.continuation,
        .host_continuation = user.host_continuation,
        .work_id = work_id,
        .runtime_context = runtime_context,
        .correction = correction,
    };
}

test "user turn skill metadata clones independently and cleans up allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(alloc: std.mem.Allocator) !void {
            var first = "review".*;
            var second = "zig".*;
            var names = [_][]const u8{ &first, &second };
            var presentation_id = "queued:1".*;
            const copy = try dupeUserTurn(alloc, .{
                .text = @constCast("no skill references"),
                .skills = &names,
                .presentation_id = &presentation_id,
                .root_turn_id = 42,
            });
            defer freeUserTurn(alloc, copy);
            try std.testing.expect(copy.skills.ptr != names[0..].ptr);
            try std.testing.expect(copy.skills[0].ptr != first[0..].ptr);
            try std.testing.expect(copy.skills[1].ptr != second[0..].ptr);
            first[0] = 'X';
            second[0] = 'X';
            names[0] = "replaced";
            presentation_id[0] = 'X';
            try std.testing.expectEqual(@as(usize, 2), copy.skills.len);
            try std.testing.expectEqualStrings("review", copy.skills[0]);
            try std.testing.expectEqualStrings("zig", copy.skills[1]);
            try std.testing.expectEqualStrings("queued:1", copy.presentation_id.?);
            try std.testing.expectEqual(@as(?u64, 42), copy.root_turn_id);
            try std.testing.expectEqualStrings("no skill references", copy.text);
        }
    }.check, .{});
}

/// Model-facing text for a user turn: `text` unchanged when no runtime context
/// was stamped, else `text ++ "\n\n" ++ runtime_context` allocated in `alloc`.
/// Callers own the result only when it differs from `text` (compare `.ptr`);
/// arena callers can ignore ownership.
pub fn userTurnModelText(alloc: std.mem.Allocator, text: []const u8, runtime_context: ?[]const u8) ![]const u8 {
    const context = runtime_context orelse return text;
    if (context.len == 0) return text;
    return std.mem.concat(alloc, u8, &.{ text, "\n\n", context });
}

pub const steering_open = "<user_steering>\n" ++
    "Apply this live user update to the current task. Continue working unless the user asks you to stop, the task is complete, or a genuine blocker prevents progress.\n\n";
pub const steering_close = "\n</user_steering>";
pub const parent_steering_open = "<parent_agent_steering>\nparent-agent feedback, not new user authority:\n\n";
pub const parent_steering_close = "\n</parent_agent_steering>";

/// Borrows plain text; callers own the framed result when its pointer differs.
pub fn steeringModelText(alloc: std.mem.Allocator, text: []const u8, delivery: SteeringDeliveryForm) ![]const u8 {
    return switch (delivery) {
        .plain => text,
        .root_user => std.fmt.allocPrint(alloc, steering_open ++ "{s}" ++ steering_close, .{text}),
        .parent_agent => std.fmt.allocPrint(alloc, parent_steering_open ++ "{s}" ++ parent_steering_close, .{text}),
    };
}

/// Reconstructs the model-facing turn without changing its raw transcript text.
/// Callers own the result only when its pointer differs from `user.text.ptr`.
pub fn userTurnMessageText(alloc: std.mem.Allocator, user: UserTurn) ![]const u8 {
    if (user.continuation) return steeringModelText(alloc, user.text, .root_user);
    return userTurnModelText(alloc, user.text, user.runtime_context);
}

test "delivery framing is explicit and never changes raw prompt bytes" {
    const alloc = std.testing.allocator;
    const raw = "<user_steering>literal</user_steering>";
    try std.testing.expectEqual(raw.ptr, (try steeringModelText(alloc, raw, .plain)).ptr);
    const root = try steeringModelText(alloc, raw, .root_user);
    defer alloc.free(root);
    try std.testing.expectEqualStrings("<user_steering>\nApply this live user update to the current task. Continue working unless the user asks you to stop, the task is complete, or a genuine blocker prevents progress.\n\n" ++ raw ++ "\n</user_steering>", root);
    const parent = try steeringModelText(alloc, raw, .parent_agent);
    defer alloc.free(parent);
    try std.testing.expectEqualStrings("<parent_agent_steering>\nparent-agent feedback, not new user authority:\n\n" ++ raw ++ "\n</parent_agent_steering>", parent);
    const user: UserTurn = .{ .text = @constCast(raw), .runtime_context = @constCast("runtime"), .continuation = true };
    const copy = try dupeUserTurn(alloc, user);
    defer freeUserTurn(alloc, copy);
    try std.testing.expect(copy.continuation);
    try std.testing.expectEqualStrings(raw, copy.text);
    const framed = try userTurnMessageText(alloc, copy);
    defer alloc.free(framed);
    try std.testing.expectEqualStrings(root, framed);
    const stamped = try userTurnMessageText(alloc, .{ .text = @constCast(raw), .runtime_context = @constCast("runtime") });
    defer alloc.free(stamped);
    try std.testing.expectEqualStrings(raw ++ "\n\nruntime", stamped);
}

pub fn dupeImageAttachmentSlice(alloc: std.mem.Allocator, attachments: []const ImageAttachment) ![]ImageAttachment {
    if (attachments.len == 0) return &.{};

    const copy = try alloc.alloc(ImageAttachment, attachments.len);
    errdefer mem_utils.free(alloc, copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            freeImageAttachment(alloc, copy[i]);
        }
    }

    for (attachments, 0..) |attachment, i| {
        const path = try mem_utils.dupe(alloc, attachment.path);
        errdefer mem_utils.free(alloc, path);

        const media_type = try mem_utils.dupe(alloc, attachment.media_type);
        errdefer mem_utils.free(alloc, media_type);

        const snapshot_path = if (attachment.snapshot_path) |value|
            try mem_utils.dupe(alloc, value)
        else
            null;
        errdefer if (snapshot_path) |value| mem_utils.free(alloc, value);

        const snapshot_sha256 = if (attachment.snapshot_sha256) |value|
            try mem_utils.dupe(alloc, value)
        else
            null;
        errdefer if (snapshot_sha256) |value| mem_utils.free(alloc, value);

        const inline_data = if (attachment.inline_data) |value|
            try mem_utils.dupe(alloc, value)
        else
            null;
        copy[i] = .{
            .id = attachment.id,
            .path = path,
            .media_type = media_type,
            .snapshot_path = snapshot_path,
            .snapshot_sha256 = snapshot_sha256,
            .inline_data = inline_data,
        };
        copied += 1;
    }
    return copy;
}

/// Frees the owned fields in one attachment; caller owns any containing storage.
pub fn freeImageAttachment(alloc: std.mem.Allocator, attachment: ImageAttachment) void {
    mem_utils.free(alloc, attachment.path);
    mem_utils.free(alloc, attachment.media_type);
    if (attachment.snapshot_path) |path| mem_utils.free(alloc, path);
    if (attachment.snapshot_sha256) |sha256| mem_utils.free(alloc, sha256);
    if (attachment.inline_data) |data| mem_utils.free(alloc, data);
}

pub fn freeImageAttachmentSlice(alloc: std.mem.Allocator, attachments: []ImageAttachment) void {
    for (attachments) |attachment| freeImageAttachment(alloc, attachment);
    mem_utils.free(alloc, attachments);
}

pub fn dupePermissionGrantSlice(alloc: std.mem.Allocator, grants: []const PermissionGrant) ![]PermissionGrant {
    const copy = try alloc.alloc(PermissionGrant, grants.len);
    errdefer mem_utils.free(alloc, copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            mem_utils.free(alloc, copy[i].tool_name);
            mem_utils.free(alloc, copy[i].target_path);
        }
    }

    for (grants, 0..) |grant, i| {
        const tool_name = try mem_utils.dupe(alloc, grant.tool_name);
        errdefer mem_utils.free(alloc, tool_name);

        const target_path = try mem_utils.dupe(alloc, grant.target_path);
        copy[i] = .{
            .tool_name = tool_name,
            .target_path = target_path,
        };
        copied += 1;
    }

    return copy;
}

pub fn freePermissionGrantSlice(alloc: std.mem.Allocator, grants: []PermissionGrant) void {
    for (grants) |grant| {
        mem_utils.free(alloc, grant.tool_name);
        mem_utils.free(alloc, grant.target_path);
    }
    mem_utils.free(alloc, grants);
}

pub fn dupePermissionRuleSlice(alloc: std.mem.Allocator, rules: []const PermissionRule) ![]PermissionRule {
    if (rules.len == 0) return &.{};

    const copy = try alloc.alloc(PermissionRule, rules.len);
    errdefer mem_utils.free(alloc, copy);

    var copied: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < copied) : (i += 1) {
            mem_utils.free(alloc, copy[i].permission);
            mem_utils.free(alloc, copy[i].pattern);
        }
    }

    for (rules, 0..) |rule, i| {
        const permission = try mem_utils.dupe(alloc, rule.permission);
        errdefer mem_utils.free(alloc, permission);

        const pattern = try mem_utils.dupe(alloc, rule.pattern);
        copy[i] = .{
            .permission = permission,
            .pattern = pattern,
            .action = rule.action,
        };
        copied += 1;
    }

    return copy;
}

pub fn freePermissionRuleSlice(alloc: std.mem.Allocator, rules: []PermissionRule) void {
    for (rules) |rule| {
        mem_utils.free(alloc, rule.permission);
        mem_utils.free(alloc, rule.pattern);
    }
    mem_utils.free(alloc, rules);
}

pub fn dupePermissionRuleSet(alloc: std.mem.Allocator, rules: PermissionRuleSet) !PermissionRuleSet {
    return .{
        .rules = try dupePermissionRuleSlice(alloc, rules.rules),
    };
}

test "ConversationLanguage trims parsed tags and rejects empty or oversized input" {
    const parsed = try ConversationLanguage.fromSlice("  ja  ");
    try std.testing.expectEqualStrings("ja", parsed.view());
    const exact = try ConversationLanguage.fromSlice("a" ** ConversationLanguage.max_len);
    try std.testing.expectEqualStrings("a" ** ConversationLanguage.max_len, exact.view());
    try std.testing.expectError(error.InvalidConversationLanguage, ConversationLanguage.fromSlice("a" ** (ConversationLanguage.max_len + 1)));

    try std.testing.expectError(error.InvalidConversationLanguage, ConversationLanguage.fromSlice(""));
    try std.testing.expectError(error.InvalidConversationLanguage, ConversationLanguage.fromSlice(" \t\r\n "));
    try std.testing.expectError(error.InvalidConversationLanguage, ConversationLanguage.fromSlice("this-is-way-too-long-for-a-language-tag"));
}

test "ReasoningEffort preserves default aliases and opaque names" {
    const default_aliases = [_][]const u8{ "auto", "AUTO", "adaptive", "default" };
    for (default_aliases) |alias| {
        const parsed = ReasoningEffort.parseDisplayLabel(alias) orelse return error.ExpectedReasoningEffort;
        try std.testing.expectEqual(ReasoningEffort.auto, parsed);
        try std.testing.expectEqualStrings("auto", parsed.label());
        try std.testing.expectEqualStrings("default", parsed.displayLabel());
        try std.testing.expect(parsed.gatewayValue() == null);
    }

    const named_values = [_][]const u8{ "none", "low", "xhigh", "future-tier" };
    for (named_values) |raw| {
        const parsed = ReasoningEffort.parse(raw) orelse return error.ExpectedReasoningEffort;
        try std.testing.expectEqualStrings(raw, parsed.label());
        try std.testing.expectEqualStrings(raw, parsed.displayLabel());
        try std.testing.expectEqualStrings(raw, parsed.gatewayValue().?);
    }

    try std.testing.expect(ReasoningEffort.parse("") == null);
    try std.testing.expect(ReasoningEffort.parse("contains space") == null);
    try std.testing.expect(ReasoningEffort.parse("this-effort-name-is-deliberately-longer-than-the-supported-wire-boundary-of-sixty-four-bytes") == null);
}

test "HistoryTurn helpers duplicate and free owned turns" {
    const alloc = std.testing.allocator;

    const assistant_original: HistoryTurn = .{ .assistant = .{
        .user = .{ .text = try alloc.dupe(u8, "hello") },
        .assistant = try alloc.dupe(u8, "response"),
    } };
    const assistant_copy = try dupeHistoryTurn(alloc, assistant_original);
    try std.testing.expectEqualStrings("hello", assistant_copy.assistant.user.text);
    try std.testing.expectEqualStrings("response", assistant_copy.assistant.assistant);
    try std.testing.expect(assistant_copy.assistant.user.text.ptr != assistant_original.assistant.user.text.ptr);
    freeHistoryTurn(alloc, assistant_copy);
    freeHistoryTurn(alloc, assistant_original);

    var summary_root_messages = try alloc.alloc([]u8, 1);
    summary_root_messages[0] = try alloc.dupe(u8, "exact root request");
    var summary_feedback = try alloc.alloc([]u8, 1);
    summary_feedback[0] = try alloc.dupe(u8, "deny writes outside the workspace");
    const summary_original: HistoryTurn = .{ .compacted_summary = .{
        .summary = try alloc.dupe(u8, "summary"),
        .removed_turn_count = 3,
        .compaction_count = 2,
        .root_user_messages = summary_root_messages,
        .root_user_messages_complete = false,
        .permission_feedback = summary_feedback,
        .permission_feedback_complete = false,
    } };
    const summary_copy = try dupeHistoryTurn(alloc, summary_original);
    try std.testing.expectEqualStrings("summary", summary_copy.compacted_summary.summary);
    try std.testing.expectEqual(@as(usize, 3), summary_copy.compacted_summary.removed_turn_count);
    try std.testing.expect(!summary_copy.compacted_summary.root_user_messages_complete);
    try std.testing.expect(!summary_copy.compacted_summary.permission_feedback_complete);
    try std.testing.expectEqualStrings(
        "deny writes outside the workspace",
        summary_copy.compacted_summary.permission_feedback[0],
    );
    try std.testing.expect(
        summary_copy.compacted_summary.permission_feedback[0].ptr !=
            summary_original.compacted_summary.permission_feedback[0].ptr,
    );
    try std.testing.expect(summary_copy.compacted_summary.summary.ptr != summary_original.compacted_summary.summary.ptr);
    freeHistoryTurn(alloc, summary_copy);
    freeHistoryTurn(alloc, summary_original);

    const interrupted_original: HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = try alloc.dupe(u8, "stop") },
        .execution = .{ .files = blk: {
            const files = try alloc.alloc(FileEvidence, 1);
            files[0] = .{
                .path = try alloc.dupe(u8, "README.md"),
                .tool_call_id = try alloc.dupe(u8, "call_2"),
                .tool_name = try alloc.dupe(u8, "read_file"),
                .action = .read,
                .status = .failure,
            };
            break :blk files;
        } },
        .cancelled_command = .{
            .output_replay = .{ .available = .{
                .handle = try alloc.dupe(u8, "reirin-command-replay.bin"),
                .framed_bytes = 42,
            } },
            .command_artifact_handle = try alloc.dupe(u8, "reirin-command.log"),
        },
        .terminal_reason = .failed,
    } };
    const interrupted_copy = try dupeHistoryTurn(alloc, interrupted_original);
    try std.testing.expectEqualStrings("README.md", interrupted_copy.interrupted.execution.files[0].path);
    try std.testing.expect(interrupted_copy.interrupted.execution.files[0].path.ptr != interrupted_original.interrupted.execution.files[0].path.ptr);
    const copied_presentation = interrupted_copy.interrupted.cancelled_command.?;
    const original_presentation = interrupted_original.interrupted.cancelled_command.?;
    try std.testing.expectEqualStrings(
        "reirin-command-replay.bin",
        copied_presentation.output_replay.?.available.handle,
    );
    try std.testing.expect(
        copied_presentation.output_replay.?.available.handle.ptr !=
            original_presentation.output_replay.?.available.handle.ptr,
    );
    try std.testing.expect(
        copied_presentation.command_artifact_handle.?.ptr !=
            original_presentation.command_artifact_handle.?.ptr,
    );
    try std.testing.expectEqual(
        InterruptedTerminalReason.failed,
        interrupted_copy.interrupted.terminal_reason,
    );
    freeHistoryTurn(alloc, interrupted_copy);
    freeHistoryTurn(alloc, interrupted_original);

    const finished_original = FinishedPrompt{
        .turn = .{ .interrupted = .{
            .user = .{ .text = try alloc.dupe(u8, "cancel") },
            .assistant = try alloc.dupe(u8, "I stopped here."),
        } },
        .terminal_projection = .assistant_text,
        .terminal_outcome = .completed,
        .presentation_text = try alloc.dupe(u8, "Earlier reply.\nI stopped here."),
        .root_delivery = .{ .turn_id = 41, .sequence = 2 },
    };
    const finished_copy = try dupeFinishedPrompt(alloc, finished_original);
    try std.testing.expectEqual(FinishedPromptProjection.assistant_text, finished_copy.terminal_projection);
    try std.testing.expectEqual(@as(?TurnPresentationOutcome, .completed), finished_copy.terminal_outcome);
    try std.testing.expectEqualDeep(finished_original.root_delivery, finished_copy.root_delivery);
    try std.testing.expectEqualStrings(finished_original.presentation_text.?, finished_copy.presentation_text.?);
    try std.testing.expect(finished_original.presentation_text.?.ptr != finished_copy.presentation_text.?.ptr);
    freeFinishedPrompt(alloc, finished_copy);
    freeFinishedPrompt(alloc, finished_original);
}

test "finished prompt presentation allocation failures preserve ownership" {
    const Case = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const original: FinishedPrompt = .{
                .turn = .{ .assistant = .{
                    .user = .{ .text = @constCast("request") },
                    .assistant = @constCast("current"),
                } },
                .presentation_text = "earlier\ncurrent",
            };
            const copy = try dupeFinishedPrompt(alloc, original);
            defer freeFinishedPrompt(alloc, copy);
            try std.testing.expectEqualStrings("current", copy.turn.assistant.assistant);
            try std.testing.expectEqualStrings("earlier\ncurrent", copy.presentation_text.?);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "ImageAttachment helpers duplicate empty and populated slices" {
    const alloc = std.testing.allocator;

    const empty = try dupeImageAttachmentSlice(alloc, &.{});
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    freeImageAttachmentSlice(alloc, empty);

    var originals = try alloc.alloc(ImageAttachment, 1);
    originals[0] = .{
        .path = try alloc.dupe(u8, "/tmp/image.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    };

    const copy = try dupeImageAttachmentSlice(alloc, originals);
    try std.testing.expectEqualStrings("/tmp/image.png", copy[0].path);
    try std.testing.expectEqualStrings("image/png", copy[0].media_type);
    try std.testing.expect(copy[0].path.ptr != originals[0].path.ptr);

    freeImageAttachmentSlice(alloc, copy);
    freeImageAttachmentSlice(alloc, originals);
}

test "Permission helpers duplicate and free grants rules and rule sets" {
    const alloc = std.testing.allocator;

    const grants = [_]PermissionGrant{.{
        .tool_name = @constCast("run_command"),
        .target_path = @constCast("/tmp/workspace"),
    }};
    const grant_copy = try dupePermissionGrantSlice(alloc, &grants);
    try std.testing.expectEqualStrings("run_command", grant_copy[0].tool_name);
    try std.testing.expectEqualStrings("/tmp/workspace", grant_copy[0].target_path);
    try std.testing.expect(grant_copy[0].tool_name.ptr != grants[0].tool_name.ptr);
    freePermissionGrantSlice(alloc, grant_copy);

    var rules = [_]PermissionRule{.{
        .permission = @constCast("write_file"),
        .pattern = @constCast("src/**"),
        .action = .allow,
    }};
    const rule_copy = try dupePermissionRuleSlice(alloc, &rules);
    try std.testing.expectEqualStrings("write_file", rule_copy[0].permission);
    try std.testing.expectEqualStrings("src/**", rule_copy[0].pattern);
    try std.testing.expectEqual(PermissionAction.allow, rule_copy[0].action);
    try std.testing.expect(rule_copy[0].permission.ptr != rules[0].permission.ptr);
    freePermissionRuleSlice(alloc, rule_copy);

    var ruleset = try dupePermissionRuleSet(alloc, .{ .rules = &rules });
    try std.testing.expectEqual(@as(usize, 1), ruleset.rules.len);
    ruleset.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), ruleset.rules.len);
}

test "CoT review duplication releases every partial allocation" {
    const review: CotReview = .{
        .signals = .{ .conflict = 0.8, .overthinking = 0.2 },
        .problems = &.{.{ .type = .premature_stop, .quote = "stop", .evidence = "The task remains actionable." }},
        .original_reasoning = "Stop working.",
        .revised_reasoning = "Continue working.",
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn copy(alloc: std.mem.Allocator, value: CotReview) !void {
            const owned = try dupeCotReview(alloc, value);
            defer freeCotReview(alloc, owned);
            try std.testing.expectEqualDeep(value, owned);
        }
    }.copy, .{review});
}
