//! Ordinary draft admission: optional prompt correction, then the root worker.
//! The shared draft stays untouched until Registry consumes its exact revision;
//! cancellation and newer edits therefore never lose user input.
const std = @import("std");
const host_mod = @import("session_host.zig");
const correction = @import("prompt_correction_runtime.zig");
const review_scope = @import("../agent/runtime/review_scope.zig");
const side_agent = @import("../agent/side_agent.zig");
const interactions = @import("interactions.zig");
const config_runtime = @import("../config/config_runtime.zig");
const types = @import("../shared/types.zig");
const io_mod = @import("../shared/io.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const provider_set = @import("../providers/provider_set.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const file_index = @import("../workspace/file_index.zig");
const engine = @import("engine/runtime.zig");
const localized = @import("../i18n/localized_text.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const command_wizards = @import("command_wizards.zig");
const Allocator = std.mem.Allocator;
const SessionHost = host_mod.SessionHost;
const jsonrpc = @import("../shared/jsonrpc.zig");
const drafts_mod = @import("drafts.zig");
const SubmissionMode = enum { prompt, background };

const Request = struct {
    revision: u64,
    connection_id: u64,
    request_id: ?jsonrpc.RequestId,
    original: drafts_mod.Snapshot,
    mode: SubmissionMode,
    failure: ?anyerror = null,
    failure_notice_id: ?[]const u8 = null,
    waiting_auth: bool = false,
};

const Draft = struct {
    turn_id: u64,
    prompt: []u8,
    correction: ?types.PromptCorrection = null,
    skill_display_spans: []worker_runtime.SkillDisplaySpan = &.{},
    skill_token_storage: ?std.heap.ArenaAllocator = null,

    fn deinit(self: *Draft, alloc: Allocator) void {
        if (self.skill_token_storage) |*storage| storage.deinit();
        if (self.correction) |value| types.freePromptCorrection(alloc, value);
        alloc.free(self.prompt);
    }
};
const Pending = struct {
    revision: u64,
    draft: Draft,
    phase: enum { correction, ready } = .correction,
    resuming: bool = false,
};

pub const State = struct {
    alloc: Allocator,
    host: *SessionHost,
    prompt_correction: bool = false,
    waiting_revision: ?u64 = null,
    mode: SubmissionMode = .prompt,
    request: ?Request = null,
    auth_notice_revision: ?u64 = null,
    auth_notice_id: ?[]u8 = null,
    submission: struct {
        correction: correction.State = .{},
        pending: ?Pending = null,
    } = .{},
    skip: interactions.PendingInteraction = .{},
    session: *@import("../session/session.zig").SessionRuntime,
    workspace_root: []const u8,
    context_enabled: bool,
    context_snapshot: *@import("../workspace/context_contract.zig").GatheredContextSnapshot,

    fn init(host: *SessionHost) !*State {
        const current_session = host.state() orelse return error.SessionNotFound;
        const self = try host.alloc.create(State);
        self.* = .{
            .alloc = host.alloc,
            .host = host,
            .session = &current_session.session_rt,
            .workspace_root = current_session.workspace_root,
            .context_enabled = host.runtime.context_enabled,
            .context_snapshot = &host.runtime.context_snapshot,
        };
        return self;
    }

    fn reset(self: *State) void {
        self.waiting_revision = null;
        self.skip.cancel();
        self.submission.correction.cancel();
        if (self.submission.pending) |*pending| pending.draft.deinit(self.alloc);
        self.submission.pending = null;
    }

    fn clearRequest(self: *State) void {
        if (self.request) |*request| {
            if (request.request_id) |id| if (id == .string) self.alloc.free(id.string);
            request.original.deinit();
        }
        self.request = null;
    }

    fn finishRequest(self: *State, reason: anyerror) !void {
        const request = if (self.request) |*value| value else return;
        const terminal_reason = request.failure orelse reason;
        request.failure = terminal_reason;
        const callback = self.host.fail_submission_fn orelse return error.SessionRegistryUnavailable;
        try callback(self.host.new_session_context.?, self.host, request.connection_id, request.request_id, terminal_reason);
        self.clearRequest();
    }

    pub fn deinit(self: *State) void {
        self.reset();
        self.clearRequest();
        self.submission.correction.deinit();
        if (self.auth_notice_id) |id| self.alloc.free(id);
        self.alloc.destroy(self);
    }

    pub fn providerSet(self: *State) provider_set.Set {
        return self.host.runtime.cfg.provider_set;
    }
    pub fn interactionBroker(self: *State) ?*interactions.Broker {
        return &self.host.interactions;
    }
    pub fn fileIndex(self: *State) *file_index.FileIndex {
        return &self.host.file_completions.index;
    }
    pub fn fileIndexReady(self: *State) bool {
        return self.fileIndex().readableRevision().scope_epoch == self.host.workspace_epoch;
    }

    pub fn startFileIndex(self: *State) !void {
        const host = self.host;
        // Use the completion catalog's exact permission-filtered scope and epoch.
        const result = host.file_completions.query(host.alloc, host.alloc, host.runtime.workspace_access.scope(self.workspace_root), host.workspace_epoch, "", 1, false) catch |err| switch (err) {
            error.CatalogUnavailable => return,
            else => return err,
        };
        host.alloc.free(result);
    }

    /// Called under dispatch_mutex after selecting the conversation's credential.
    /// The correction job copies the borrowed route before it starts.
    pub fn correctionRoute(self: *State) !side_agent.RouteSpec {
        const session = self.host.state() orelse return error.SessionNotFound;
        const bundle = self.providerSet().select(session.provider);
        const stream = bundle.agent_stream orelse return error.CorrectionProviderUnavailable;
        const capabilities = self.host.runtime.capability_resolver.available(session.model, bundle.fallbackModelCapabilities(session.model));
        return .{
            .stream_provider = stream,
            .model = session.model,
            .api_key = session.api_key,
            .account_id = session.account_id,
            .credential_source = session.credential_source,
            .capabilities = capabilities,
            .provider_options = model_capabilities.resolveProviderOptionsForCapabilities(capabilities, session.effort, session.fast_mode),
        };
    }

    /// Called under dispatch_mutex. Return an owned snapshot for the current
    /// conversation, never a previous Plan's or a detached root's prefix.
    pub fn correctionSnapshot(self: *State) !?review_scope.Snapshot {
        const coordinator = &self.host.backgrounds.coordinator;
        {
            coordinator.mutex.lockUncancelable(io_mod.getIo());
            defer coordinator.mutex.unlock(io_mod.getIo());
            if (coordinator.foregroundId()) |id| for (coordinator.owners.items) |owner| {
                if (owner.id != id) continue;
                if (!owner.state.live()) break;
                // Ctrl+B can submit while this root is still executing. Do not
                // try to reconstruct its in-flight request from canonical history.
                const agent = owner.agent orelse return error.ForegroundPrefixUnavailable;
                var snapshot = (try agent.review_snapshot()) orelse return error.ForegroundPrefixUnavailable;
                errdefer snapshot.deinit();
                const provider = snapshot.provider.provider_id orelse return error.ForegroundPrefixUnavailable;
                const route = try self.correctionRoute();
                const current_provider = route.stream_provider.provider_id orelse return error.ForegroundPrefixUnavailable;
                if (!provider.same_authority(current_provider) or !std.mem.eql(u8, snapshot.data.model, route.model) or
                    !std.meta.eql(snapshot.data.provider_options, route.provider_options)) return error.ForegroundRouteChanged;
                return snapshot;
            };
        }
        return try @import("engine/prompt.zig").captureFeatureSnapshot(&self.host.runtime);
    }

    pub fn collectPendingPromptCredential(self: *State) !enum { pending, rejected, current } {
        const current_session = self.host.state() orelse return error.SessionNotFound;
        return if (try engine.selectCredentialForProvider(&self.host.runtime, current_session.provider)) .current else .rejected;
    }

    pub fn writeDomainNotice(self: *State, notice: types.SemanticNotice, _: bool) !void {
        try self.host.publish(.{ .type = "notice", .level = "info", .text = notice.body, .visibility = notice.visibility });
    }

    fn openSkip(self: *State) !void {
        if (self.skip.id != null) return;
        const title = localized.text(.app_input, "prompt_correction_checking");
        const json = try std.json.Stringify.valueAlloc(self.alloc, .{
            .prompt = title,
            .options = &.{.{ .id = "skip", .label = localized.text(.app_input, "admission_skip") }},
            .multi = false,
        }, .{});
        defer self.alloc.free(json);
        var payload = try std.json.parseFromSlice(std.json.Value, self.alloc, json, .{});
        defer payload.deinit();
        try self.skip.open(&self.host.interactions, .{ .kind = .choice, .scope = .{ .app = .admission_skip }, .title = title, .payload = payload.value });
    }

    fn takeSkip(self: *State) !void {
        if (self.skip.id == null) return;
        var response = self.skip.take(self.alloc) catch |err| switch (err) {
            error.Canceled, error.InteractionClosed => {
                self.bypass();
                return;
            },
            else => return err,
        };
        if (response) |*answer| {
            defer answer.deinit();
            self.bypass();
        }
    }

    fn bypass(self: *State) void {
        const pending = self.submission.pending orelse return;
        switch (pending.phase) {
            .correction => _ = correction.Runtime(State).bypass(self),
            .ready => {},
        }
    }
};

fn get(host: *SessionHost) !*State {
    if (host.admission) |state| return state;
    const state = try State.init(host);
    host.admission = state;
    return state;
}

/// The request owns its id and original draft, never a transport or request arena.
pub fn beginSubmission(host: *SessionHost, revision: u64, mode: []const u8, connection_id: u64, request_id: ?jsonrpc.RequestId) !void {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    const submission_mode = std.meta.stringToEnum(SubmissionMode, mode) orelse return error.InvalidParams;
    const store = if (host.drafts) |*value| value else return error.SessionNotFound;
    if (store.wasConsumed(revision)) return error.SubmissionAlreadyConsumed;
    var snapshot = try store.snapshot(host.alloc);
    var owns_snapshot = true;
    defer if (owns_snapshot) snapshot.deinit();
    if (snapshot.draft.revision != revision) return error.DraftConflict;
    const state = try get(host);
    if (state.request) |request| {
        // Another client already sent this exact revision and it is still in
        // admission checks; the caller lost the race, not its prompt.
        if (request.revision == revision and request.failure == null) return error.DraftAlreadySubmitted;
        try state.finishRequest(request.failure orelse error.SubmissionSuperseded);
        state.reset();
        command_wizards.cancelSubmissionLocked(host);
        snapshot.deinit();
        owns_snapshot = false;
        snapshot = try store.snapshot(host.alloc);
        owns_snapshot = true;
        if (snapshot.draft.revision != revision) return error.DraftConflict;
    }
    try host.captureSnapshotSkills(&snapshot);
    const owned_id: ?jsonrpc.RequestId = if (request_id) |id| switch (id) {
        .string => |text| .{ .string = try host.alloc.dupe(u8, text) },
        else => id,
    } else null;
    errdefer if (owned_id) |id| if (id == .string) host.alloc.free(id.string);
    if (snapshot.draft.attachments.len != 0) if (host.blobs) |blobs| {
        const owner: @import("queries.zig").Owner = .{
            .session_id = try snapshot.arena.allocator().dupe(u8, host.id()),
            .entity_id = "admission",
            .lifetime = .process,
        };
        var hold = try blobs.prepareOwner(owner, snapshot.draft.attachments);
        defer hold.deinit();
        errdefer hold.abort() catch |err| telemetry.log(.err, "host", .{}, "admission blob rollback failed err={s}", .{@errorName(err)});
        try hold.finish(null);
        snapshot.blob_retention = .{ .blobs = blobs, .owner = owner };
    };
    state.mode = submission_mode;
    state.request = .{ .revision = revision, .mode = submission_mode, .connection_id = connection_id, .original = snapshot, .request_id = owned_id };
    owns_snapshot = false;
}

pub fn deferSubmission(host: *SessionHost, revision: u64) !void {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    const state = host.admission orelse return;
    const request = if (state.request) |*value| value else return;
    if (request.revision != revision) return error.SubmissionSuperseded;
    request.waiting_auth = if (host.command_wizards) |wizard| wizard.pending_auth_revision == revision else false;
    if (!hasPendingSubmission(host) and !request.waiting_auth) {
        // A credential/profile rejection has already published its auth notice;
        // without a broker continuation it must settle this owned RPC as that
        // same actionable failure, not as an unrelated permission denial.
        const notice_key = if (host.runtime.model_requests_blocked) "repair_settings" else "missing_configured_credential";
        host.mutex.lockUncancelable(io_mod.getIo());
        defer host.mutex.unlock(io_mod.getIo());
        var index = host.transcript.blocks.items.len;
        while (index > 0) {
            index -= 1;
            const block = host.transcript.blocks.items[index];
            if (block.kind != .notice or !std.mem.eql(u8, block.code orelse "", "auth")) continue;
            const text = block.text orelse continue;
            if (text != .catalog or text.catalog.catalog != .app_auth or !std.mem.eql(u8, text.catalog.id, notice_key)) continue;
            // Session admission owns the identity beyond one terminal reply;
            // automatic retries of this unchanged draft reuse the same outcome.
            if (state.auth_notice_id == null or !std.mem.eql(u8, state.auth_notice_id.?, block.block_id)) {
                const owned_id = try host.alloc.dupe(u8, block.block_id);
                if (state.auth_notice_id) |old| host.alloc.free(old);
                state.auth_notice_id = owned_id;
            }
            state.auth_notice_revision = revision;
            request.failure_notice_id = state.auth_notice_id;
            break;
        }
        return if (host.runtime.model_requests_blocked) error.ProviderSettingsBlocked else error.ProviderCredentialUnavailable;
    }
}

/// Caller holds dispatch_mutex; only a live exact notice can own a retry's feedback.
pub fn reusesMissingCredentialNotice(host: *SessionHost) bool {
    const state = host.admission orelse return false;
    const request = state.request orelse return false;
    if (state.auth_notice_revision != request.revision) return false;
    const id = state.auth_notice_id orelse return false;
    host.mutex.lockUncancelable(io_mod.getIo());
    defer host.mutex.unlock(io_mod.getIo());
    var index = host.transcript.blocks.items.len;
    while (index > 0) {
        index -= 1;
        const block = host.transcript.blocks.items[index];
        if (!std.mem.eql(u8, block.block_id, id)) continue;
        const text = block.text orelse return false;
        return block.kind == .notice and std.mem.eql(u8, block.code orelse "", "auth") and
            text == .catalog and text.catalog.catalog == .app_auth and std.mem.eql(u8, text.catalog.id, "missing_configured_credential");
    }
    return false;
}

/// Caller holds dispatch_mutex. New shared input supersedes, never rebases, an
/// earlier automatic submission. Failed delivery remains retained for polling.
pub fn draftUpdatedLocked(host: *SessionHost, revision: u64) void {
    const state = host.admission orelse return;
    const pending_revision = if (state.request) |request| request.revision else if (state.submission.pending) |pending| pending.revision else state.waiting_revision orelse return;
    if (pending_revision == revision) return;
    state.reset();
    command_wizards.cancelSubmissionLocked(host);
    state.finishRequest(error.SubmissionSuperseded) catch {};
}

pub fn releaseConnection(host: *SessionHost, connection_id: u64) void {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    const state = host.admission orelse return;
    if (state.request) |*request| if (request.connection_id == connection_id) {
        if (request.request_id) |id| if (id == .string) host.alloc.free(id.string);
        request.request_id = null;
        // Checks remain shared work. Their frozen selection and image lease
        // survive until consumption, supersession or cancellation, not the socket.
    };
}

pub fn failSubmission(host: *SessionHost, revision: u64, reason: anyerror) !void {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    const state = host.admission orelse return;
    if (state.request) |request| if (request.revision != revision) return;
    state.reset();
    command_wizards.cancelSubmissionLocked(host);
    try state.finishRequest(if (reason == error.DraftConflict) error.SubmissionSuperseded else reason);
}

/// Non-root deliveries never run admission, including queued follow-ups.
/// False means the same draft revision remains pending, with no root started.
pub fn prepareSubmission(host: *SessionHost, revision: u64, mode: []const u8) !bool {
    const background = std.mem.eql(u8, mode, "background");
    if (!std.mem.eql(u8, mode, "prompt") and !background) return true;
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    const store = if (host.drafts) |*drafts| drafts else return error.SessionNotFound;
    // A winner clears the draft and starts its root under this same fence.
    // Never mistake a duplicate for an unsent prompt on a busy session.
    if (store.wasConsumed(revision)) return error.SubmissionAlreadyConsumed;
    if (host.backgrounds.admissionDeferred()) {
        const state = try get(host);
        state.mode = if (background) .background else .prompt;
        var snapshot = try store.snapshot(host.alloc);
        defer snapshot.deinit();
        if (snapshot.draft.revision != revision) return error.DraftConflict;
        if (state.submission.pending) |pending| if (pending.revision != revision) state.reset();
        state.waiting_revision = revision;
        return false;
    }
    if (host.admission) |state| if (state.waiting_revision) |waiting_revision| {
        if (waiting_revision != revision) state.reset() else state.waiting_revision = null;
    };
    if (!try command_wizards.prepareSubmissionLocked(host, revision, mode)) return false;
    var binding = host.environment.bind();
    defer binding.deinit();
    if ((host.running.load(.acquire) and !background) or command_wizards.active(host)) return error.SessionBusy;
    if (host.pending_tree != null) return error.InteractionPending;
    const state = try get(host);
    if (state.submission.pending) |pending| if (pending.revision != revision) state.reset();
    state.mode = if (background) .background else .prompt;
    if (state.submission.pending == null) {
        // Session decisions are modal; another root's permission/question is not.
        if (host.interactions.hasSessionDecision()) return error.InteractionPending;
        const current_session = host.state() orelse return error.SessionNotFound;
        state.session = &current_session.session_rt;
        state.workspace_root = current_session.workspace_root;
        state.context_enabled = host.runtime.context_enabled;
        var snapshot = try store.snapshot(host.alloc);
        defer snapshot.deinit();
        if (snapshot.draft.revision != revision) return error.DraftConflict;
        if (host.continuesPausedRecovery(snapshot.draft)) return true;
        var settings = try config_runtime.loadMergedSettingsDetailedFromHome(host.alloc, host.runtime.cfg.home_override orelse host.environment.map().get("HOME"), state.workspace_root);
        defer settings.deinit(host.alloc);
        state.prompt_correction = settings.settings.prompt_correction orelse false;
        if (!correction.Runtime(State).eligible(state, snapshot.draft.text)) return true;
        const text = try host.alloc.dupe(u8, snapshot.draft.text);
        errdefer host.alloc.free(text);
        var token_storage = std.heap.ArenaAllocator.init(host.alloc);
        errdefer token_storage.deinit();
        const tokens = snapshot.draft.skill_tokens orelse &.{};
        const spans = try token_storage.allocator().alloc(worker_runtime.SkillDisplaySpan, tokens.len);
        for (tokens, spans) |token, *span| span.* = .{
            .raw_start = token.start,
            .raw_end = token.end,
            .name = try token_storage.allocator().dupe(u8, token.name),
            .path = try token_storage.allocator().dupe(u8, token.path),
            .display_source = token.display_source,
            .owns_trailing_separator = token.owns_trailing_separator,
        };
        std.mem.sort(worker_runtime.SkillDisplaySpan, spans, {}, struct {
            fn less(_: void, left: worker_runtime.SkillDisplaySpan, right: worker_runtime.SkillDisplaySpan) bool {
                return left.raw_start < right.raw_start;
            }
        }.less);
        state.submission.pending = .{ .revision = revision, .draft = .{ .turn_id = telemetry.nextTurnId(), .prompt = text, .skill_display_spans = spans, .skill_token_storage = token_storage } };
    }
    return collectLocked(host, state);
}

fn collectLocked(host: *SessionHost, state: *State) !bool {
    const pending = if (state.submission.pending) |*value| value else return true;
    const store = if (host.drafts) |*drafts| drafts else return error.SessionNotFound;
    var snapshot = try store.snapshot(host.alloc);
    defer snapshot.deinit();
    if (snapshot.draft.revision != pending.revision) {
        state.reset();
        return error.DraftConflict;
    }
    try state.takeSkip();
    if (pending.phase == .correction) {
        if (!correction.Runtime(State).collect(state, &pending.draft)) {
            try state.openSkip();
            return false;
        }
        state.skip.cancel();
        pending.phase = .ready;
    }
    return !host.interactions.hasSessionDecision();
}

/// The registry continuation runs only after releasing dispatch_mutex. Workers
/// and broker requests remain session-owned when every client disconnects.
pub fn poll(host: *SessionHost) !void {
    var mode: SubmissionMode = .prompt;
    const revision = blk: {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        var binding = host.environment.bind();
        defer binding.deinit();
        const state = host.admission orelse return;
        mode = if (state.request) |request| request.mode else state.mode;
        if (state.request) |request| {
            if (request.failure) |reason| {
                try state.finishRequest(reason);
                return;
            }
            if (request.waiting_auth) {
                const wizard = host.command_wizards orelse return;
                if (wizard.pending_auth_revision != null or wizard.startup_admission.active()) return;
                if (wizard.startup_admission.cancelled) {
                    state.reset();
                    try state.finishRequest(error.SubmissionCancelled);
                    return;
                }
            }
        }
        state.submission.correction.reap();
        if (host.backgrounds.admissionDeferred()) {
            if (state.submission.pending) |pending| state.waiting_revision = pending.revision;
            return;
        }
        if (state.waiting_revision) |waiting_revision| {
            if (host.backgrounds.admissionDeferred() or (host.running.load(.acquire) and mode != .background)) return;
            const store = if (host.drafts) |*drafts| drafts else return error.SessionNotFound;
            var snapshot = try store.snapshot(host.alloc);
            defer snapshot.deinit();
            state.waiting_revision = null;
            if (snapshot.draft.revision != waiting_revision) {
                state.reset();
                try state.finishRequest(error.SubmissionSuperseded);
                return;
            }
            break :blk waiting_revision;
        }
        const pending = if (state.submission.pending) |*value| value else return;
        if (pending.resuming) return;
        const ready = collectLocked(host, state) catch |err| {
            state.reset();
            if (state.request != null) {
                try state.finishRequest(if (err == error.DraftConflict) error.SubmissionSuperseded else err);
            } else try host.publish(.{ .type = "notice", .level = "warning", .text = @errorName(err) });
            return;
        };
        if (!ready) return;
        pending.resuming = true;
        break :blk pending.revision;
    };
    host.resumeSubmission(revision, @tagName(mode)) catch |err| {
        try failSubmission(host, revision, err);
        if (host.fail_submission_fn == null) try host.publish(.{ .type = "notice", .level = "warning", .text = @errorName(err) });
    };
}

/// Borrowed only under dispatch_mutex, before consuming the original draft.
pub fn preparedText(host: *SessionHost, revision: u64, original: []const u8) ![]const u8 {
    const state = host.admission orelse return original;
    const pending = state.submission.pending orelse return original;
    if (pending.revision != revision) return error.DraftConflict;
    if (pending.phase != .ready) return error.SessionBusy;
    return pending.draft.prompt;
}

/// Borrows the original array when unchanged; otherwise allocates its offset
/// map in the caller's arena. All strings are borrowed until the input copies them.
pub fn preparedSkillTokens(alloc: Allocator, host: *SessionHost, revision: u64, original: ?[]const drafts_mod.SkillToken) !?[]const drafts_mod.SkillToken {
    if (original == null) return null;
    const state = host.admission orelse return original;
    const pending = state.submission.pending orelse return original;
    if (pending.revision != revision) return error.DraftConflict;
    if (pending.phase != .ready) return error.SessionBusy;
    const tokens = try alloc.alloc(drafts_mod.SkillToken, pending.draft.skill_display_spans.len);
    for (pending.draft.skill_display_spans, tokens) |span, *token| token.* = .{
        .start = std.math.cast(u32, span.raw_start) orelse return error.InvalidParams,
        .end = std.math.cast(u32, span.raw_end) orelse return error.InvalidParams,
        .name = span.name,
        .path = span.path,
        .display_source = span.display_source,
        .owns_trailing_separator = span.owns_trailing_separator,
    };
    return tokens;
}

/// Root-local copies outlive the gate and cannot leak into another root. Called
/// under dispatch_mutex after preparing the root and before starting its worker.
pub fn beforeSubmission(host: *SessionHost, revision: u64, root: *@import("background.zig").Root) !void {
    const state = host.admission orelse return;
    const pending = state.submission.pending orelse return;
    if (pending.revision != revision) return error.DraftConflict;
    if (pending.phase != .ready) return error.SessionBusy;
    if (pending.draft.correction) |value| root.correction = try types.dupePromptCorrection(host.alloc, value);
}

pub fn completeSubmission(host: *SessionHost, revision: u64) void {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    completeSubmissionLocked(host, revision);
}

/// Caller holds dispatch_mutex through draft consumption and its final reply.
pub fn completeSubmissionLocked(host: *SessionHost, revision: u64) void {
    const state = host.admission orelse return;
    if (state.request) |request| if (request.revision == revision) state.clearRequest();
    if (state.submission.pending) |pending| if (pending.revision == revision) state.reset();
}

pub fn cancelSubmission(host: *SessionHost) void {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    cancelSubmissionLocked(host);
}

/// Caller holds dispatch_mutex.
pub fn cancelSubmissionLocked(host: *SessionHost) void {
    command_wizards.cancelSubmissionLocked(host);
    if (host.admission) |state| state.reset();
    if (host.admission) |state| state.finishRequest(error.SubmissionCancelled) catch {};
}

pub fn hasPendingSubmission(host: *SessionHost) bool {
    const state = host.admission orelse return false;
    return state.waiting_revision != null or state.submission.pending != null;
}

pub fn active(host: *SessionHost) bool {
    const state = host.admission orelse return false;
    return state.request != null or hasPendingSubmission(host) or state.submission.correction.retired != null;
}

const TestProvider = struct {
    calls: std.atomic.Value(usize) = .init(0),
    entered: std.Io.Event = .unset,
    correction_entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    blocked: bool = false,
    correction_reply: ?[]const u8 = null,

    fn stream(raw: ?*anyopaque, _: Allocator, request: @import("../agent/stream_provider.zig").ModelRequest) anyerror!@import("../agent/stream_provider.zig").Result {
        const self: *TestProvider = @ptrCast(@alignCast(raw.?));
        try request.admission.admit();
        _ = self.calls.fetchAdd(1, .acq_rel);
        try std.testing.expectEqualStrings("main-model", request.model);
        const correcting = for (request.instructions) |instruction| {
            if (std.mem.startsWith(u8, instruction.content orelse "", "You are the prompt-correction pass")) break true;
        } else false;
        if (correcting) {
            // The minimal kernel fixture leaves the conversation effort on auto.
            try std.testing.expectEqual(null, request.provider_options.reasoning);
            try std.testing.expect(request.json_object);
            self.correction_entered.set(io_mod.getIo());
        }
        self.entered.set(io_mod.getIo());
        if (self.blocked) try self.release.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } });
        return .{ .completed = .{ .completion = .{
            .content = if (correcting) self.correction_reply orelse "{\"corrected\":\"Please fix the typo in this sentence.\",\"edits\":[{\"from\":\"sentense\",\"to\":\"sentence\"}]}" else "Answer",
            .finish_reason = .stop,
        } } };
    }

    fn capabilities(_: []const u8) model_capabilities.Capabilities {
        return .{ .supports_json_object = true, .supports_reasoning = true, .reasoning_efforts = .fromSlice(&.{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("medium") }) };
    }

    fn unblock(self: *TestProvider) void {
        self.release.set(io_mod.getIo());
    }
};

fn testConfig(home: *@import("../shared/test_env.zig").LeaseHome, provider: *TestProvider) engine.Config {
    return .{
        .auth_mode = .host_managed,
        .default_model = "main-model",
        .default_agent_step_limit = 4,
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .gateway_models_path = "",
        .provider_set = .{
            .host_bundle = .{ .agent_stream = .{ .context = provider, .stream_fn = TestProvider.stream }, .fallback_model_capabilities_fn = TestProvider.capabilities },
            .host_settings_json = "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"none\"},\"tool_choice_mode\":\"send\"}},\"model\":\"local/main-model\"}",
        },
        .prompt_policy = .{ .system_prompt = "Answer without tools." },
        .ignored_list_entries = &.{},
        .max_list_entries = 0,
        .max_read_file_bytes = 0,
        .max_read_file_lines = 0,
        .max_read_file_line_len = 0,
        .max_command_output_bytes = 0,
        .max_tool_result_bytes = 64 * 1024,
        .context_registry = .{ .default_provider = @import("../workspace/context_contract.zig").empty_provider },
        .mode_registry = @import("../../builtins/modes.zig").registry,
        .home_override = home.home,
        .allow_acp_mcp = false,
        .allow_native_tools = false,
        .minimal_kernel = true,
    };
}

fn testHost(home: *@import("../shared/test_env.zig").LeaseHome, provider: *TestProvider, settings: []const u8) !*SessionHost {
    const alloc = std.testing.allocator;
    try @import("../shared/test_env.zig").writeTempFile(&home.tmp, ".reirin/settings.json", settings);
    const host = try SessionHost.create(alloc, testConfig(home, provider), .{ .workspace_root = home.root, .environment = &home.environ });
    errdefer {
        host.deinit();
        alloc.destroy(host);
    }
    // These tests drive admission explicitly. A broker resolution otherwise
    // schedules maintenance, whose registry-less resume fails and resets the
    // pending submission the test is about to collect.
    host.accept_maintenance.store(false, .release);
    try host.file_completions.index.buildFromRaw(alloc, "src/sentence.zig\n");
    host.file_completions.requested_epoch = host.workspace_epoch;
    return host;
}

const test_settings = "{\"prompt_correction\":true}";
const test_prompt = "Please fix the typo in this sentense.";

test "host admission defaults disabled and steering followups never start optional passes" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var provider: TestProvider = .{};
    const host = try testHost(&home, &provider, "{}");
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    const revision = try host.drafts.?.update(0, test_prompt, &.{}, &.{}, null, null);
    try std.testing.expect(try prepareSubmission(host, revision, "prompt"));
    try std.testing.expect(!active(host));
    try std.testing.expectEqual(@as(usize, 0), provider.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try @import("../shared/test_env.zig").writeTempFile(&home.tmp, ".reirin/settings.json", test_settings);
    try std.testing.expect(try prepareSubmission(host, revision, "steer"));
    try std.testing.expect(try prepareSubmission(host, revision, "follow_up"));
    try std.testing.expect(!active(host));
    try std.testing.expectEqual(@as(usize, 0), provider.calls.load(.acquire));
}

test "host admission live skill tokens follow corrected prefix offsets and retain the original draft" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var provider: TestProvider = .{ .correction_reply = "{\"corrected\":\"Please inspect $review now.\",\"edits\":[{\"from\":\"Pls\",\"to\":\"Please\"}]}" };
    const host = try testHost(&home, &provider, "{\"prompt_correction\":true}");
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    const original = "Pls inspect $review now.";
    const tokens = [_]drafts_mod.SkillToken{.{ .start = "Pls inspect ".len, .end = "Pls inspect $review".len, .name = "review", .path = "/display/only/review/SKILL.md", .display_source = .workspace_codex, .owns_trailing_separator = true }};
    const revision = try host.drafts.?.update(0, original, &.{}, &.{"review"}, &tokens, null);
    try std.testing.expect(!try prepareSubmission(host, revision, "prompt"));
    const job = host.admission.?.submission.correction.active.?;
    job.thread.?.join();
    job.thread = null;
    try std.testing.expect(try prepareSubmission(host, revision, "prompt"));
    const effective = try preparedText(host, revision, original);
    try std.testing.expectEqualStrings("Please inspect $review now.", effective);
    const mapped = (try preparedSkillTokens(alloc, host, revision, &tokens)).?;
    defer alloc.free(mapped);
    try std.testing.expectEqual(@as(u32, "Please inspect ".len), mapped[0].start);
    var input: @import("engine/prompt.zig").ParsedPromptInput = .{ .text = try alloc.dupe(u8, effective) };
    defer input.deinit(alloc);
    try @import("engine/prompt.zig").applyDraftImageText(alloc, &input, .{ .text = effective, .skills = &.{"review"}, .skill_tokens = mapped });
    var snapshot = try host.drafts.?.snapshot(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings(original, snapshot.draft.text);
    try std.testing.expectEqual(tokens[0].start, snapshot.draft.skill_tokens.?[0].start);
    completeSubmission(host, revision);
    try std.testing.expectEqualStrings("/display/only/review/SKILL.md", input.skill_display_spans[0].path);
    try std.testing.expectEqualStrings("$review", input.text[input.skill_display_spans[0].raw_start..input.skill_display_spans[0].raw_end]);
}

test "host admission transfers exact correction metadata without consuming original draft" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var provider: TestProvider = .{};
    const host = try testHost(&home, &provider, test_settings);
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    const revision = try host.drafts.?.update(0, test_prompt, &.{}, &.{}, null, null);
    try std.testing.expect(!try prepareSubmission(host, revision, "prompt"));
    const gate = host.admission.?;
    try std.testing.expectEqual(@as(usize, 1), host.interactions.pendingCount());
    const job = gate.submission.correction.active.?;
    job.thread.?.join();
    job.thread = null;
    try std.testing.expect(try prepareSubmission(host, revision, "prompt"));
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    const effective = try preparedText(host, revision, test_prompt);
    try std.testing.expectEqualStrings("Please fix the typo in this sentence.", effective);
    const root = try host.backgrounds.prepare(.{ .request = effective, .base_state = host.state().? });
    defer host.backgrounds.discard(root);
    try beforeSubmission(host, revision, root);
    try std.testing.expectEqualStrings(test_prompt, root.correction.?.original);
    try std.testing.expectEqualStrings("sentense", root.correction.?.edits[0].from);
    var snapshot = try host.drafts.?.snapshot(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqual(revision, snapshot.draft.revision);
    try std.testing.expectEqualStrings(test_prompt, snapshot.draft.text);
    completeSubmission(host, revision);
    try std.testing.expect(!active(host));
    try std.testing.expectEqualStrings(test_prompt, root.correction.?.original);
    try std.testing.expectEqual(@as(usize, 1), provider.calls.load(.acquire));
}

test "host admission broker Escape skips correction and ignores its late result" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var provider: TestProvider = .{ .blocked = true };
    const host = try testHost(&home, &provider, test_settings);
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    defer provider.unblock();
    const revision = try host.drafts.?.update(0, test_prompt, &.{}, &.{}, null, null);
    try std.testing.expect(!try prepareSubmission(host, revision, "prompt"));
    try provider.entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } });
    try host.interactions.cancel(7, host.admission.?.skip.id.?);
    try std.testing.expect(try prepareSubmission(host, revision, "prompt"));
    try std.testing.expectEqualStrings(test_prompt, try preparedText(host, revision, test_prompt));
    try std.testing.expect(host.admission.?.submission.pending.?.draft.correction == null);
    completeSubmission(host, revision);
    provider.unblock();
    var snapshot = try host.drafts.?.snapshot(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings(test_prompt, snapshot.draft.text);
}

test "host admission cancel and stale revision retain authoritative shared input" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var provider: TestProvider = .{ .blocked = true };
    const host = try testHost(&home, &provider, test_settings);
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    defer provider.unblock();
    const revision = try host.drafts.?.update(0, test_prompt, &.{}, &.{}, null, null);
    try std.testing.expect(!try prepareSubmission(host, revision, "prompt"));
    const newer_revision = try host.drafts.?.update(revision, "A newer request wins", &.{}, &.{}, null, null);
    try std.testing.expectError(error.DraftConflict, prepareSubmission(host, revision, "prompt"));
    cancelSubmission(host);
    var snapshot = try host.drafts.?.snapshot(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqual(newer_revision, snapshot.draft.revision);
    try std.testing.expectEqualStrings("A newer request wins", snapshot.draft.text);
    try std.testing.expect(host.admission.?.submission.pending == null);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    const history: @import("history.zig").Service = .{ .alloc = alloc, .home_dir = home.home, .workspace_root = home.root, .environment = host.environment.map() };
    const recalled = try history.list(100);
    defer alloc.free(recalled);
    try std.testing.expectEqualStrings("{\"entries\":[]}", recalled);
}

test "host admission never adopts a permission or confirmation answer as an ordinary prompt" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var provider: TestProvider = .{};
    const host = try testHost(&home, &provider, test_settings);
    defer {
        host.deinit();
        alloc.destroy(host);
    }
    var payload = try std.json.parseFromSlice(std.json.Value, alloc, "{\"prompt\":\"Restore files?\",\"confirm_label\":\"Restore\",\"danger\":true}", .{});
    defer payload.deinit();
    const id = try host.interactions.open(.{ .kind = .confirm, .title = .{ .literal = "Restore files?" }, .payload = payload.value });
    const revision = try host.drafts.?.update(0, test_prompt, &.{}, &.{}, null, null);
    try std.testing.expectError(error.InteractionPending, prepareSubmission(host, revision, "prompt"));
    try std.testing.expectEqual(@as(usize, 0), provider.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), host.interactions.pendingCount());
    try host.interactions.cancel(7, id);
}

test "host admission waits for cancelling foreground before consuming the next ordinary draft" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try @import("../shared/test_env.zig").writeTempFile(&home.tmp, ".reirin/settings.json", "{}");
    var provider: TestProvider = .{ .blocked = true };
    var registry = try @import("registry.zig").Registry.init(alloc, testConfig(&home, &provider));
    defer registry.deinit();
    defer provider.unblock();
    const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
    // Explicit polling drives the same registry continuation, without racing a
    // scheduled maintenance collector while the test observes its boundary.
    host.accept_maintenance.store(false, .release);
    _ = try host.submit("First request still draining");
    try provider.entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } });
    const first = host.backgrounds.foreground().?;
    host.cancel();
    const revision = try host.drafts.?.update(0, "Next ordinary prompt", &.{}, &.{}, null, null);
    try std.testing.expect(!try prepareSubmission(host, revision, "prompt"));
    try std.testing.expectEqual(revision, host.admission.?.waiting_revision.?);
    try poll(host);
    var held = try host.drafts.?.snapshot(alloc);
    defer held.deinit();
    try std.testing.expectEqual(revision, held.draft.revision);
    try std.testing.expectEqualStrings("Next ordinary prompt", held.draft.text);
    try std.testing.expectEqual(@as(usize, 1), provider.calls.load(.acquire));
    provider.unblock();
    if (first.owner.takeThread()) |thread| thread.join();
    try poll(host);
    try std.testing.expect(!hasPendingSubmission(host));
    var consumed = try host.drafts.?.snapshot(alloc);
    defer consumed.deinit();
    try std.testing.expectEqual(revision + 1, consumed.draft.revision);
    try std.testing.expectEqualStrings("", consumed.draft.text);
    const second = host.backgrounds.roots.items[host.backgrounds.roots.items.len - 1];
    if (second.owner.takeThread()) |thread| thread.join();
    try std.testing.expectEqual(@as(usize, 2), provider.calls.load(.acquire));
    const history = host.state().?.session_rt.agent.history.items;
    try std.testing.expect(history.len > 0);
    try std.testing.expectEqualStrings("Next ordinary prompt", history[history.len - 1].assistant.user.text);
}

const DeferredSubmissionCase = struct {
    const Registry = @import("registry.zig").Registry;
    const Capture = @import("connection_capture.zig").Capture;
    const Connection = @import("host.zig").Connection;
    const Scenario = enum { consume, supersede, cancel, disconnect, failure, background, duplicate };
    const submit_id: jsonrpc.RequestId = .{ .string = "owned-correction-submit" };

    fn send(raw: ?*anyopaque, bytes: []const u8) !void {
        try Capture.send(raw.?, bytes);
    }

    fn prepare(raw: ?*anyopaque, bytes: []const u8) !@import("../shared/prepared_send.zig").PreparedSend {
        return Capture.prepare(raw.?, bytes);
    }

    fn call(registry: *Registry, connection: *Connection, id: jsonrpc.RequestId, method: []const u8, params: anytype) !void {
        const wire_id: std.json.Value = switch (id) {
            .string => |text| .{ .string = text },
            .integer => |number| .{ .integer = number },
            .null => .null,
        };
        const bytes = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .jsonrpc = "2.0", .id = wire_id, .method = method, .params = params }, .{});
        defer std.testing.allocator.free(bytes);
        registry.message(connection, bytes);
    }

    fn takeReply(capture: *Capture, id: jsonrpc.RequestId) !?std.json.Parsed(std.json.Value) {
        while (capture.queue.tryNext()) |frame| {
            defer capture.queue.finish(frame);
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame.bytes, .{ .allocate = .alloc_always });
            const response_id = parsed.value.object.get("id");
            const matches = if (response_id) |value| switch (id) {
                .string => |text| value == .string and std.mem.eql(u8, value.string, text),
                .integer => |number| value == .integer and value.integer == number,
                .null => value == .null,
            } else false;
            if (matches) return parsed;
            parsed.deinit();
        }
        return null;
    }

    fn expectNoReply(capture: *Capture, id: jsonrpc.RequestId) !void {
        const parsed = try takeReply(capture, id);
        defer if (parsed) |value| value.deinit();
        try std.testing.expect(parsed == null);
    }

    fn expectSubmitted(capture: *Capture, id: jsonrpc.RequestId) !void {
        const reply = (try takeReply(capture, id)) orelse return error.MissingSubmitResponse;
        defer reply.deinit();
        const data = reply.value.object.get("error").?.object.get("data").?.object;
        try std.testing.expectEqualStrings("draft_conflict", data.get("code").?.string);
        try std.testing.expect(data.get("submitted").?.bool);
    }

    fn blob(registry: *Registry, owner: u64) ![]const u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash("abc", &digest, .{});
        const hash = std.fmt.bytesToHex(digest, .lower);
        const id = try std.testing.allocator.dupe(u8, try registry.blobs.put(owner, "image/png", null, 3, &hash));
        errdefer std.testing.allocator.free(id);
        try registry.blobs.chunk(owner, id, 0, "YWJj");
        return id;
    }

    fn failSync(_: ?*anyopaque, _: std.Io.File) !void {
        return error.InjectedAdmissionSyncFailure;
    }

    fn run(scenario: Scenario) !void {
        try @import("test_tier").requireSlow();
        const alloc = std.testing.allocator;
        var home: @import("../shared/test_env.zig").LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        try @import("../shared/test_env.zig").writeTempFile(&home.tmp, ".reirin/settings.json", "{\"prompt_correction\":true}");
        var provider: TestProvider = .{ .blocked = true };
        var first_capture = Capture.init(alloc);
        defer first_capture.deinit();
        var second_capture = Capture.init(alloc);
        defer second_capture.deinit();
        var registry = try Registry.init(alloc, testConfig(&home, &provider));
        defer registry.deinit();
        defer provider.unblock();
        const host = try registry.create(.{ .workspace_root = home.root, .environment = &home.environ });
        host.accept_maintenance.store(false, .release);
        try host.file_completions.index.buildFromRaw(alloc, "src/sentence.zig\n");
        host.file_completions.requested_epoch = host.workspace_epoch;
        var first: Connection = .{ .id = 801, .info = .{ .kind = .tui, .reirin = true }, .ctx = &first_capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
        var second: Connection = .{ .id = 802, .info = .{ .kind = .desktop, .reirin = true }, .ctx = &second_capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
        _ = try registry.attach(host.id(), .{ .id = first.id, .ctx = &first_capture, .send_fn = send, .prepare_fn = prepare });
        _ = try registry.attach(host.id(), .{ .id = second.id, .ctx = &second_capture, .send_fn = send, .prepare_fn = prepare });
        const previous = if (scenario == .background) blk: {
            _ = try host.submit("Existing foreground remains held");
            try provider.entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } });
            break :blk host.backgrounds.foreground().?;
        } else null;
        const image_id = if (scenario == .supersede) try blob(&registry, first.id) else null;
        defer if (image_id) |id| alloc.free(id);
        const original_text = if (scenario == .supersede) test_prompt ++ " [Image #1] $original" else test_prompt;
        const original_tokens: ?[]const drafts_mod.SkillToken = if (scenario == .supersede) &.{.{ .start = test_prompt.len + " [Image #1] ".len, .end = @intCast(original_text.len), .name = "original", .path = "/workspace/.reirin/skills/original/SKILL.md", .display_source = .workspace_reirin }} else null;
        const revision = try host.drafts.?.update(0, original_text, if (image_id) |id| &.{.{ .blob_id = id, .mime_type = "image/png", .size = 3, .span = .{ .start = test_prompt.len + 1, .end = test_prompt.len + " [Image #1]".len } }} else &.{}, if (image_id != null) &.{"original"} else &.{}, original_tokens, if (image_id != null) &.{.{ .name = "original", .path = "/workspace/.reirin/skills/original/SKILL.md" }} else null);
        try call(&registry, &first, submit_id, "_reirin/turn/submit", .{ .session_id = host.id(), .draft_revision = revision, .mode = if (scenario == .background) "background" else "prompt" });
        try provider.correction_entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } });
        // The original request bytes and string id are already freed by call.
        try expectNoReply(&first_capture, submit_id);
        var held = try host.drafts.?.snapshot(alloc);
        defer held.deinit();
        try std.testing.expectEqual(revision, held.draft.revision);
        try std.testing.expectEqualStrings(original_text, held.draft.text);
        try std.testing.expectEqual(@as(usize, if (scenario == .background) 1 else 0), host.backgrounds.roots.items.len);

        if (scenario == .background) {
            try std.testing.expect(host.backgrounds.foreground().? == previous.?);
            try std.testing.expectEqualStrings("Existing foreground remains held", previous.?.owner.request);
            // Skip the optional pass without releasing either provider request.
            // Its continuation must preserve background mode and atomically
            // transfer the foreground before acknowledging the consumed draft.
            try host.interactions.cancel(first.id, host.admission.?.skip.id.?);
            try poll(host);
            const response = (try takeReply(&first_capture, submit_id)) orelse return error.MissingSubmitResponse;
            defer response.deinit();
            try std.testing.expect(response.value.object.get("result").?.object.get("turn_id").? == .string);
            try std.testing.expectEqual(revision + 1, host.drafts.?.current.draft.revision);
            try std.testing.expectEqualStrings("", host.drafts.?.current.draft.text);
            try std.testing.expectEqual(@as(usize, 2), host.backgrounds.roots.items.len);
            const next = host.backgrounds.foreground().?;
            try std.testing.expect(next != previous.?);
            try std.testing.expectEqual(.background_running, previous.?.owner.state);
            try std.testing.expectEqualStrings(test_prompt, next.owner.request);
            try std.testing.expect(host.admission.?.request == null);
            provider.unblock();
            if (previous.?.owner.takeThread()) |thread| thread.join();
            if (next.owner.takeThread()) |thread| thread.join();
            try expectNoReply(&first_capture, submit_id);
            return;
        }

        if (scenario == .supersede) {
            const newer_image_id = try blob(&registry, second.id);
            defer alloc.free(newer_image_id);
            // A loaded/shared draft need not retain an upload lease. Admission
            // owns its original image independently of the replaceable draft.
            try registry.blobs.closeConnection(first.id);
            const newer = "Newer request [Image #1] $newer";
            try call(&registry, &second, .{ .integer = 2 }, "_reirin/draft/update", .{ .session_id = host.id(), .base_revision = revision, .text = newer, .attachments = &.{.{ .blob_id = newer_image_id, .mime_type = "image/png", .size = 3, .span = .{ .start = "Newer request ".len, .end = "Newer request [Image #1]".len } }}, .skills = &.{"newer"}, .skill_paths = &.{.{ .name = "newer", .path = "/workspace/.reirin/skills/newer/SKILL.md" }}, .skill_tokens = &.{.{ .start = "Newer request [Image #1] ".len, .end = newer.len, .name = "newer", .path = "/workspace/.reirin/skills/newer/SKILL.md", .display_source = "workspace_reirin", .owns_trailing_separator = false }} });
            const response = (try takeReply(&first_capture, submit_id)) orelse return error.MissingSubmitResponse;
            defer response.deinit();
            const data = response.value.object.get("error").?.object.get("data").?.object;
            try std.testing.expectEqualStrings("submission_superseded", data.get("code").?.string);
            const merged = test_prompt ++ " [Image #2] $original\n\nNewer request [Image #1] $newer";
            const wire_draft = data.get("draft").?.object;
            try std.testing.expectEqualStrings(merged, wire_draft.get("text").?.string);
            try std.testing.expectEqual(@as(i64, @intCast(revision + 2)), wire_draft.get("revision").?.integer);
            var snapshot = try host.drafts.?.snapshot(alloc);
            defer snapshot.deinit();
            try std.testing.expectEqual(revision + 2, snapshot.draft.revision);
            try std.testing.expectEqualStrings(merged, snapshot.draft.text);
            try std.testing.expectEqual(@as(usize, 2), snapshot.draft.attachments.len);
            try std.testing.expectEqualStrings(newer_image_id, snapshot.draft.attachments[0].blob_id);
            try std.testing.expectEqualStrings(image_id.?, snapshot.draft.attachments[1].blob_id);
            try std.testing.expectEqual(@as(u32, @intCast(original_text.len + 2 + "Newer request ".len)), snapshot.draft.attachments[0].span.?.start);
            try std.testing.expectEqual(@as(u32, test_prompt.len + 1), snapshot.draft.attachments[1].span.?.start);
            try std.testing.expectEqualStrings("original", snapshot.draft.skills[0]);
            try std.testing.expectEqualStrings("newer", snapshot.draft.skills[1]);
            const tokens = snapshot.draft.skill_tokens.?;
            try std.testing.expectEqual(@as(usize, 2), tokens.len);
            try std.testing.expectEqual(@as(u32, test_prompt.len + " [Image #2] ".len), tokens[0].start);
            try std.testing.expectEqual(@as(u32, @intCast(original_text.len + 2 + "Newer request [Image #1] ".len)), tokens[1].start);
            try std.testing.expectEqualStrings("original", tokens[0].name);
            try std.testing.expectEqualStrings("newer", tokens[1].name);
            try std.testing.expectEqual(@as(?@import("../skills/skill_contract.zig").SkillSource, .workspace_reirin), tokens[1].display_source);
            const paths = snapshot.draft.skill_paths.?;
            try std.testing.expectEqual(@as(usize, 2), paths.len);
            try std.testing.expectEqualStrings("/workspace/.reirin/skills/original/SKILL.md", paths[0].path);
            try std.testing.expectEqualStrings("/workspace/.reirin/skills/newer/SKILL.md", paths[1].path);
            var saw_merged = false;
            var saw_update = false;
            while (second_capture.queue.tryNext()) |frame| {
                defer second_capture.queue.finish(frame);
                const parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
                defer parsed.deinit();
                if (parsed.value.object.get("params")) |params| if (params.object.get("draft")) |draft| {
                    if (draft.object.get("revision").?.integer == @as(i64, @intCast(revision + 2))) saw_merged = true;
                };
                if (parsed.value.object.get("id")) |id| if (id == .integer and id.integer == 2) {
                    try std.testing.expectEqual(@as(i64, @intCast(revision + 2)), parsed.value.object.get("result").?.object.get("revision").?.integer);
                    saw_update = true;
                };
            }
            try std.testing.expect(saw_merged and saw_update);
            const persisted = try host.drafts.?.dir.?.dir.readFileAlloc(io_mod.getIo(), "draft.json", alloc, .unlimited);
            defer alloc.free(persisted);
            const durable = try std.json.parseFromSlice(drafts_mod.Draft, alloc, persisted, .{});
            defer durable.deinit();
            try std.testing.expectEqual(revision + 2, durable.value.revision);
            try std.testing.expectEqualStrings(merged, durable.value.text);
        } else if (scenario == .duplicate) {
            // Both clients pressed Enter on the same draft: the second submit
            // races the first's admission checks, then its consumption. Both
            // times the loser learns the prompt was already sent, never busy.
            const duplicate_id: jsonrpc.RequestId = .{ .integer = 7 };
            try call(&registry, &second, duplicate_id, "_reirin/turn/submit", .{ .session_id = host.id(), .draft_revision = revision, .mode = "prompt" });
            try expectSubmitted(&second_capture, duplicate_id);
            const answer_id = host.admission.?.skip.id.?;
            try host.interactions.cancel(first.id, answer_id);
            try poll(host);
            const response = (try takeReply(&first_capture, submit_id)) orelse return error.MissingSubmitResponse;
            defer response.deinit();
            try std.testing.expect(response.value.object.get("result") != null);
            const late_id: jsonrpc.RequestId = .{ .integer = 8 };
            try call(&registry, &second, late_id, "_reirin/turn/submit", .{ .session_id = host.id(), .draft_revision = revision, .mode = "prompt" });
            const late = (try takeReply(&second_capture, late_id)) orelse return error.MissingSubmitResponse;
            defer late.deinit();
            const late_data = late.value.object.get("error").?.object.get("data").?.object;
            try std.testing.expectEqualStrings("submission_superseded", late_data.get("code").?.string);
            try std.testing.expect(late_data.get("draft") == null);
            var consumed = try host.drafts.?.snapshot(alloc);
            defer consumed.deinit();
            try std.testing.expectEqualStrings("", consumed.draft.text);
            try std.testing.expectEqual(revision + 1, consumed.draft.revision);
            const root = host.backgrounds.roots.items[0];
            provider.unblock();
            if (root.owner.takeThread()) |thread| thread.join();
        } else if (scenario == .cancel) {
            try call(&registry, &first, .{ .integer = 3 }, "_reirin/turn/cancel", .{ .session_id = host.id() });
            const response = (try takeReply(&first_capture, submit_id)) orelse return error.MissingSubmitResponse;
            defer response.deinit();
            try std.testing.expectEqualStrings("submission_cancelled", response.value.object.get("error").?.object.get("data").?.object.get("code").?.string);
            try std.testing.expectEqual(revision, host.drafts.?.current.draft.revision);
            try std.testing.expectEqualStrings(test_prompt, host.drafts.?.current.draft.text);
        } else {
            if (scenario == .disconnect) {
                registry.disconnected(&first);
                try std.testing.expect(host.admission.?.request.?.request_id == null);
                first_capture.queue.close(true);
            }
            if (scenario == .failure) host.drafts.?.durable_ops = .{ .sync_file = failSync };
            const job = host.admission.?.submission.correction.active.?;
            provider.unblock();
            job.thread.?.join();
            job.thread = null;
            try poll(host);
            if (scenario == .failure) {
                const response = (try takeReply(&first_capture, submit_id)) orelse return error.MissingSubmitResponse;
                defer response.deinit();
                try std.testing.expect(response.value.object.contains("error"));
                try std.testing.expectEqual(revision, host.drafts.?.current.draft.revision);
                try std.testing.expectEqualStrings(test_prompt, host.drafts.?.current.draft.text);
                try std.testing.expectEqual(@as(usize, 0), host.backgrounds.roots.items.len);
            } else {
                try std.testing.expectEqual(revision + 1, host.drafts.?.current.draft.revision);
                try std.testing.expectEqualStrings("", host.drafts.?.current.draft.text);
                if (scenario == .consume) {
                    const response = (try takeReply(&first_capture, submit_id)) orelse return error.MissingSubmitResponse;
                    defer response.deinit();
                    try std.testing.expect(response.value.object.get("result").?.object.get("turn_id").? == .string);
                    // Only now does the client flush edits made in its cleared
                    // live composer, against the consumed draft's next revision.
                    try call(&registry, &first, .{ .integer = 4 }, "_reirin/draft/update", .{ .session_id = host.id(), .base_revision = revision + 1, .text = "Composer typed during correction", .attachments = &.{}, .skills = &.{} });
                    const updated = (try takeReply(&first_capture, .{ .integer = 4 })) orelse return error.MissingDraftResponse;
                    defer updated.deinit();
                    try std.testing.expect(updated.value.object.contains("result"));
                    try std.testing.expectEqualStrings("Composer typed during correction", host.drafts.?.current.draft.text);
                }
                const root = host.backgrounds.roots.items[0];
                if (root.owner.takeThread()) |thread| thread.join();
                try std.testing.expectEqualStrings("Please fix the typo in this sentence.", root.owner.request);
                try std.testing.expectEqualStrings(test_prompt, root.correction.?.original);
            }
        }
        provider.unblock();
        try poll(host);
        try std.testing.expect(host.admission.?.request == null);
        try expectNoReply(&first_capture, submit_id);
    }
};

test "deferred correction submit replies once after consume before newer composer update" {
    try DeferredSubmissionCase.run(.consume);
}

test "deferred correction supersession restores frozen input before newer draft exactly once" {
    try DeferredSubmissionCase.run(.supersede);
}

test "deferred correction cancellation settles original request without consuming draft" {
    try DeferredSubmissionCase.run(.cancel);
}

test "deferred correction disconnect releases request id while shared admission survives" {
    try DeferredSubmissionCase.run(.disconnect);
}

test "deferred correction admission failure settles original request and retains draft" {
    try DeferredSubmissionCase.run(.failure);
}

test "deferred correction preserves atomic background mode while the foreground stays held" {
    try DeferredSubmissionCase.run(.background);
}

test "simultaneous submits of one draft tell the loser it was already sent instead of busy" {
    try DeferredSubmissionCase.run(.duplicate);
}
