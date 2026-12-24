const std = @import("std");
const mem_utils = @import("../../shared/mem_utils.zig");
const types = @import("../../shared/types.zig");
const checkpoint_codec = @import("checkpoint.zig");
const runtime_prompt_context = @import("prompt_context.zig");
const otel = @import("../../telemetry/telemetry.zig");
const io_mod = @import("../../shared/io.zig");
const stream_provider = @import("../stream_provider.zig");
const i18n = @import("../../i18n/i18n.zig");
const review_scope = @import("review_scope.zig");
const assembly_fingerprint = @import("assembly_fingerprint.zig");

const Allocator = std.mem.Allocator;

/// The provider-neutral state for one conversation. Product session metadata,
/// persistence, permissions, credentials, and host effects live outside it.
pub const Agent = struct {
    history: std.ArrayList(types.HistoryTurn) = .empty,
    turn_usage: types.Usage = .{},
    /// Current-turn audit records. Never part of provider messages or user authority.
    /// Runtime-owned storage, independent of the allocator used for history.
    cot_reviews: std.ArrayList(types.PersistedCotReview) = .empty,
    cot_review_unavailable_notified: bool = false,

    fresh: bool = true,
    /// Last exact provider input-token usage paired with the measured request
    /// it came from. Carried across turns so the first request of a new turn
    /// calibrates from real usage instead of the raw serialization estimate.
    /// Plain value state: no allocation, no deinit work.
    request_token_calibration: ?RequestTokenCalibrationState = null,
    /// Host reminders recorded for the next model request. Guarded by
    /// `reminder_lock`; any thread may record, the worker drains.
    pending_reminders: std.ArrayList(PendingHostReminder) = .empty,
    /// Every id ever recorded in this process, for dedupe. Guarded by
    /// `reminder_lock`.
    recorded_reminder_ids: std.StringHashMapUnmanaged(void) = .empty,
    reminder_lock: std.Io.Mutex = .init,
    /// Dynamic tool definitions already sent in this conversation, in
    /// first-sent order. Each turn re-offers them so the provider tools
    /// prefix only ever grows. Worker thread only; cleared with history.
    /// Persisted with the history boundary that advertised these definitions.
    sent_dynamic_tools: std.ArrayList(SentDynamicTool) = .empty,
    /// Session-pinned stable system prefix. Worker thread only, except the
    /// `prefix_pinned` flag, which hosts read to decide whether a setting
    /// change must be delivered as a reminder.
    pinned_prefix: ?PinnedPrefix = null,
    prefix_pinned: std.atomic.Value(bool) = .init(false),
    /// Reply language last pinned or announced from a captured turn config.
    /// Worker thread only; live host changes are observed on the next turn.
    response_language: ?i18n.Language = null,
    /// Context parts pinned with the prefix (project context, skill catalog,
    /// runtime overlay): first-request bytes and the last delivered bytes.
    /// Worker thread only; cleared with the pinned prefix.
    pinned_parts: std.ArrayList(PinnedPart) = .empty,
    /// Compaction-window frozen snapshot of wire `tools[]` declarations.
    /// Worker thread only; reset only on new session, compaction boundary,
    /// or provider/model switch.
    frozen_tool_window: ?assembly_fingerprint.FrozenToolWindow = null,
    /// Compaction-window SHA-256 `assembly-fingerprint` baseline and drift
    /// tracker. Worker thread only; reset on new session, compaction boundary,
    /// or provider/model switch.
    assembly_window_audit: ?assembly_fingerprint.WindowAudit = null,
    /// Last final root projection. Independent of foreground request arenas;
    /// hosts may copy it while the worker prepares another step.
    retained_review_scope: ?review_scope.Snapshot = null,
    review_scope_lock: std.Io.Mutex = .init,

    /// Deep-copy borrowed review data into the agent's runtime-owned audit lane.
    pub fn recordCotReview(self: *Agent, within_turn_suffix: []const types.ChatMessage, review: types.CotReview) !void {
        const alloc = std.heap.c_allocator;
        const owned = try types.dupeCotReview(alloc, review);
        errdefer types.freeCotReview(alloc, owned);
        try self.cot_reviews.append(alloc, .{
            .review = owned,
            .after_tool_step_count = @import("execution_memory.zig").completedStepCount(within_turn_suffix),
            .created_at_ms = io_mod.milliTimestamp(),
        });
    }

    pub fn clearCotReviews(self: *Agent) void {
        const alloc = std.heap.c_allocator;
        for (self.cot_reviews.items) |item| types.freeCotReview(alloc, item.review);
        self.cot_reviews.clearRetainingCapacity();
    }

    /// Seed a resumed turn from the checkpoint's non-model audit lane.
    pub fn restoreCotReviews(self: *Agent, reviews: []const types.PersistedCotReview) !void {
        const alloc = std.heap.c_allocator;
        const copy = try types.dupePersistedCotReviews(alloc, reviews);
        defer mem_utils.free(alloc, copy);
        errdefer for (copy) |item| types.freeCotReview(alloc, item.review);
        try self.cot_reviews.ensureUnusedCapacity(alloc, copy.len);
        self.clearCotReviews();
        self.cot_reviews.appendSliceAssumeCapacity(copy);
    }

    pub fn retainReviewScope(
        self: *Agent,
        provider: stream_provider.Provider,
        credential: stream_provider.CredentialLease,
        session_id: ?[]const u8,
        data: stream_provider.RequestData,
        fingerprint: ?assembly_fingerprint.AssemblyFingerprint,
    ) !void {
        return self.retainReviewScopeWithAllocator(std.heap.c_allocator, provider, credential, session_id, data, fingerprint);
    }

    fn retainReviewScopeWithAllocator(
        self: *Agent,
        backing: Allocator,
        provider: stream_provider.Provider,
        credential: stream_provider.CredentialLease,
        session_id: ?[]const u8,
        data: stream_provider.RequestData,
        fingerprint: ?assembly_fingerprint.AssemblyFingerprint,
    ) !void {
        var prior: ?review_scope.Snapshot = null;
        {
            self.review_scope_lock.lockUncancelable(io_mod.getIo());
            defer self.review_scope_lock.unlock(io_mod.getIo());
            if (self.retained_review_scope) |*snapshot| prior = snapshot.retain();
        }
        if (prior) |*retained| {
            if (retained.matchesPrefix(provider, credential, session_id, data, fingerprint)) {
                if (data.messages.len == retained.data.messages.len) {
                    retained.deinit();
                    return;
                }
                errdefer retained.deinit();
                try retained.appendMessages(data.messages[retained.data.messages.len..]);
                var previous: ?review_scope.Snapshot = null;
                {
                    self.review_scope_lock.lockUncancelable(io_mod.getIo());
                    defer self.review_scope_lock.unlock(io_mod.getIo());
                    previous = self.retained_review_scope;
                    self.retained_review_scope = retained.*;
                }
                if (previous) |*old| old.deinit();
                return;
            }
            retained.deinit();
        }
        const next = try review_scope.Snapshot.initWithFingerprint(backing, provider, credential, session_id, data, fingerprint);
        var previous: ?review_scope.Snapshot = null;
        {
            self.review_scope_lock.lockUncancelable(io_mod.getIo());
            defer self.review_scope_lock.unlock(io_mod.getIo());
            previous = self.retained_review_scope;
            self.retained_review_scope = next;
        }
        if (previous) |*old| old.deinit();
    }

    /// Returns a reference-counted handle that survives this agent and its
    /// execution. Safe while the worker replaces the retained root projection.
    pub fn review_snapshot(self: *Agent) Allocator.Error!?review_scope.Snapshot {
        self.review_scope_lock.lockUncancelable(io_mod.getIo());
        defer self.review_scope_lock.unlock(io_mod.getIo());
        return if (self.retained_review_scope) |*snapshot| snapshot.retain() else null;
    }

    /// Freezes an ordinary root request without sending it, even before the
    /// conversation's first provider call. The caller owns the returned snapshot.
    /// Call only on an idle agent or from its worker: conversation pins are not
    /// synchronized. `job` is the ordinary root input, never a fork's instruction.
    /// Preparation runs on isolated pins/reminders and cannot commit root state.
    pub fn capture_root_request(
        self: *Agent,
        backing: Allocator,
        deps: *const @import("deps.zig").AgentRuntimeDeps,
        lifecycle: @import("lifecycle.zig").LifecycleContext,
        config: @import("config.zig").Config,
        job: @import("../worker_runtime.zig").QueuedPrompt,
    ) anyerror!review_scope.Snapshot {
        var isolated: Agent = .{};
        defer isolated.deinit(backing);
        // Preparation only reads history to deduplicate host reminders. Borrow
        // that immutable lane instead of copying the full conversation.
        isolated.history.items = self.history.items;
        defer isolated.history = .empty;
        var conversation = try self.snapshotConversationState();
        defer conversation.deinit();
        isolated.adoptConversationState(&conversation);
        try self.copyPendingHostRemindersTo(&isolated);
        return @import("orchestrator.zig").captureRootRequest(&isolated, backing, deps, lifecycle, config, job);
    }

    pub fn clearReviewScope(self: *Agent) void {
        var previous: ?review_scope.Snapshot = null;
        {
            self.review_scope_lock.lockUncancelable(io_mod.getIo());
            defer self.review_scope_lock.unlock(io_mod.getIo());
            previous = self.retained_review_scope;
            self.retained_review_scope = null;
        }
        if (previous) |*snapshot| snapshot.deinit();
    }

    pub fn deinit(self: *Agent, alloc: Allocator) void {
        self.clearHistory(alloc);
        self.history.deinit(alloc);
        self.clearCotReviews();
        self.cot_reviews.deinit(std.heap.c_allocator);
        self.pinned_parts.deinit(reminder_alloc);
        for (self.pending_reminders.items) |item| item.free();
        self.pending_reminders.deinit(reminder_alloc);
        var ids = self.recorded_reminder_ids.keyIterator();
        while (ids.next()) |id| mem_utils.free(reminder_alloc, id.*);
        self.recorded_reminder_ids.deinit(reminder_alloc);
        self.sent_dynamic_tools.deinit(reminder_alloc);
        self.* = undefined;
    }

    /// Records a host reminder for the tail of the next model request; it is
    /// persisted with that turn and repeated byte-identically afterwards.
    /// `text` is the reminder body; the `<system-reminder>` envelope is added
    /// here. Returns false when `id` was already recorded (pending or
    /// delivered) in this process, or is already present in history when
    /// drained. Safe from any thread.
    pub fn recordHostReminder(
        self: *Agent,
        kind: types.HostReminderKind,
        text: []const u8,
        id: []const u8,
    ) Allocator.Error!bool {
        return self.recordHostReminderWithNotice(kind, text, id, null);
    }

    /// `recordHostReminder` plus the one plain sentence the user sees as a
    /// Reminder row when the reminder is delivered and on replay.
    pub fn recordHostReminderWithNotice(
        self: *Agent,
        kind: types.HostReminderKind,
        text: []const u8,
        id: []const u8,
        notice: ?[]const u8,
    ) Allocator.Error!bool {
        const io = io_mod.getIo();
        self.reminder_lock.lockUncancelable(io);
        defer self.reminder_lock.unlock(io);
        if (self.recorded_reminder_ids.contains(id)) return false;
        const owned_id = try mem_utils.dupe(reminder_alloc, id);
        errdefer mem_utils.free(reminder_alloc, owned_id);
        const key = try mem_utils.dupe(reminder_alloc, id);
        errdefer mem_utils.free(reminder_alloc, key);
        const wrapped = try types.hostReminderText(reminder_alloc, text);
        errdefer mem_utils.free(reminder_alloc, wrapped);
        const owned_notice = if (notice) |value| try mem_utils.dupe(reminder_alloc, value) else null;
        errdefer if (owned_notice) |value| mem_utils.free(reminder_alloc, value);
        try self.recorded_reminder_ids.ensureUnusedCapacity(reminder_alloc, 1);
        try self.pending_reminders.append(reminder_alloc, .{ .kind = kind, .id = owned_id, .text = wrapped, .notice = owned_notice });
        self.recorded_reminder_ids.putAssumeCapacityNoClobber(key, {});
        return true;
    }

    /// Queues a receipt-backed reminder, deduping only IDs still pending here.
    /// Its durable owner decides delivery and may requeue after admission clears
    /// this queue. Existing history still suppresses duplicates when drained.
    /// `text` is copied inside the ordinary system-reminder envelope. Thread-safe.
    pub fn queueReceiptHostReminder(
        self: *Agent,
        kind: types.HostReminderKind,
        text: []const u8,
        id: []const u8,
    ) Allocator.Error!bool {
        self.reminder_lock.lockUncancelable(io_mod.getIo());
        defer self.reminder_lock.unlock(io_mod.getIo());
        for (self.pending_reminders.items) |item| {
            if (std.mem.eql(u8, item.id, id)) return false;
        }
        const owned_id = try mem_utils.dupe(reminder_alloc, id);
        errdefer mem_utils.free(reminder_alloc, owned_id);
        const wrapped = try types.hostReminderText(reminder_alloc, text);
        errdefer mem_utils.free(reminder_alloc, wrapped);
        try self.pending_reminders.append(reminder_alloc, .{ .kind = kind, .id = owned_id, .text = wrapped });
        return true;
    }

    /// True once the stable system prefix is pinned for this conversation;
    /// later instruction changes must then be recorded as host reminders.
    pub fn prefixIsPinned(self: *const Agent) bool {
        return self.prefix_pinned.load(.acquire);
    }

    /// Admission preparation copies without consuming: a failed new owner
    /// cannot lose idle host notes. Caller serializes host admissions.
    pub fn copyPendingHostRemindersTo(self: *Agent, target: *Agent) Allocator.Error!void {
        self.reminder_lock.lockUncancelable(io_mod.getIo());
        defer self.reminder_lock.unlock(io_mod.getIo());
        for (self.pending_reminders.items) |item| {
            _ = try target.recordHostReminderWithNotice(item.kind, types.hostReminderBody(item.text), item.id, item.notice);
        }
    }

    /// Completes an admitted copy without consuming notes recorded after its
    /// freeze. Source-to-target lock order matches preparation; no allocation.
    pub fn clearPendingHostRemindersCopiedTo(self: *Agent, target: *Agent) void {
        self.reminder_lock.lockUncancelable(io_mod.getIo());
        defer self.reminder_lock.unlock(io_mod.getIo());
        target.reminder_lock.lockUncancelable(io_mod.getIo());
        defer target.reminder_lock.unlock(io_mod.getIo());
        var index: usize = 0;
        while (index < self.pending_reminders.items.len) {
            if (target.recorded_reminder_ids.contains(self.pending_reminders.items[index].id)) {
                self.pending_reminders.orderedRemove(index).free();
            } else index += 1;
        }
    }

    /// Moves pending reminders into `out` as host-marked user messages whose
    /// bytes live in `arena`, skipping ids already present in history.
    /// Worker thread only.
    pub fn drainHostReminders(
        self: *Agent,
        arena: Allocator,
        out: *std.ArrayList(types.ChatMessage),
    ) Allocator.Error!usize {
        const io = io_mod.getIo();
        self.reminder_lock.lockUncancelable(io);
        defer self.reminder_lock.unlock(io);
        if (self.pending_reminders.items.len == 0) return 0;
        try out.ensureUnusedCapacity(arena, self.pending_reminders.items.len);
        var appended: usize = 0;
        for (self.pending_reminders.items) |item| {
            if (historyHasReminder(self.history.items, item.id)) continue;
            const id = try mem_utils.dupe(arena, item.id);
            const text = try mem_utils.dupe(arena, item.text);
            var message = hostReminderMessage(item.kind, id, text);
            if (item.notice) |notice| message.host_reminder_notice = try mem_utils.dupe(arena, notice);
            out.appendAssumeCapacity(message);
            appended += 1;
        }
        for (self.pending_reminders.items) |item| item.free();
        self.pending_reminders.clearRetainingCapacity();
        return appended;
    }

    /// Returns the pinned stable prefix when it was captured for the same
    /// provider and model; otherwise pins a copy of `built` and returns it.
    /// The returned slice is owned by the agent until the next re-pin.
    pub fn pinStablePrefix(
        self: *Agent,
        alloc: Allocator,
        provider: []const u8,
        model: []const u8,
        built: []const types.ChatMessage,
    ) Allocator.Error![]const types.ChatMessage {
        if (self.pinned_prefix) |*pinned| {
            if (std.mem.eql(u8, pinned.provider, provider) and std.mem.eql(u8, pinned.model, model)) return pinned.messages;
        }
        var next = try PinnedPrefix.init(alloc, provider, model, built);
        errdefer next.deinit();
        const switched_provider_or_model = self.pinned_prefix != null;
        if (self.pinned_prefix) |*old| old.deinit();
        self.pinned_prefix = next;
        self.response_language = null;
        self.clearPinnedParts();
        if (switched_provider_or_model) {
            self.onCompactionBoundary();
        } else {
            self.clearFrozenToolWindow();
        }
        self.prefix_pinned.store(true, .release);
        return self.pinned_prefix.?.messages;
    }

    fn unpinStablePrefix(self: *Agent) void {
        if (self.pinned_prefix) |*pinned| pinned.deinit();
        self.pinned_prefix = null;
        self.response_language = null;
        self.clearPinnedParts();
        self.prefix_pinned.store(false, .release);
    }

    /// Owned copy of the request state that outlives one turn of this
    /// conversation: the pinned prefix and what was already announced or
    /// advertised against it. Root turns run on per-turn agents, so the
    /// committed conversation hands this state from one turn to the next.
    pub const ConversationState = struct {
        pinned_prefix: ?PinnedPrefix = null,
        response_language: ?i18n.Language = null,
        pinned_parts: std.ArrayList(PinnedPart) = .empty,
        sent_dynamic_tools: std.ArrayList(SentDynamicTool) = .empty,
        frozen_tool_window: ?assembly_fingerprint.FrozenToolWindow = null,
        assembly_window_audit: ?assembly_fingerprint.WindowAudit = null,

        pub fn deinit(self: *ConversationState) void {
            if (self.pinned_prefix) |*pinned| pinned.deinit();
            for (self.pinned_parts.items) |part| part.free();
            self.pinned_parts.deinit(reminder_alloc);
            for (self.sent_dynamic_tools.items) |sent| sent.free();
            self.sent_dynamic_tools.deinit(reminder_alloc);
            if (self.frozen_tool_window) |*window| window.deinit();
            if (self.assembly_window_audit) |*audit| audit.deinit();
            self.* = .{};
        }
    };

    /// Copies the conversation-scoped request state. Worker thread only for
    /// a running agent; the caller owns the result.
    pub fn snapshotConversationState(self: *const Agent) Allocator.Error!ConversationState {
        var state: ConversationState = .{
            .response_language = self.response_language,
        };
        errdefer state.deinit();
        if (self.pinned_prefix) |pinned| {
            state.pinned_prefix = try PinnedPrefix.init(pinned.alloc, pinned.provider, pinned.model, pinned.messages);
        }
        try state.pinned_parts.ensureTotalCapacity(reminder_alloc, self.pinned_parts.items.len);
        for (self.pinned_parts.items) |part| state.pinned_parts.appendAssumeCapacity(try part.dupe());
        try state.sent_dynamic_tools.ensureTotalCapacity(reminder_alloc, self.sent_dynamic_tools.items.len);
        for (self.sent_dynamic_tools.items) |sent| state.sent_dynamic_tools.appendAssumeCapacity(try sent.dupe());
        if (self.frozen_tool_window) |*window| state.frozen_tool_window = try window.dupe();
        if (self.assembly_window_audit) |*audit| state.assembly_window_audit = try audit.dupe();
        return state;
    }

    /// Replaces this agent's conversation-scoped request state, taking
    /// ownership of `state` and leaving it empty. Worker thread only.
    pub fn adoptConversationState(self: *Agent, state: *ConversationState) void {
        self.unpinStablePrefix();
        self.clearSentDynamicTools();
        self.clearFrozenToolWindow();
        self.clearAssemblyWindowAudit();
        self.pinned_parts.deinit(reminder_alloc);
        self.sent_dynamic_tools.deinit(reminder_alloc);
        self.pinned_prefix = state.pinned_prefix;
        self.response_language = state.response_language;
        self.pinned_parts = state.pinned_parts;
        self.sent_dynamic_tools = state.sent_dynamic_tools;
        self.frozen_tool_window = state.frozen_tool_window;
        self.assembly_window_audit = state.assembly_window_audit;
        self.prefix_pinned.store(self.pinned_prefix != null, .release);
        state.* = .{};
    }

    /// Returns an owned durable snapshot, independent of this agent. The caller
    /// frees the result with ConversationPins.deinit using the same allocator.
    pub fn snapshotPersistedConversationState(self: *const Agent, alloc: Allocator) Allocator.Error!?types.ConversationPins {
        if (self.pinned_prefix == null and self.sent_dynamic_tools.items.len == 0) return null;
        var pins: types.ConversationPins = .{
            .response_language = self.response_language,
        };
        errdefer pins.deinit(alloc);
        if (self.pinned_prefix) |prefix| {
            const provider = try alloc.dupe(u8, prefix.provider);
            errdefer alloc.free(provider);
            const model = try alloc.dupe(u8, prefix.model);
            errdefer alloc.free(model);
            const messages = try alloc.alloc(?[]const u8, prefix.messages.len);
            var copied: usize = 0;
            errdefer {
                for (messages[0..copied]) |message| if (message) |text| alloc.free(text);
                alloc.free(messages);
            }
            for (prefix.messages, messages) |message, *dest| {
                dest.* = if (message.content) |text| try alloc.dupe(u8, text) else null;
                copied += 1;
            }
            pins.prefix = .{ .provider = provider, .model = model, .messages = messages };
        }
        const parts = try alloc.alloc(types.ConversationPins.Part, self.pinned_parts.items.len);
        var copied_parts: usize = 0;
        errdefer {
            for (parts[0..copied_parts]) |part| {
                alloc.free(part.key);
                alloc.free(part.pinned);
                alloc.free(part.last);
            }
            alloc.free(parts);
        }
        for (self.pinned_parts.items, parts) |part, *dest| {
            const key = try alloc.dupe(u8, part.key);
            errdefer alloc.free(key);
            const pinned = try alloc.dupe(u8, part.pinned);
            errdefer alloc.free(pinned);
            const last = try alloc.dupe(u8, part.last);
            dest.* = .{ .key = key, .pinned = pinned, .last = last };
            copied_parts += 1;
        }
        const tools = try alloc.alloc(types.ConversationPins.DynamicTool, self.sent_dynamic_tools.items.len);
        var copied_tools: usize = 0;
        errdefer {
            for (tools[0..copied_tools]) |tool| {
                alloc.free(tool.name);
                alloc.free(tool.description);
                alloc.free(tool.input_schema_json);
            }
            alloc.free(tools);
        }
        for (self.sent_dynamic_tools.items, tools) |tool, *dest| {
            const name = try alloc.dupe(u8, tool.name);
            errdefer alloc.free(name);
            const description = try alloc.dupe(u8, tool.description);
            errdefer alloc.free(description);
            const schema = try alloc.dupe(u8, tool.input_schema_json);
            dest.* = .{ .name = name, .description = description, .input_schema_json = schema, .mcp_binding = tool.mcp_binding };
            copied_tools += 1;
        }
        pins.parts = parts;
        pins.dynamic_tools = tools;
        return pins;
    }

    /// Restores a durable boundary atomically. Null deliberately clears all
    /// request pins, including when navigating into an unpinned turn.
    pub fn restorePersistedConversationState(self: *Agent, pins: ?types.ConversationPins) !void {
        var state: ConversationState = .{};
        errdefer state.deinit();
        if (pins) |saved| {
            try saved.validate(reminder_alloc);
            // Old prompts with configurable coding guidance cannot be reused.
            // Rebuild the cache prefix on the next request; keep dynamic tools.
            const retired_prompt = for (saved.parts) |part| {
                if (std.mem.eql(u8, part.key, "code_style")) break true;
            } else false;
            const reusable_prefix = if (retired_prompt) null else saved.prefix;
            if (reusable_prefix) |prefix| {
                const provider = try mem_utils.dupe(reminder_alloc, prefix.provider);
                errdefer mem_utils.free(reminder_alloc, provider);
                const model = try mem_utils.dupe(reminder_alloc, prefix.model);
                errdefer mem_utils.free(reminder_alloc, model);
                const messages = try reminder_alloc.alloc(types.ChatMessage, prefix.messages.len);
                var copied: usize = 0;
                errdefer {
                    for (messages[0..copied]) |message| if (message.content) |text| mem_utils.free(reminder_alloc, text);
                    mem_utils.free(reminder_alloc, messages);
                }
                for (prefix.messages, messages) |text, *message| {
                    message.* = .{ .role = .system, .content = if (text) |value| try mem_utils.dupe(reminder_alloc, value) else null };
                    copied += 1;
                }
                state.pinned_prefix = .{ .alloc = reminder_alloc, .provider = provider, .model = model, .messages = messages };
            }
            if (!retired_prompt) {
                state.response_language = saved.response_language;
                try state.pinned_parts.ensureTotalCapacity(reminder_alloc, saved.parts.len);
                for (saved.parts) |part| {
                    state.pinned_parts.appendAssumeCapacity(try (PinnedPart{ .key = @constCast(part.key), .pinned = @constCast(part.pinned), .last = @constCast(part.last) }).dupe());
                }
            }
            try state.sent_dynamic_tools.ensureTotalCapacity(reminder_alloc, saved.dynamic_tools.len);
            for (saved.dynamic_tools) |tool| {
                state.sent_dynamic_tools.appendAssumeCapacity(try (SentDynamicTool{ .name = @constCast(tool.name), .description = @constCast(tool.description), .input_schema_json = @constCast(tool.input_schema_json), .mcp_binding = tool.mcp_binding }).dupe());
            }
        }
        self.adoptConversationState(&state);
    }

    /// Only the selected history tip is authoritative. Never scan past an
    /// unpinned boundary or resurrect pins from an earlier branch.
    pub fn restoreHistoryConversationState(self: *Agent, history: []const types.HistoryTurn) !void {
        const pins = if (history.len == 0) null else switch (history[history.len - 1]) {
            .assistant => |entry| entry.execution.conversation_pins,
            .interrupted => |entry| entry.execution.conversation_pins,
            .compacted_summary => null,
        };
        try self.restorePersistedConversationState(pins);
    }

    fn clearPinnedParts(self: *Agent) void {
        for (self.pinned_parts.items) |part| part.free();
        self.pinned_parts.clearRetainingCapacity();
    }

    pub const ObservedPart = struct {
        /// Bytes captured when the part was first observed for this pin;
        /// borrowed until the next re-pin or history replacement.
        pinned: []const u8,
        /// The previous bytes when changed, copied into the caller's arena.
        previous: ?[]const u8,
    };

    /// Tracks one named context part of the pinned conversation. The first
    /// observation after (re-)pinning captures `current`; later calls return
    /// the previous value when `current` differs and remember `current`.
    /// Worker thread only.
    pub fn observePinnedPart(self: *Agent, arena: Allocator, key: []const u8, current: []const u8) Allocator.Error!ObservedPart {
        for (self.pinned_parts.items) |*part| {
            if (!std.mem.eql(u8, part.key, key)) continue;
            if (std.mem.eql(u8, part.last, current)) return .{ .pinned = part.pinned, .previous = null };
            const previous = try mem_utils.dupe(arena, part.last);
            const next = try mem_utils.dupe(reminder_alloc, current);
            mem_utils.free(reminder_alloc, part.last);
            part.last = next;
            return .{ .pinned = part.pinned, .previous = previous };
        }
        const owned_key = try mem_utils.dupe(reminder_alloc, key);
        errdefer mem_utils.free(reminder_alloc, owned_key);
        const owned_pinned = try mem_utils.dupe(reminder_alloc, current);
        errdefer mem_utils.free(reminder_alloc, owned_pinned);
        const owned_last = try mem_utils.dupe(reminder_alloc, current);
        errdefer mem_utils.free(reminder_alloc, owned_last);
        try self.pinned_parts.append(reminder_alloc, .{ .key = owned_key, .pinned = owned_pinned, .last = owned_last });
        return .{ .pinned = owned_pinned, .previous = null };
    }

    /// Returns true when this turn's reply language needs a reminder. Never
    /// observe live host state here: guidance uses the captured configuration.
    /// A new prefix already has that value.
    pub fn noteResponseLanguage(self: *Agent, language: i18n.Language) bool {
        const previous = self.response_language;
        self.response_language = language;
        return if (previous) |value| value != language else false;
    }

    pub fn startTurn(self: *Agent) void {
        self.fresh = false;
        self.turn_usage = .{};
    }

    pub fn checkpoint(self: *const Agent, alloc: Allocator) checkpoint_codec.Error![]u8 {
        return checkpoint_codec.encode(alloc, self.history.items, self.turn_usage);
    }

    pub fn restoreCheckpoint(
        self: *Agent,
        alloc: Allocator,
        bytes: []const u8,
    ) (checkpoint_codec.Error || error{AgentNotFresh})!void {
        if (!self.fresh or self.history.items.len != 0) {
            return error.AgentNotFresh;
        }
        var decoded = try checkpoint_codec.decode(alloc, bytes);
        defer decoded.deinit(alloc);
        self.restoreHistoryConversationState(decoded.history) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CorruptCheckpoint,
        };
        var previous = self.history;
        self.history = .fromOwnedSlice(decoded.history);
        decoded.history = &.{};
        previous.deinit(alloc);
        self.turn_usage = decoded.usage;
        self.fresh = false;
    }

    pub fn observeUsage(self: *Agent, usage: types.Usage) void {
        addOptional(&self.turn_usage.input_tokens, usage.input_tokens);
        addOptional(&self.turn_usage.output_tokens, usage.output_tokens);
        addOptional(&self.turn_usage.cache_read_tokens, usage.cache_read_tokens);
        addOptional(&self.turn_usage.cache_write_tokens, usage.cache_write_tokens);
        addOptional(&self.turn_usage.reasoning_tokens, usage.reasoning_tokens);
    }

    pub fn appendHistoryEntry(
        self: *Agent,
        alloc: Allocator,
        turn: types.HistoryTurn,
    ) Allocator.Error!void {
        const copy = try types.dupeHistoryTurn(alloc, turn);
        errdefer types.freeHistoryTurn(alloc, copy);
        try self.history.append(alloc, copy);
        self.fresh = false;
    }

    pub fn clearHistory(self: *Agent, alloc: Allocator) void {
        for (self.history.items) |turn| types.freeHistoryTurn(alloc, turn);
        self.history.clearRetainingCapacity();
        // Cleared history no longer resembles the calibrated request.
        self.request_token_calibration = null;
        // A new conversation or compaction checkpoint rebuilds the prefix.
        self.unpinStablePrefix();
        self.clearSentDynamicTools();
        self.clearFrozenToolWindow();
        self.clearAssemblyWindowAudit();
        self.clearReviewScope();
    }

    /// Records the calibration for later turns. An empty or oversized model
    /// id clears instead of storing a value that could never be matched.
    pub fn storeRequestTokenCalibration(
        self: *Agent,
        model: []const u8,
        cost: runtime_prompt_context.RequestTokenCalibration,
    ) void {
        if (model.len == 0 or model.len > max_request_calibration_model_bytes) {
            if (self.request_token_calibration != null)
                otel.log(.warn, "agent", .{}, "dropping request token calibration: unmatchable model id len={d}", .{model.len});
            self.request_token_calibration = null;
            return;
        }
        var state = RequestTokenCalibrationState{ .model_len = model.len, .cost = cost };
        @memcpy(state.model[0..model.len], model);
        self.request_token_calibration = state;
    }

    pub fn snapshotHistory(
        self: *const Agent,
        alloc: Allocator,
    ) Allocator.Error![]types.HistoryTurn {
        const copy = try alloc.alloc(types.HistoryTurn, self.history.items.len);
        var copied: usize = 0;
        errdefer {
            for (copy[0..copied]) |turn| types.freeHistoryTurn(alloc, turn);
            mem_utils.free(alloc, copy);
        }
        for (self.history.items, 0..) |turn, index| {
            copy[index] = try types.dupeHistoryTurn(alloc, turn);
            copied += 1;
        }
        return copy;
    }

    pub fn restoreHistory(
        self: *Agent,
        alloc: Allocator,
        history: []const types.HistoryTurn,
    ) !void {
        var replacement: std.ArrayList(types.HistoryTurn) = .empty;
        errdefer {
            for (replacement.items) |turn| types.freeHistoryTurn(alloc, turn);
            replacement.deinit(alloc);
        }
        try replacement.ensureTotalCapacity(alloc, history.len);
        for (history) |turn| {
            replacement.appendAssumeCapacity(try types.dupeHistoryTurn(alloc, turn));
        }
        try self.restoreHistoryConversationState(history);

        var previous = self.history;
        self.history = replacement;
        for (previous.items) |turn| types.freeHistoryTurn(alloc, turn);
        previous.deinit(alloc);
        // Replaced history no longer resembles the calibrated request.
        self.request_token_calibration = null;
        self.fresh = false;
    }

    /// Appends every dynamic tool already sent in this conversation that
    /// `out` does not list yet, copied into `arena`, in first-sent order.
    pub fn appendSentDynamicTools(
        self: *const Agent,
        arena: Allocator,
        out: *std.ArrayList(stream_provider.DynamicFunctionTool),
    ) !void {
        outer: for (self.sent_dynamic_tools.items) |sent| {
            for (out.items) |tool| {
                if (std.mem.eql(u8, tool.name, sent.name)) continue :outer;
            }
            try out.append(arena, .{
                .name = try mem_utils.dupe(arena, sent.name),
                .description = try mem_utils.dupe(arena, sent.description),
                .input_schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, sent.input_schema_json, .{}),
                .mcp_binding = sent.mcp_binding,
            });
        }
    }

    /// Records `tools` as the definitions sent in this conversation. Entries
    /// whose name, binding, and description are unchanged are not copied
    /// again. Worker thread only.
    pub fn rememberSentDynamicTools(
        self: *Agent,
        tools: []const stream_provider.DynamicFunctionTool,
    ) Allocator.Error!void {
        for (tools, 0..) |tool, index| {
            if (index < self.sent_dynamic_tools.items.len) {
                const sent = self.sent_dynamic_tools.items[index];
                if (std.mem.eql(u8, sent.name, tool.name) and
                    std.meta.eql(sent.mcp_binding, tool.mcp_binding) and
                    std.mem.eql(u8, sent.description, tool.description)) continue;
            }
            const next = try SentDynamicTool.init(tool);
            if (index < self.sent_dynamic_tools.items.len) {
                self.sent_dynamic_tools.items[index].free();
                self.sent_dynamic_tools.items[index] = next;
            } else {
                errdefer next.free();
                try self.sent_dynamic_tools.append(reminder_alloc, next);
            }
        }
        while (self.sent_dynamic_tools.items.len > tools.len) self.sent_dynamic_tools.pop().?.free();
    }

    fn clearSentDynamicTools(self: *Agent) void {
        for (self.sent_dynamic_tools.items) |sent| sent.free();
        self.sent_dynamic_tools.clearRetainingCapacity();
    }

    pub fn clearFrozenToolWindow(self: *Agent) void {
        if (self.frozen_tool_window) |*window| window.deinit();
        self.frozen_tool_window = null;
    }

    pub fn clearAssemblyWindowAudit(self: *Agent) void {
        if (self.assembly_window_audit) |*audit| audit.deinit();
        self.assembly_window_audit = null;
    }

    /// Unfreezes the compaction window's tool declarations at a genuine
    /// compaction boundary so the post-compaction request can refresh wire
    /// declarations cleanly while `assembly_window_audit` records the reset.
    pub fn onCompactionBoundary(self: *Agent) void {
        self.clearFrozenToolWindow();
        self.clearSentDynamicTools();
    }

    pub fn isToolWindowFrozen(self: *const Agent) bool {
        return self.frozen_tool_window != null;
    }

    pub fn hasWindowMismatch(self: *const Agent, key: assembly_fingerprint.WindowKey) bool {
        if (self.frozen_tool_window) |*window| {
            if (!window.matchesKey(key)) return true;
        }
        if (self.assembly_window_audit) |*audit| {
            if (!audit.matchesKey(key)) return true;
        }
        return false;
    }

    pub fn frozenToolWindowFor(
        self: *const Agent,
        key: assembly_fingerprint.WindowKey,
    ) ?*const assembly_fingerprint.FrozenToolWindow {
        if (self.frozen_tool_window) |*window| {
            if (window.matchesKey(key)) return window;
        }
        return null;
    }

    /// Captures the first-request wire `tools[]` declarations for `key` if not
    /// already frozen for this compaction window.
    pub fn ensureFrozenToolWindow(
        self: *Agent,
        key: assembly_fingerprint.WindowKey,
        tools: stream_provider.ToolSelection,
    ) Allocator.Error!void {
        if (self.frozen_tool_window) |*existing| {
            if (existing.matchesKey(key)) return;
        }
        var next = try assembly_fingerprint.FrozenToolWindow.init(key, tools);
        errdefer next.deinit();
        self.clearFrozenToolWindow();
        self.frozen_tool_window = next;
    }

    /// Computes and audits the deterministic 16-hex SHA-256
    /// `assembly-fingerprint` for `request` against the active compaction
    /// window baseline.
    pub fn observeAssemblyFingerprint(
        self: *Agent,
        alloc: Allocator,
        key: assembly_fingerprint.WindowKey,
        request: stream_provider.RequestData,
        trace_ctx: otel.Context,
    ) Allocator.Error!assembly_fingerprint.AuditObservation {
        const fp = try assembly_fingerprint.compute(alloc, request);
        const tools_baseline_eligible = request.tool_choice != .none and request.vision_mode != .required;
        return assembly_fingerprint.WindowAudit.observe(&self.assembly_window_audit, key, fp, tools_baseline_eligible, trace_ctx);
    }

    pub fn noteFrozenMutationSuppressed(self: *Agent) void {
        if (self.assembly_window_audit) |*audit| {
            audit.frozen_mutations_suppressed += 1;
        }
    }

    pub fn recordDeferredTools(
        self: *Agent,
        scratch: Allocator,
        names: []const []const u8,
    ) Allocator.Error![]const []const u8 {
        if (self.assembly_window_audit) |*audit| {
            return audit.recordDeferredTools(scratch, names);
        }
        return &.{};
    }

    pub fn lastAssemblyFingerprint(self: *const Agent) ?assembly_fingerprint.AssemblyFingerprint {
        if (self.assembly_window_audit) |audit| return audit.last;
        return null;
    }
};

/// Reminder storage outlives any request arena; it is process-global like the
/// rest of the session runtime's long-lived buffers.
const reminder_alloc = std.heap.c_allocator;

const SentDynamicTool = struct {
    name: []u8,
    description: []u8,
    input_schema_json: []u8,
    mcp_binding: ?types.McpToolBinding,

    fn init(tool: stream_provider.DynamicFunctionTool) Allocator.Error!SentDynamicTool {
        const name = try mem_utils.dupe(reminder_alloc, tool.name);
        errdefer mem_utils.free(reminder_alloc, name);
        const description = try mem_utils.dupe(reminder_alloc, tool.description);
        errdefer mem_utils.free(reminder_alloc, description);
        const schema = try std.json.Stringify.valueAlloc(reminder_alloc, tool.input_schema, .{});
        return .{ .name = name, .description = description, .input_schema_json = schema, .mcp_binding = tool.mcp_binding };
    }

    fn free(self: SentDynamicTool) void {
        mem_utils.free(reminder_alloc, self.name);
        mem_utils.free(reminder_alloc, self.description);
        mem_utils.free(reminder_alloc, self.input_schema_json);
    }

    fn dupe(self: SentDynamicTool) Allocator.Error!SentDynamicTool {
        const name = try mem_utils.dupe(reminder_alloc, self.name);
        errdefer mem_utils.free(reminder_alloc, name);
        const description = try mem_utils.dupe(reminder_alloc, self.description);
        errdefer mem_utils.free(reminder_alloc, description);
        const schema = try mem_utils.dupe(reminder_alloc, self.input_schema_json);
        return .{ .name = name, .description = description, .input_schema_json = schema, .mcp_binding = self.mcp_binding };
    }
};

const PinnedPart = struct {
    key: []u8,
    pinned: []u8,
    last: []u8,

    fn free(self: PinnedPart) void {
        mem_utils.free(reminder_alloc, self.key);
        mem_utils.free(reminder_alloc, self.pinned);
        mem_utils.free(reminder_alloc, self.last);
    }

    fn dupe(self: PinnedPart) Allocator.Error!PinnedPart {
        const key = try mem_utils.dupe(reminder_alloc, self.key);
        errdefer mem_utils.free(reminder_alloc, key);
        const pinned = try mem_utils.dupe(reminder_alloc, self.pinned);
        errdefer mem_utils.free(reminder_alloc, pinned);
        const last = try mem_utils.dupe(reminder_alloc, self.last);
        return .{ .key = key, .pinned = pinned, .last = last };
    }
};

const PendingHostReminder = struct {
    kind: types.HostReminderKind,
    id: []u8,
    /// Wrapped model-visible bytes.
    text: []u8,
    /// User-visible Reminder row text, if any.
    notice: ?[]u8 = null,

    fn free(self: PendingHostReminder) void {
        mem_utils.free(reminder_alloc, self.id);
        mem_utils.free(reminder_alloc, self.text);
        if (self.notice) |notice| mem_utils.free(reminder_alloc, notice);
    }
};

/// The ordinary user-role message carrying one host reminder. Borrows both
/// strings; `text` must already carry the `<system-reminder>` envelope.
pub fn hostReminderMessage(kind: types.HostReminderKind, id: []const u8, text: []const u8) types.ChatMessage {
    return .{
        .role = .user,
        .content = text,
        .created_at_ms = io_mod.milliTimestamp(),
        .host_continuation = true,
        .host_reminder = .{ .kind = kind, .id = id },
    };
}

fn historyHasReminder(history: []const types.HistoryTurn, id: []const u8) bool {
    for (history) |turn| {
        const steering = switch (turn) {
            .assistant => |entry| entry.execution.steering,
            .interrupted => |entry| entry.execution.steering,
            .compacted_summary => continue,
        };
        for (steering) |item| {
            const meta = item.host_reminder orelse continue;
            if (std.mem.eql(u8, meta.id, id)) return true;
        }
    }
    return false;
}

const PinnedPrefix = struct {
    alloc: Allocator,
    provider: []u8,
    model: []u8,
    messages: []types.ChatMessage,

    fn init(alloc: Allocator, provider: []const u8, model: []const u8, built: []const types.ChatMessage) Allocator.Error!PinnedPrefix {
        const owned_provider = try mem_utils.dupe(alloc, provider);
        errdefer mem_utils.free(alloc, owned_provider);
        const owned_model = try mem_utils.dupe(alloc, model);
        errdefer mem_utils.free(alloc, owned_model);
        const messages = try alloc.alloc(types.ChatMessage, built.len);
        var copied: usize = 0;
        errdefer {
            for (messages[0..copied]) |message| if (message.content) |content| mem_utils.free(alloc, content);
            mem_utils.free(alloc, messages);
        }
        for (built, messages) |source, *dest| {
            std.debug.assert(source.role == .system);
            dest.* = .{ .role = source.role, .content = if (source.content) |content| try mem_utils.dupe(alloc, content) else null };
            copied += 1;
        }
        return .{ .alloc = alloc, .provider = owned_provider, .model = owned_model, .messages = messages };
    }

    fn deinit(self: *PinnedPrefix) void {
        for (self.messages) |message| if (message.content) |content| mem_utils.free(self.alloc, content);
        mem_utils.free(self.alloc, self.messages);
        mem_utils.free(self.alloc, self.provider);
        mem_utils.free(self.alloc, self.model);
    }
};

const max_request_calibration_model_bytes: usize = 128;

pub const RequestTokenCalibrationState = struct {
    model: [max_request_calibration_model_bytes]u8 = undefined,
    model_len: usize = 0,
    cost: runtime_prompt_context.RequestTokenCalibration = .{
        .request = .{ .serialized_bytes = 0, .text_tokens = 0, .estimated_input_tokens = 0 },
        .exact_input_tokens = 0,
    },

    pub fn modelSlice(self: *const RequestTokenCalibrationState) []const u8 {
        return self.model[0..self.model_len];
    }
};

fn addOptional(total: *?u64, value: ?u64) void {
    const amount = value orelse return;
    total.* = std.math.add(u64, total.* orelse 0, amount) catch std.math.maxInt(u64);
}

test "Agent cot_review audit ownership is independent of the history allocator" {
    const alloc = std.testing.allocator;
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    try agent.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("Continue working.") },
        .assistant = @constCast("Working."),
    } });
    const expected: types.CotReview = .{
        .signals = .{ .conflict = 0.9, .overthinking = 0.2 },
        .problems = &.{
            .{ .type = .premature_stop, .quote = "Stop working", .evidence = "The task remains actionable." },
            .{ .type = .scope_substitution, .quote = "Only describe the fix", .evidence = "The user asked to implement it." },
        },
        .original_reasoning = "Stop working. Only describe the fix.",
        .revised_reasoning = "Implement the requested fix.",
    };
    {
        var source = std.heap.ArenaAllocator.init(alloc);
        defer source.deinit();
        const borrowed = try types.dupeCotReview(source.allocator(), expected);
        try agent.recordCotReview(&.{}, borrowed);
    }
    try std.testing.expectEqualDeep(expected, agent.cot_reviews.items[0].review);

    // Recovery may borrow the current audit lane while replacing its records.
    try agent.restoreCotReviews(agent.cot_reviews.items);
    try std.testing.expectEqual(@as(usize, 1), agent.cot_reviews.items.len);
    try std.testing.expectEqualDeep(expected, agent.cot_reviews.items[0].review);
    agent.clearCotReviews();
    try std.testing.expectEqual(@as(usize, 0), agent.cot_reviews.items.len);

    // Reuse the audit list, then release it separately from test-owned history.
    try agent.restoreCotReviews(&.{.{ .review = expected, .created_at_ms = 123 }});
    try std.testing.expectEqualDeep(expected, agent.cot_reviews.items[0].review);
    try std.testing.expectEqual(@as(?i64, 123), agent.cot_reviews.items[0].created_at_ms);
}

test "Agent history restore is transactional" {
    const alloc = std.testing.allocator;
    var agent: Agent = .{};
    defer agent.deinit(alloc);

    try agent.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("old") },
        .assistant = @constCast("answer"),
    } });
    const replacement = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("new") },
        .assistant = @constCast("response"),
    } }};
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        agent.restoreHistory(failing.allocator(), &replacement),
    );
    try std.testing.expectEqual(@as(usize, 1), agent.history.items.len);
    try std.testing.expectEqualStrings("old", agent.history.items[0].assistant.user.text);

    try agent.restoreHistory(alloc, &replacement);
    try std.testing.expectEqualStrings("new", agent.history.items[0].assistant.user.text);
}

test "Agent checkpoint consumes freshness with populated or empty history" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |populated| {
        var source: Agent = .{};
        defer source.deinit(alloc);
        if (populated) try source.appendHistoryEntry(alloc, .{ .assistant = .{
            .user = .{ .text = @constCast("before") },
            .assistant = @constCast("after"),
        } });
        const bytes = try source.checkpoint(alloc);
        defer alloc.free(bytes);

        var restored: Agent = .{};
        defer restored.deinit(alloc);
        try restored.restoreCheckpoint(alloc, bytes);
        try std.testing.expectEqual(@as(usize, if (populated) 1 else 0), restored.history.items.len);
        if (populated) try std.testing.expectEqualStrings("before", restored.history.items[0].assistant.user.text);
        try std.testing.expectError(error.AgentNotFresh, restored.restoreCheckpoint(alloc, bytes));
    }
}

test "Agent checkpoint restores exact prefix overlays code prompt and advertised tools" {
    const alloc = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var source: Agent = .{};
    defer source.deinit(alloc);
    _ = try source.pinStablePrefix(alloc, "provider", "model", &.{
        .{ .role = .system, .content = "stable\nmethodology\x00bytes" },
        .{ .role = .system, .content = null },
        .{ .role = .system, .content = "" },
    });
    _ = try source.observePinnedPart(arena, "runtime_overlay", "registry before");
    _ = try source.observePinnedPart(arena, "runtime_overlay", "registry last delivered");
    _ = try source.observePinnedPart(arena, "code_mode_prompt", "JavaScript prompt and original schemas");
    _ = try source.observePinnedPart(arena, "code_mode_prompt", "Lua prompt and current schemas");
    try std.testing.expect(!source.noteResponseLanguage(.en));
    try std.testing.expect(source.noteResponseLanguage(.zh));
    var schema = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"string\"}}}", .{});
    defer schema.deinit();
    try source.rememberSentDynamicTools(&.{.{
        .name = "mcp_echo",
        .description = "Exact tool description",
        .input_schema = schema.value,
        .mcp_binding = .{ .runtime_generation = 2, .connection_generation = 3, .catalog_generation = 4, .auth_generation = 5, .authority_id = 6 },
    }});
    const saved = (try source.snapshotPersistedConversationState(alloc)).?;
    defer saved.deinit(alloc);
    try source.appendHistoryEntry(alloc, .{ .interrupted = .{
        .user = .{ .text = @constCast("request") },
        .assistant = @constCast("partial"),
        .execution = .{ .conversation_pins = saved },
    } });
    const bytes = try source.checkpoint(alloc);
    defer alloc.free(bytes);
    source.clearHistory(alloc);

    var restored: Agent = .{};
    defer restored.deinit(alloc);
    try restored.restoreCheckpoint(alloc, bytes);
    const pinned = try restored.pinStablePrefix(alloc, "provider", "model", &.{.{ .role = .system, .content = "rebuilt, must not replace" }});
    try std.testing.expectEqual(@as(usize, 3), pinned.len);
    try std.testing.expectEqualStrings("stable\nmethodology\x00bytes", pinned[0].content.?);
    try std.testing.expect(pinned[1].content == null);
    try std.testing.expectEqualStrings("", pinned[2].content.?);
    const observed = try restored.observePinnedPart(arena, "runtime_overlay", "registry now");
    try std.testing.expectEqualStrings("registry before", observed.pinned);
    try std.testing.expectEqualStrings("registry last delivered", observed.previous.?);
    const code = try restored.observePinnedPart(arena, "code_mode_prompt", "Lua prompt and current schemas");
    try std.testing.expectEqualStrings("JavaScript prompt and original schemas", code.pinned);
    try std.testing.expect(code.previous == null);
    try std.testing.expect(!restored.noteResponseLanguage(.zh));
    var tools: std.ArrayList(stream_provider.DynamicFunctionTool) = .empty;
    try restored.appendSentDynamicTools(arena, &tools);
    try std.testing.expectEqual(@as(usize, 1), tools.items.len);
    try std.testing.expectEqualStrings("mcp_echo", tools.items[0].name);
    try std.testing.expectEqualStrings("Exact tool description", tools.items[0].description);
    try std.testing.expectEqual(@as(u64, 6), tools.items[0].mcp_binding.?.authority_id);
    try std.testing.expectEqualStrings("string", tools.items[0].input_schema.object.get("properties").?.object.get("value").?.object.get("type").?.string);
}

test "Agent history navigation restores only selected tip and repins provider or model switches" {
    const alloc = std.testing.allocator;
    const pins: types.ConversationPins = .{
        .prefix = .{ .provider = "provider", .model = "model", .messages = &.{"branch system"} },
        .response_language = .en,
        .parts = &.{
            .{ .key = "project_context", .pinned = "first", .last = "last" },
            .{ .key = "code_mode_prompt", .pinned = "Python prompt", .last = "Lua prompt" },
        },
    };
    const pinned_turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("request") },
        .assistant = @constCast("answer"),
        .execution = .{ .conversation_pins = pins },
    } };
    const unpinned_turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("unpinned") }, .assistant = @constCast("answer") } };
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    try agent.restoreHistory(alloc, &.{pinned_turn});
    try std.testing.expect(agent.prefixIsPinned());
    try agent.restoreHistory(alloc, &.{ pinned_turn, unpinned_turn });
    try std.testing.expect(!agent.prefixIsPinned());
    try std.testing.expectEqual(@as(usize, 0), agent.pinned_parts.items.len);
    try agent.restoreHistory(alloc, &.{pinned_turn});
    _ = try agent.pinStablePrefix(alloc, "other-provider", "model", &.{.{ .role = .system, .content = "new provider prefix" }});
    try std.testing.expectEqual(@as(usize, 0), agent.pinned_parts.items.len);
    try agent.restoreHistory(alloc, &.{pinned_turn});
    const switched = try agent.pinStablePrefix(alloc, "provider", "other-model", &.{.{ .role = .system, .content = "new model prefix" }});
    try std.testing.expectEqualStrings("new model prefix", switched[0].content.?);
    try std.testing.expect(agent.response_language == null);
    try agent.restoreHistory(alloc, &.{});
    try std.testing.expect(!agent.prefixIsPinned());
}

test "Agent receipt reminder requeues exactly once after interrupted admission" {
    const alloc = std.testing.allocator;
    var canonical: Agent = .{};
    defer canonical.deinit(alloc);
    const id = "dream:receipt:interrupted";
    const body = "Implement the confirmed decisions.";
    try std.testing.expect(try canonical.queueReceiptHostReminder(.dream, body, id));
    try std.testing.expect(!try canonical.queueReceiptHostReminder(.dream, body, id));
    {
        var interrupted: Agent = .{};
        defer interrupted.deinit(alloc);
        try canonical.copyPendingHostRemindersTo(&interrupted);
        try canonical.copyPendingHostRemindersTo(&interrupted);
        canonical.clearPendingHostRemindersCopiedTo(&interrupted);
    }
    try std.testing.expect(try canonical.queueReceiptHostReminder(.dream, body, id));
    var admitted: Agent = .{};
    defer admitted.deinit(alloc);
    try canonical.copyPendingHostRemindersTo(&admitted);
    try canonical.copyPendingHostRemindersTo(&admitted);
    canonical.clearPendingHostRemindersCopiedTo(&admitted);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    try std.testing.expectEqual(@as(usize, 1), try admitted.drainHostReminders(arena.allocator(), &messages));
    try std.testing.expectEqualStrings(id, messages.items[0].host_reminder.?.id);
    try std.testing.expectEqual(types.HostReminderKind.dream, messages.items[0].host_reminder.?.kind);
    try std.testing.expectEqualStrings(body, types.hostReminderBody(messages.items[0].content.?));
    try std.testing.expectEqual(@as(usize, 0), try admitted.drainHostReminders(arena.allocator(), &messages));
}

test "review_scope Snapshot shares immutable payload via atomic reference counting" {
    const alloc = std.testing.allocator;
    var original = try review_scope.Snapshot.init(alloc, stream_provider.unavailable_provider, .{ .direct = .{ .secret_bytes = "secret" } }, "session-1", .{
        .model = "test-model",
        .instructions = &.{.{ .role = .system, .content = "system prompt" }},
        .messages = &.{.{ .role = .user, .content = "hello world" }},
        .tool_choice = .auto,
        .provider_options = .{},
    });
    var retained = original.retain();
    var duped = try original.dupe();
    var extended = original.retain();
    try extended.appendMessages(&.{.{ .role = .assistant, .content = "appended reply" }});

    // retain() shares all pointers with zero allocation.
    try std.testing.expectEqual(original.data.messages.ptr, retained.data.messages.ptr);
    try std.testing.expectEqual(original.data.instructions.ptr, retained.data.instructions.ptr);
    // dupe() shares immutable payload content while giving a distinct messages slice header.
    try std.testing.expect(original.data.messages.ptr != duped.data.messages.ptr);
    try std.testing.expectEqual(original.data.messages[0].content.?.ptr, duped.data.messages[0].content.?.ptr);
    try std.testing.expectEqual(original.data.instructions.ptr, duped.data.instructions.ptr);
    // appendMessages() preserves prefix pointers without mutating sibling handles.
    try std.testing.expectEqual(@as(usize, 1), original.data.messages.len);
    try std.testing.expectEqual(@as(usize, 2), extended.data.messages.len);
    try std.testing.expectEqual(original.data.messages[0].content.?.ptr, extended.data.messages[0].content.?.ptr);

    // Releasing original first keeps all retained, duped, and extended handles valid.
    original.deinit();
    try std.testing.expectEqualStrings("hello world", retained.data.messages[0].content.?);
    try std.testing.expectEqualStrings("hello world", duped.data.messages[0].content.?);
    try std.testing.expectEqualStrings("appended reply", extended.data.messages[1].content.?);

    retained.deinit();
    duped.deinit();
    extended.deinit();
}

test "review_scope Snapshot aliases stored tool preview into copied message content" {
    const alloc = std.testing.allocator;
    const preview = "first lines of stored output";
    const full_content = "Stored result (handle=res-1):\n" ++ preview ++ "\nUse read_tool_result.";
    var snapshot = try review_scope.Snapshot.init(alloc, stream_provider.unavailable_provider, .host_managed, "session-preview", .{
        .model = "test-model",
        .instructions = &.{.{ .role = .system, .content = "system" }},
        .messages = &.{.{
            .role = .tool,
            .tool_call_id = "call-1",
            .tool_name = "read_file",
            .content = full_content,
            .tool_result_memory = .{
                .output_handle = "res-1",
                .preview = preview,
                .output_bytes = 4096,
                .stored_output_bytes = 4096,
                .truncated = true,
            },
        }},
        .tool_choice = .auto,
        .provider_options = .{},
    });
    defer snapshot.deinit();

    const msg = snapshot.data.messages[0];
    const copied_content = msg.content.?;
    const copied_preview = msg.tool_result_memory.?.preview.?;
    try std.testing.expectEqualStrings(full_content, copied_content);
    try std.testing.expectEqualStrings(preview, copied_preview);
    const base = @intFromPtr(copied_content.ptr);
    const ptr = @intFromPtr(copied_preview.ptr);
    try std.testing.expect(ptr >= base and ptr + copied_preview.len <= base + copied_content.len);
}

const CountingAllocator = struct {
    child: Allocator,
    alloc_count: usize = 0,
    bytes_allocated: usize = 0,

    fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.alloc_count += 1;
        self.bytes_allocated += len;
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) self.bytes_allocated += new_len - memory.len;
        return true;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) self.bytes_allocated += new_len - memory.len;
        return ptr;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "Agent retainReviewScope shares prefix pointers across steps and skips allocation on equal-length retry" {
    const alloc = std.testing.allocator;
    var counting: CountingAllocator = .{ .child = alloc };
    var agent: Agent = .{};
    defer agent.deinit(alloc);

    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "system prompt" }};
    const model_tool_schema = @import("../../tooling/model_tool_schema.zig");
    const tool_props = [_]model_tool_schema.Property{
        .{ .name = "path", .description = "File path to read", .json_type = .string },
    };
    const advertised_functions = [_]model_tool_schema.FunctionSchema{.{
        .name = "read_file",
        .description = "Read a file from disk",
        .input_schema = .{ .properties = &tool_props, .required = &.{"path"} },
    }};
    const tools: stream_provider.ToolSelection = .{
        .advertised_names = &.{"read_file"},
        .advertised_functions = &advertised_functions,
    };
    const cred: stream_provider.CredentialLease = .{ .direct = .{ .secret_bytes = "secret", .source = .configured } };

    const step1_msgs = [_]types.ChatMessage{.{ .role = .user, .content = "step 1 user" }};
    const step1_data: stream_provider.RequestData = .{
        .model = "test-model",
        .instructions = &instructions,
        .messages = &step1_msgs,
        .tools = tools,
        .tool_choice = .auto,
        .provider_options = .{},
    };
    const fp1 = try assembly_fingerprint.compute(alloc, step1_data);
    try agent.retainReviewScopeWithAllocator(counting.allocator(), stream_provider.unavailable_provider, cred, "session-1", step1_data, fp1);

    var snap1 = (try agent.review_snapshot()).?;
    defer snap1.deinit();
    try std.testing.expectEqual(@as(usize, 1), snap1.data.messages.len);

    // Retry with identical message count must perform zero allocations.
    const allocs_before_retry = counting.alloc_count;
    const bytes_before_retry = counting.bytes_allocated;
    try agent.retainReviewScopeWithAllocator(counting.allocator(), stream_provider.unavailable_provider, cred, "session-1", step1_data, fp1);
    try std.testing.expectEqual(allocs_before_retry, counting.alloc_count);
    try std.testing.expectEqual(bytes_before_retry, counting.bytes_allocated);

    // Step 2 appends two messages: instructions, tool schemas, and step 1 message content pointers are shared.
    const step2_msgs = [_]types.ChatMessage{
        .{ .role = .user, .content = "step 1 user" },
        .{ .role = .assistant, .content = "step 1 reply" },
        .{ .role = .user, .content = "step 2 user" },
    };
    const step2_data: stream_provider.RequestData = .{
        .model = "test-model",
        .instructions = &instructions,
        .messages = &step2_msgs,
        .tools = tools,
        .tool_choice = .auto,
        .provider_options = .{},
    };
    const fp2 = try assembly_fingerprint.compute(alloc, step2_data);
    try agent.retainReviewScopeWithAllocator(counting.allocator(), stream_provider.unavailable_provider, cred, "session-1", step2_data, fp2);

    var snap2 = (try agent.review_snapshot()).?;
    defer snap2.deinit();
    try std.testing.expectEqual(@as(usize, 3), snap2.data.messages.len);
    try std.testing.expectEqual(snap1.data.instructions.ptr, snap2.data.instructions.ptr);
    try std.testing.expectEqual(snap1.data.tools.advertised_functions.ptr, snap2.data.tools.advertised_functions.ptr);
    try std.testing.expectEqual(snap1.data.messages[0].content.?.ptr, snap2.data.messages[0].content.?.ptr);
    try std.testing.expectEqualStrings("step 1 reply", snap2.data.messages[1].content.?);
    try std.testing.expectEqualStrings("step 2 user", snap2.data.messages[2].content.?);

    // Sibling handle snap1 remains completely intact with its original length.
    try std.testing.expectEqual(@as(usize, 1), snap1.data.messages.len);
    try std.testing.expectEqualStrings("step 1 user", snap1.data.messages[0].content.?);

    // Clear retained scope while sibling handles are still alive; handles stay valid until deinit.
    agent.clearReviewScope();
    try std.testing.expectEqualStrings("step 1 user", snap1.data.messages[0].content.?);
    try std.testing.expectEqualStrings("step 2 user", snap2.data.messages[2].content.?);
}

test "Agent retainReviewScope falls back to fresh Snapshot on prefix or config changes" {
    const alloc = std.testing.allocator;
    var agent: Agent = .{};
    defer agent.deinit(alloc);

    const instructions_a = [_]types.ChatMessage{.{ .role = .system, .content = "system A" }};
    const instructions_b = [_]types.ChatMessage{.{ .role = .system, .content = "system B" }};
    const tools_a: stream_provider.ToolSelection = .{
        .advertised_names = &.{"read_file"},
        .advertised_functions = &.{.{ .name = "read_file", .description = "Read file v1" }},
    };
    const tools_b: stream_provider.ToolSelection = .{
        .advertised_names = &.{"read_file"},
        .advertised_functions = &.{.{ .name = "read_file", .description = "Read file v2" }},
    };
    const cred_a: stream_provider.CredentialLease = .{ .direct = .{ .secret_bytes = "secret-a", .source = .configured } };
    const cred_b: stream_provider.CredentialLease = .{ .direct = .{ .secret_bytes = "secret-b", .source = .configured } };

    const base_msgs = [_]types.ChatMessage{
        .{ .role = .user, .content = "original question" },
        .{ .role = .tool, .tool_call_id = "call-1", .tool_name = "read_file", .content = "full file output" },
    };
    const base_data: stream_provider.RequestData = .{
        .model = "model-a",
        .instructions = &instructions_a,
        .messages = &base_msgs,
        .tools = tools_a,
        .tool_choice = .auto,
        .provider_options = .{},
    };
    const base_fp = try assembly_fingerprint.compute(alloc, base_data);

    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", base_data, base_fp);
    var baseline = (try agent.review_snapshot()).?;
    defer baseline.deinit();

    // 1. Read supersession rewrites an earlier tool message in place without shrinking length.
    const superseded_msgs = [_]types.ChatMessage{
        .{ .role = .user, .content = "original question" },
        .{ .role = .tool, .tool_call_id = "call-1", .tool_name = "read_file", .content = "[superseded]" },
        .{ .role = .user, .content = "next step" },
    };
    var superseded_data = base_data;
    superseded_data.messages = &superseded_msgs;
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", superseded_data, base_fp);
    {
        var after = (try agent.review_snapshot()).?;
        defer after.deinit();
        try std.testing.expect(after.data.instructions.ptr != baseline.data.instructions.ptr);
        try std.testing.expectEqualStrings("[superseded]", after.data.messages[1].content.?);
        // Baseline sibling handle still sees the original un-superseded output.
        try std.testing.expectEqualStrings("full file output", baseline.data.messages[1].content.?);
    }

    // 2. Compaction shrinks message count.
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", base_data, base_fp);
    const compacted_msgs = [_]types.ChatMessage{.{ .role = .user, .content = "compacted summary" }};
    var compacted_data = base_data;
    compacted_data.messages = &compacted_msgs;
    var before_compact = (try agent.review_snapshot()).?;
    defer before_compact.deinit();
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", compacted_data, base_fp);
    {
        var after = (try agent.review_snapshot()).?;
        defer after.deinit();
        try std.testing.expect(after.data.instructions.ptr != before_compact.data.instructions.ptr);
        try std.testing.expectEqual(@as(usize, 1), after.data.messages.len);
        try std.testing.expectEqualStrings("compacted summary", after.data.messages[0].content.?);
    }

    // 3. Model switch invalidates reuse.
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", base_data, base_fp);
    var before_model = (try agent.review_snapshot()).?;
    defer before_model.deinit();
    var model_b_data = base_data;
    model_b_data.model = "model-b";
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", model_b_data, base_fp);
    {
        var after = (try agent.review_snapshot()).?;
        defer after.deinit();
        try std.testing.expect(after.data.instructions.ptr != before_model.data.instructions.ptr);
        try std.testing.expectEqualStrings("model-b", after.data.model);
    }

    // 4. Credential change invalidates reuse.
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", base_data, base_fp);
    var before_cred = (try agent.review_snapshot()).?;
    defer before_cred.deinit();
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_b, "sess-1", base_data, base_fp);
    {
        var after = (try agent.review_snapshot()).?;
        defer after.deinit();
        try std.testing.expect(after.data.instructions.ptr != before_cred.data.instructions.ptr);
        try std.testing.expectEqualStrings("secret-b", after.credential.direct.secret_bytes);
    }

    // 5. Instruction change invalidates reuse (with fingerprint and without fingerprint).
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", base_data, base_fp);
    var before_inst = (try agent.review_snapshot()).?;
    defer before_inst.deinit();
    var inst_b_data = base_data;
    inst_b_data.instructions = &instructions_b;
    const inst_b_fp = try assembly_fingerprint.compute(alloc, inst_b_data);
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", inst_b_data, inst_b_fp);
    {
        var after = (try agent.review_snapshot()).?;
        defer after.deinit();
        try std.testing.expect(after.data.instructions.ptr != before_inst.data.instructions.ptr);
        try std.testing.expectEqualStrings("system B", after.data.instructions[0].content.?);
    }

    // 6. Tool schema change invalidates reuse (both with fingerprint and with null structural comparison).
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", base_data, null);
    var before_tools = (try agent.review_snapshot()).?;
    defer before_tools.deinit();
    var tools_b_data = base_data;
    tools_b_data.tools = tools_b;
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", tools_b_data, null);
    {
        var after = (try agent.review_snapshot()).?;
        defer after.deinit();
        try std.testing.expect(after.data.tools.advertised_functions.ptr != before_tools.data.tools.advertised_functions.ptr);
        try std.testing.expectEqualStrings("Read file v2", after.data.tools.advertised_functions[0].description);
    }

    // 7. Provider name, session_id, and request option changes invalidate reuse.
    var alt_provider = stream_provider.unavailable_provider;
    alt_provider.name = "other-provider";
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", base_data, base_fp);
    var before_provider = (try agent.review_snapshot()).?;
    defer before_provider.deinit();
    try agent.retainReviewScopeWithAllocator(alloc, alt_provider, cred_a, "sess-1", base_data, base_fp);
    {
        var after = (try agent.review_snapshot()).?;
        defer after.deinit();
        try std.testing.expect(after.data.instructions.ptr != before_provider.data.instructions.ptr);
        try std.testing.expectEqualStrings("other-provider", after.provider.name);
    }

    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", base_data, base_fp);
    var before_session = (try agent.review_snapshot()).?;
    defer before_session.deinit();
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-2", base_data, base_fp);
    {
        var after = (try agent.review_snapshot()).?;
        defer after.deinit();
        try std.testing.expect(after.data.instructions.ptr != before_session.data.instructions.ptr);
        try std.testing.expectEqualStrings("sess-2", after.session_id.?);
    }

    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", base_data, base_fp);
    var before_opts = (try agent.review_snapshot()).?;
    defer before_opts.deinit();
    var opts_data = base_data;
    opts_data.provider_options.fast = true;
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", opts_data, base_fp);
    {
        var after = (try agent.review_snapshot()).?;
        defer after.deinit();
        try std.testing.expect(after.data.instructions.ptr != before_opts.data.instructions.ptr);
        try std.testing.expect(after.data.provider_options.fast);
    }

    // 8. When tool_choice == .none, assembly_fingerprint omits tools, so structural tool check still invalidates.
    var none_tools_a = base_data;
    none_tools_a.tool_choice = .none;
    const none_fp = try assembly_fingerprint.compute(alloc, none_tools_a);
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", none_tools_a, none_fp);
    var before_none_tools = (try agent.review_snapshot()).?;
    defer before_none_tools.deinit();
    var none_tools_b = none_tools_a;
    none_tools_b.tools = tools_b;
    const none_fp_b = try assembly_fingerprint.compute(alloc, none_tools_b);
    try std.testing.expect(none_fp.eql(none_fp_b));
    try agent.retainReviewScopeWithAllocator(alloc, stream_provider.unavailable_provider, cred_a, "sess-1", none_tools_b, none_fp_b);
    {
        var after = (try agent.review_snapshot()).?;
        defer after.deinit();
        try std.testing.expect(after.data.tools.advertised_functions.ptr != before_none_tools.data.tools.advertised_functions.ptr);
        try std.testing.expectEqualStrings("Read file v2", after.data.tools.advertised_functions[0].description);
    }
}

test "Agent retainReviewScope reduces 50-step allocations from quadratic to linear suffix copies" {
    const alloc = std.testing.allocator;
    const model_tool_schema = @import("../../tooling/model_tool_schema.zig");

    // Build realistic system instructions (~4 KiB) and 16 tool schemas.
    var setup_arena = std.heap.ArenaAllocator.init(alloc);
    defer setup_arena.deinit();
    const setup = setup_arena.allocator();

    const sys_buf = try setup.alloc(u8, 16 * 1024);
    @memset(sys_buf, 's');
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = sys_buf }};

    const tool_count = 16;
    const advertised_names = try setup.alloc([]const u8, tool_count);
    const advertised_functions = try setup.alloc(model_tool_schema.FunctionSchema, tool_count);
    for (0..tool_count) |i| {
        const name = try std.fmt.allocPrint(setup, "tool_{d}", .{i});
        const desc = try std.fmt.allocPrint(setup, "Realistic tool {d} description with detailed parameter guidance for model tool selection.", .{i});
        const props = try setup.alloc(model_tool_schema.Property, 4);
        for (0..4) |p| {
            props[p] = .{
                .name = try std.fmt.allocPrint(setup, "param_{d}", .{p}),
                .description = "Parameter description explaining format, constraints, and examples.",
                .json_type = .string,
            };
        }
        advertised_names[i] = name;
        advertised_functions[i] = .{
            .name = name,
            .description = desc,
            .input_schema = .{
                .properties = props,
                .required = &.{"param_0"},
            },
        };
    }
    const tools: stream_provider.ToolSelection = .{
        .advertised_names = advertised_names,
        .advertised_functions = advertised_functions,
    };

    const steps = 50;
    const total_messages = steps * 2;
    const all_messages = try setup.alloc(types.ChatMessage, total_messages);
    for (0..steps) |step| {
        const assistant_payload = try setup.alloc(u8, 512);
        @memset(assistant_payload, 'a');
        const tool_payload = try setup.alloc(u8, 8 * 1024);
        @memset(tool_payload, 't');
        all_messages[step * 2] = .{ .role = .assistant, .content = assistant_payload };
        all_messages[step * 2 + 1] = .{
            .role = .tool,
            .tool_call_id = try std.fmt.allocPrint(setup, "call_{d}", .{step}),
            .tool_name = "tool_0",
            .content = tool_payload,
        };
    }

    const cred: stream_provider.CredentialLease = .{ .direct = .{ .secret_bytes = "test-secret", .source = .configured } };
    const sample_data: stream_provider.RequestData = .{
        .model = "test-model",
        .instructions = &instructions,
        .messages = all_messages[0..2],
        .tools = tools,
        .tool_choice = .auto,
        .provider_options = .{},
    };
    const fp = try assembly_fingerprint.compute(setup, sample_data);

    // Baseline: full Snapshot.init on every step (previous behavior).
    var baseline_counting: CountingAllocator = .{ .child = alloc };
    var baseline_prev: ?review_scope.Snapshot = null;
    defer if (baseline_prev) |*snap| snap.deinit();
    for (1..steps + 1) |step| {
        var data = sample_data;
        data.messages = all_messages[0 .. step * 2];
        const next = try review_scope.Snapshot.initWithFingerprint(
            baseline_counting.allocator(),
            stream_provider.unavailable_provider,
            cred,
            "session-bench",
            data,
            fp,
        );
        if (baseline_prev) |*old| old.deinit();
        baseline_prev = next;
    }

    // Incremental: Agent.retainReviewScopeWithAllocator reuses prior snapshot via appendMessages.
    var incremental_counting: CountingAllocator = .{ .child = alloc };
    var agent: Agent = .{};
    defer agent.deinit(alloc);
    var first_instructions_ptr: ?[*]const types.ChatMessage = null;
    var first_tools_ptr: ?[*]const model_tool_schema.FunctionSchema = null;

    for (1..steps + 1) |step| {
        var data = sample_data;
        data.messages = all_messages[0 .. step * 2];
        try agent.retainReviewScopeWithAllocator(
            incremental_counting.allocator(),
            stream_provider.unavailable_provider,
            cred,
            "session-bench",
            data,
            fp,
        );
        var snap = (try agent.review_snapshot()).?;
        defer snap.deinit();
        if (first_instructions_ptr == null) {
            first_instructions_ptr = snap.data.instructions.ptr;
            first_tools_ptr = snap.data.tools.advertised_functions.ptr;
        } else {
            // Instructions and tool schemas are copied only once across all 50 steps.
            try std.testing.expectEqual(first_instructions_ptr.?, snap.data.instructions.ptr);
            try std.testing.expectEqual(first_tools_ptr.?, snap.data.tools.advertised_functions.ptr);
        }
    }

    var final_snap = (try agent.review_snapshot()).?;
    defer final_snap.deinit();
    try std.testing.expectEqual(total_messages, final_snap.data.messages.len);
    // Incremental suffix copies must allocate dramatically fewer bytes than quadratic full-history copies.
    try std.testing.expect(incremental_counting.bytes_allocated * 5 < baseline_counting.bytes_allocated);
}
