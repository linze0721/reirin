//! Session-owned command jobs (/update, /compact, /undo). Workers borrow the
//! existing runtime and writer; only poll publishes their results, and all
//! borrowers join before teardown.
const std = @import("std");
const builtin = @import("builtin");
const host_mod = @import("session_host.zig");
const commands = @import("commands.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const acp = @import("engine/runtime.zig");
const prompt = @import("engine/prompt.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const i18n = @import("../i18n/i18n.zig");
const types = @import("../shared/types.zig");
const update_service = @import("../update/service.zig");
const interactions = @import("interactions.zig");
const transcript = @import("transcript.zig");
const host_target = @import("../hosts/target.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const session_runtime = @import("../session/session.zig");
const permissions = @import("../permissions/permissions.zig");
const permission_state = @import("../permissions/session_permission_state.zig");
const localized_text = @import("../i18n/localized_text.zig");
const command_messages = @import("../i18n/messages/app_commands.zig");
const Allocator = std.mem.Allocator;
const compaction_activity = @import("../output/compaction_activity.zig");
const activity_status = @import("../output/activity_status.zig");
const SessionHost = host_mod.SessionHost;

pub const State = struct {
    update: update_service.State = .{},
    /// The automatic update check runs at most once per host.
    update_checked: bool = false,
    /// ACP commit observers and undo use the same stable journal and allocator.
    change_tracker: change_tracker.ChangeTracker = .{},
    compact: ?*Compaction = null,
    compacting: std.atomic.Value(bool) = .init(false),
    compact_started_ms: std.atomic.Value(i64) = .init(0),
};

const Compaction = struct {
    host: *SessionHost,
    cooperative: bool,
    started: bool = false,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    fn run(self: *Compaction) void {
        var binding = self.host.environment.bind();
        defer binding.deinit();
        if (self.cooperative) {
            if (self.host.state()) |state| {
                if (state.cancel_flag.load(.acquire)) {
                    self.host.runtime.worker.rejectCompactionActivity(.cancelled);
                    self.failure = error.Cancelled;
                    self.done.store(true, .release);
                    return;
                }
            }
            self.host.publishStatus() catch |err| {
                self.failure = err;
                self.done.store(true, .release);
                return;
            };
        }
        prompt.compactContext(&self.host.runtime) catch |err| {
            self.failure = err;
        };
        self.done.store(true, .release);
    }

    fn destroy(self: *Compaction) void {
        if (comptime !builtin.single_threaded) {
            if (self.thread) |thread| thread.join();
        }
        self.host.alloc.destroy(self);
    }
};

/// Borrowed by stop paths that run after the canonical session was released;
/// no service stop path reads or writes it.
var detached_session: session_runtime.SessionRuntime = .{};

/// A product adapter, not a terminal App: no renderer, wizard or UI state.
const Adapter = struct {
    host: *SessionHost,
    alloc: Allocator,
    locale: i18n.Locale,
    workspace_root: []const u8,
    session: *session_runtime.SessionRuntime,
    update_check: bool = true,
    response_alloc: ?Allocator = null,
    response: ?[]const u8 = null,

    fn init(host: *SessionHost, locale: i18n.Locale) !Adapter {
        return initFor(host, host.state() orelse return error.SessionNotFound, locale);
    }

    fn initFor(host: *SessionHost, state: *host_mod.State, locale: i18n.Locale) Adapter {
        return .{
            .host = host,
            .alloc = host.alloc,
            .locale = locale,
            .workspace_root = state.workspace_root,
            .session = &state.session_rt,
            .update_check = host.runtime.update_check,
        };
    }

    /// Stop paths only touch service state, so they still run after the
    /// canonical session was released.
    fn forStop(host: *SessionHost) Adapter {
        if (host.state()) |state| return initFor(host, state, host.runtime.locale);
        return .{ .host = host, .alloc = host.alloc, .locale = host.runtime.locale, .workspace_root = "", .session = &detached_session };
    }

    pub fn updateState(self: *Adapter) *update_service.State {
        if (self.host.daemon_update) |owner| return &owner.state;
        return &self.host.command_services.update;
    }

    pub fn interactionBroker(self: *Adapter) ?*interactions.Broker {
        return &self.host.interactions;
    }

    pub fn updateBroker(self: *Adapter) ?*interactions.Broker {
        return if (self.host.hasTerminalConnection()) &self.host.interactions else null;
    }

    fn writeLocalizedNotice(self: *Adapter, text: localized_text.LocalizedText, tone: types.NoticeTone, topic: []const u8, visibility: types.NoticeVisibility) !void {
        if (self.response_alloc) |alloc| {
            const next = try text.render(alloc, self.locale);
            if (self.response) |old| alloc.free(old);
            self.response = next;
        }
        if (std.mem.eql(u8, topic, "update")) return self.host.appNotice(text, if (tone == .warning) "warning" else "info", topic, visibility);
        try self.host.noticeWithVisibility(text, if (tone == .warning) "warning" else "info", topic, visibility);
    }

    pub fn writeDomainNotice(self: *Adapter, notice: types.SemanticNotice, _: bool) !void {
        try self.writeLocalizedNotice(notice.body, notice.tone, notice.topic, notice.visibility);
    }
};

fn rootsRunning(host: *SessionHost) bool {
    return host.running.load(.acquire) or acp.promptRunning(&host.runtime) or host.backgrounds.liveness().active();
}

/// Command outcomes use alloc; persistent jobs always use host.alloc instead.
pub fn execute(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, kind: command_specs.SlashKind, args: []const u8) !commands.Outcome {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    var binding = host.environment.bind();
    defer binding.deinit();
    const state = host.state() orelse return error.SessionNotFound;
    if (args.len != 0) return error.InvalidParams;
    if (!host.running.load(.acquire) and !acp.promptRunning(&host.runtime)) acp.reapRuntime(&host.runtime);
    switch (kind) {
        .undo => {
            if (rootsRunning(host)) return error.SessionBusy;
            const tracker = &host.command_services.change_tracker;
            // The explicit undo command is consent, not an override of a
            // configured or durable deny on its actual workspace target.
            if (state.permission_mode != .full_access) {
                if (try tracker.lastPath(alloc)) |path| {
                    defer alloc.free(path);
                    if (try permissions.ruleDecisionFor(alloc, state.permission_rules, state.workspace_root, "edit_file", path, .path_optional_existing) == .deny) return error.PermissionDenied;
                    var saved = try state.session_rt.snapshotPermissionState(alloc);
                    defer saved.deinit(alloc);
                    if (try permission_state.checkpointPathDenied(saved, path, true)) return error.PermissionDenied;
                }
            }
            const result = tracker.undoLast(std.heap.c_allocator);
            defer result.deinit(std.heap.c_allocator);
            const notice: struct { id: []const u8, path: []const u8 } = switch (result) {
                .restored => |path| .{ .id = "undo_restored", .path = path },
                .deleted => |path| .{ .id = "undo_deleted", .path = path },
                .unavailable => |path| .{ .id = "undo_failed", .path = path },
                .empty => return .{ .text = command_messages.text(locale, .undo_empty) },
            };
            const encoded = if (text_utils.isTerminalSafe(notice.path)) null else (try text_utils.encodeTerminalSafe(alloc, notice.path, std.math.maxInt(usize))).bytes;
            defer if (encoded) |bytes| alloc.free(bytes);
            return .{ .text = try localized_text.format(.app_commands, notice.id, &.{.{ .string = encoded orelse notice.path }}).render(alloc, locale) };
        },
        .compact => {
            if (rootsRunning(host) or host.command_services.compact != null) return error.SessionBusy;
            const cooperative = host.runtime.cfg.cooperative or builtin.single_threaded;
            if (!state.session_rt.hasContextToCompact()) {
                host.runtime.worker.rejectCompactionActivity(.no_op);
                try host.publish(.{ .type = "notice", .level = "info", .text = localized_text.text(.app_commands, "compact_empty"), .code = "compact" });
                try host.publishStatus();
                return .none;
            }
            const credential_ready = if (host.runtime.cfg.auth_mode == .host_managed)
                true
            else if (!state.provider.isSelected())
                false
            else
                acp.selectCredentialForProvider(&host.runtime, state.provider) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => false,
                };
            if (!credential_ready) {
                try host.publish(.{ .type = "notice", .level = "warning", .text = localized_text.text(.output, "activity_compaction_not_started"), .code = "compact" });
                return .none;
            }
            if (state.writable == null and state.wasm_state == null) return error.SessionPersistenceUnavailable;
            const job = try host.alloc.create(Compaction);
            errdefer host.alloc.destroy(job);
            job.* = .{
                .host = host,
                .cooperative = cooperative,
            };
            state.cancel_flag.store(false, .release);
            host.running.store(true, .release);
            errdefer host.running.store(false, .release);
            if (comptime !builtin.single_threaded) {
                if (!job.cooperative) job.thread = try io_mod.spawnThread(.{}, Compaction.run, .{job});
            }
            host.command_services.compact = job;
            host.command_services.compact_started_ms.store(io_mod.milliTimestamp(), .monotonic);
            host.command_services.compacting.store(true, .release);
            return .none;
        },
        .update => {
            var adapter = try Adapter.init(host, locale);
            adapter.response_alloc = alloc;
            errdefer if (adapter.response) |body| alloc.free(body);
            const owner = host.daemon_update;
            if (owner) |value| value.mutex.lockUncancelable(io_mod.getIo());
            defer if (owner) |value| value.mutex.unlock(io_mod.getIo());
            try update_service.Runtime(Adapter).command(&adapter);
            return .{ .text = adapter.response orelse return error.MissingCommandOutcome };
        },
        else => return error.NotSupported,
    }
}

fn claimCooperativeCompaction(host: *SessionHost) ?*Compaction {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    const job = host.command_services.compact orelse return null;
    if (!job.cooperative or job.started or job.done.load(.acquire)) return null;
    job.started = true;
    return job;
}

/// Called periodically by the session owner, even with no attached client.
pub fn poll(host: *SessionHost) !void {
    var binding = host.environment.bind();
    defer binding.deinit();
    if (host.runtime.cfg.cooperative or builtin.single_threaded) {
        const queued = claimCooperativeCompaction(host);
        if (queued) |job| job.run();
    }
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    if (host.state() == null) return;
    if (!acp.promptRunning(&host.runtime)) acp.reapRuntime(&host.runtime);
    var adapter = try Adapter.init(host, host.runtime.locale);
    if (host.command_services.compact) |job| {
        if (job.done.load(.acquire)) {
            if (job.failure) |err| {
                const fallback = if (err == error.Cancelled) "activity_compaction_cancelled" else if (err == error.SessionPersistenceUncertain) "activity_compaction_uncertain" else "activity_compaction_failed";
                const feedback = compactionFeedback(host.runtime.worker.compactionActivitySnapshot(), io_mod.milliTimestamp(), err == error.Cancelled, fallback);
                try host.publish(.{ .type = "notice", .level = feedback.level, .text = localized_text.text(.output, feedback.key), .code = "compact" });
            }
            host.command_services.compact = null;
            job.destroy();
            host.command_services.compacting.store(false, .release);
            host.running.store(false, .release);
            try host.publishStatus();
        }
    }
    if (host.daemon_update) |owner| {
        owner.mutex.lockUncancelable(io_mod.getIo());
        defer owner.mutex.unlock(io_mod.getIo());
        startAutomaticUpdate(&adapter);
        try update_service.Runtime(Adapter).tickPrompt(&adapter);
    } else {
        startAutomaticUpdate(&adapter);
        try update_service.Runtime(Adapter).tick(&adapter);
    }
}

const CompactionFeedback = struct { level: []const u8, key: []const u8 };

fn compactionFeedback(activity: compaction_activity.Snapshot, now_ms: i64, cancelled: bool, fallback: []const u8) CompactionFeedback {
    const default_level = if (cancelled) "cancel" else "error";
    const operation = activity.operation orelse return .{ .level = default_level, .key = fallback };
    if (operation.active()) return .{ .level = default_level, .key = fallback };
    const message = activity_status.compactionLabel(activity, now_ms) orelse return .{ .level = default_level, .key = fallback };
    return .{
        .level = switch (operation.phase.terminal.outcome) {
            .cancelled => "cancel",
            .failed => "error",
            else => "warning",
        },
        .key = @tagName(message),
    };
}

test "host manual compaction failure keeps its specific reason as lasting feedback" {
    var state: compaction_activity.State = .{};
    const now: i64 = 1_000;
    const id = state.begin(.manual, null, now);
    state.settle(id, compaction_activity.failure(error.ContextCapacityExceeded, .preparation, false), now);
    const capacity = compactionFeedback(state.snapshot, now, false, "activity_compaction_failed");
    try std.testing.expectEqualStrings("error", capacity.level);
    try std.testing.expectEqualStrings("activity_compaction_capacity", capacity.key);
    const cancelled_id = state.begin(.manual, null, now);
    state.settle(cancelled_id, compaction_activity.failure(error.Cancelled, .summary, true), now);
    const cancelled = compactionFeedback(state.snapshot, now, true, "activity_compaction_cancelled");
    try std.testing.expectEqualStrings("cancel", cancelled.level);
    try std.testing.expectEqualStrings("activity_compaction_cancelled", cancelled.key);
    const unknown = compactionFeedback(.{}, now, false, "activity_compaction_failed");
    try std.testing.expectEqualStrings("error", unknown.level);
    try std.testing.expectEqualStrings("activity_compaction_failed", unknown.key);
}

fn startAutomaticUpdate(adapter: *Adapter) void {
    if (comptime host_target.is_wasm) return;
    if (comptime builtin.is_test) return;
    const host = adapter.host;
    if (host.runtime.cfg.minimal_kernel or host.runtime.cfg.cooperative or !host.runtime.cfg.interactive_admission) return;
    if (host.command_services.update_checked) return;
    if (!host.hasTerminalConnection()) return;
    host.command_services.update_checked = true;
    update_service.Runtime(Adapter).startAutomatic(adapter);
}

pub fn servicesProgress(_: *SessionHost, _: Allocator, _: i64) ![]transcript.ServiceProgress {
    return &.{};
}

pub fn active(host: *SessionHost) bool {
    return host.command_services.compacting.load(.acquire);
}

pub fn cancellable(host: *SessionHost) bool {
    return active(host);
}

pub fn cancel(host: *SessionHost) bool {
    return if (host.command_services.compacting.load(.acquire)) !host.state().?.cancel_flag.swap(true, .acq_rel) else false;
}

pub fn cancelIdle(host: *SessionHost) bool {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    return cancel(host);
}

pub fn requestStop(host: *SessionHost) void {
    var adapter = Adapter.forStop(host);
    if (host.daemon_update) |owner| owner.detach(&host.interactions) else update_service.Runtime(Adapter).requestStop(&adapter);
    if (host.command_services.compacting.load(.acquire)) {
        if (host.state()) |state| state.cancel_flag.store(true, .release);
    }
}

pub fn deinit(host: *SessionHost) void {
    requestStop(host);
    if (host.command_services.compact) |job| job.destroy();
    host.command_services.compact = null;
    host.command_services.compacting.store(false, .release);
    var adapter = Adapter.forStop(host);
    if (host.daemon_update == null) update_service.Runtime(Adapter).stop(&adapter);
    host.command_services.change_tracker.deinit(std.heap.c_allocator);
}

const TestHost = struct {
    host: *SessionHost,

    fn init(workspace_root: []const u8) !TestHost {
        const alloc = std.testing.allocator;
        const host = try alloc.create(SessionHost);
        errdefer alloc.destroy(host);
        host.* = .{
            .alloc = alloc,
            .runtime = .{
                .alloc = alloc,
                .cfg = .{
                    .default_model = "test-model",
                    .default_agent_step_limit = 4,
                    .gateway_retry_count = 0,
                    .gateway_chat_url = "http://127.0.0.1:1",
                    .gateway_models_path = "/models",
                    .provider_set = .{},
                    .prompt_policy = .{ .system_prompt = "test" },
                    .ignored_list_entries = &.{},
                    .max_list_entries = 32,
                    .max_read_file_bytes = 1024,
                    .max_read_file_lines = 100,
                    .max_read_file_line_len = 1024,
                    .max_command_output_bytes = 1024,
                    .max_tool_result_bytes = 1024,
                    .context_registry = .{ .default_provider = @import("../workspace/context_contract.zig").empty_provider },
                    .mode_registry = .{ .default_mode_id = "normal", .modes = &.{} },
                },
                .writer = @import("../shared/jsonrpc.zig").Writer.init(),
                .active_session = .{
                    .session_id = @constCast("command-services-test"),
                    .model = @constCast("test-model"),
                    .mode = "normal",
                    .workspace_root = workspace_root,
                    .api_key = "",
                    .agent_step_limit = 4,
                    .max_tool_result_bytes = 1024,
                    .fast_mode = false,
                    .effort = .auto,
                    .permission_mode = .full_access,
                    .permission_rules = .{},
                    .session_rt = .{},
                    .cancel_flag = .init(false),
                    .pending_prompt_id = null,
                },
            },
            .environment = .{ .alloc = alloc, .values = .init(alloc) },
            .events = @import("event_log.zig").EventLog.init(alloc),
            .transcript = @import("transcript.zig").TranscriptModel.init(alloc),
            .interactions = @import("interactions.zig").Broker.init(alloc, "command-services-test"),
        };
        return .{ .host = host };
    }

    fn destroy(self: TestHost) void {
        const host = self.host;
        deinit(host);
        host.state().?.session_rt.deinit(host.alloc);
        if (host.state().?.writable) |*writable| writable.deinit(host.alloc);
        if (host.state().?.wasm_state) |*wasm_state| wasm_state.deinit(host.alloc);
        host.runtime.worker.deinit(host.alloc);
        host.interactions.deinit();
        host.statusline_workspace.deinit(host.alloc);
        host.transcript.deinit();
        host.events.deinit();
        host.environment.deinit();
        host.alloc.destroy(host);
    }
};

test "host command service semantic notices retain visibility in blocks events and command responses" {
    const alloc = std.testing.allocator;
    const fixture = try TestHost.init("/workspace");
    defer fixture.destroy();
    var adapter = try Adapter.init(fixture.host, .en);
    adapter.response_alloc = alloc;
    defer if (adapter.response) |response| alloc.free(response);
    const before = fixture.host.events.last_seq;
    const notices = [_]types.SemanticNotice{
        .{ .topic = "info", .tone = .information, .body = .{ .literal = "inline notice" } },
        .{ .topic = "info", .tone = .warning, .body = .{ .literal = "full notice detail" }, .visibility = .full_only },
    };
    for (notices) |notice| try adapter.writeDomainNotice(notice, true);
    const events = fixture.host.events.replay(before).events;
    try std.testing.expectEqual(notices.len, events.len);
    for (notices, fixture.host.transcript.blocks.items, events) |notice, block, event| {
        try std.testing.expectEqual(notice.visibility, block.visibility);
        try std.testing.expectEqualStrings(@tagName(notice.visibility), event.event.object.get("block").?.object.get("visibility").?.string);
    }
    try std.testing.expectEqualStrings("full notice detail", adapter.response.?);
}

test "host command services reject busy mutations and empty compaction needs no provider" {
    const fixture = try TestHost.init("/workspace");
    defer fixture.destroy();
    const host = fixture.host;
    const empty = try execute(host, std.testing.allocator, .en, .compact, "");
    try std.testing.expect(empty == .none);
    try std.testing.expectEqual(@as(usize, 0), host.transcript.blocks.items.len);
    const notice = host.events.entries[host.events.start].event;
    try std.testing.expectEqualStrings("notice", notice.object.get("type").?.string);
    try std.testing.expectEqualStrings("compact", notice.object.get("code").?.string);
    host.running.store(true, .release);
    try std.testing.expectError(error.SessionBusy, execute(host, std.testing.allocator, .en, .compact, ""));
    try std.testing.expectError(error.SessionBusy, execute(host, std.testing.allocator, .en, .undo, ""));
    try std.testing.expectEqual(@as(usize, 0), host.command_services.change_tracker.operationCount());
    host.running.store(false, .release);
    try std.testing.expectError(error.InvalidParams, execute(host, std.testing.allocator, .en, .undo, "extra"));
}

test "host manual compaction without credentials stays local and never starts a provider job" {
    const fixture = try TestHost.init("/workspace");
    defer fixture.destroy();
    const host = fixture.host;
    try host.state().?.session_rt.appendAssistantHistoryTurn(std.testing.allocator, "request", "answer");
    const outcome = try execute(host, std.testing.allocator, .en, .compact, "");
    try std.testing.expect(outcome == .none);
    try std.testing.expect(host.command_services.compact == null);
    try std.testing.expect(!host.running.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), host.state().?.session_rt.agent.history.items.len);
    try std.testing.expectEqual(@as(usize, 0), host.transcript.blocks.items.len);
    const notice = host.events.entries[host.events.start].event;
    try std.testing.expectEqualStrings("compact", notice.object.get("code").?.string);
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, notice, .{});
    defer std.testing.allocator.free(encoded);
    try std.testing.expect(std.mem.find(u8, encoded, "activity_compaction_not_started") != null);
}

test "host undo reverses the real newest committed workspace operation" {
    const alloc = std.testing.allocator;
    const files = @import("../shared/test_env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(root);
    const path = try files.writeTempFileRealpath(alloc, &tmp, "tracked.txt", "new contents");
    defer alloc.free(path);
    const fixture = try TestHost.init(root);
    defer fixture.destroy();
    const journal_alloc = std.heap.c_allocator;
    try fixture.host.command_services.change_tracker.pushOperation(journal_alloc, .{
        .kind = .edit,
        .path = try journal_alloc.dupe(u8, path),
        .previous_content = try journal_alloc.dupe(u8, "original contents"),
        .timestamp_ms = 10,
    });
    const outcome = try execute(fixture.host, alloc, .en, .undo, "");
    defer alloc.free(outcome.text);
    try std.testing.expect(std.mem.startsWith(u8, outcome.text, "Restored "));
    const actual = try files.readAbsoluteFile(alloc, path, 1024);
    defer alloc.free(actual);
    try std.testing.expectEqualStrings("original contents", actual);
    try std.testing.expectEqual(@as(usize, 0), fixture.host.command_services.change_tracker.operationCount());
    const empty = try execute(fixture.host, alloc, .en, .undo, "");
    try std.testing.expectEqualStrings("Nothing to undo.", empty.text);
}

test "host undo preserves a denied operation without touching the workspace" {
    const alloc = std.testing.allocator;
    const files = @import("../shared/test_env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(root);
    const path = try files.writeTempFileRealpath(alloc, &tmp, "tracked.txt", "current");
    defer alloc.free(path);
    const fixture = try TestHost.init(root);
    defer fixture.destroy();
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("edit"), .pattern = @constCast("*"), .action = .deny }};
    fixture.host.state().?.permission_mode = .ask;
    fixture.host.state().?.permission_rules = .{ .rules = &rules };
    const journal_alloc = std.heap.c_allocator;
    try fixture.host.command_services.change_tracker.pushOperation(journal_alloc, .{
        .kind = .edit,
        .path = try journal_alloc.dupe(u8, path),
        .previous_content = try journal_alloc.dupe(u8, "prior"),
        .timestamp_ms = 1,
    });
    try std.testing.expectError(error.PermissionDenied, execute(fixture.host, alloc, .en, .undo, ""));
    try std.testing.expectEqual(@as(usize, 1), fixture.host.command_services.change_tracker.operationCount());
    const actual = try files.readAbsoluteFile(alloc, path, 1024);
    defer alloc.free(actual);
    try std.testing.expectEqualStrings("current", actual);
}

test "cooperative host compaction queues real WASM state and cancellation preserves its history" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(root);
    const fixture = try TestHost.init(root);
    defer fixture.destroy();
    const host = fixture.host;
    host.runtime.cfg.cooperative = true;
    host.runtime.cfg.auth_mode = .host_managed;
    try host.environment.values.put("HOME", root);
    const state = host.state().?;
    try state.session_rt.appendHistoryEntry(alloc, .{ .compacted_summary = .{
        .summary = @constCast("Earlier context memory."),
        .removed_turn_count = 1,
        .compaction_count = 4,
    } });
    try state.session_rt.appendAssistantHistoryTurn(alloc, "seed request", "latest completed answer");
    const durable: @import("../session/session_codec.zig").DurableSessionState = .{
        .id = @constCast("command-services-test"),
        .origin_workspace_root = @constCast(root),
        .workspace_root = @constCast(root),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
        .history = state.session_rt.agent.history.items,
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
    state.wasm_state = try durable.dupe(alloc);
    try std.testing.expect(state.writable == null);
    const outcome = try execute(host, alloc, .en, .compact, "");
    try std.testing.expect(outcome == .none);
    const job = host.command_services.compact.?;
    try std.testing.expect(job.cooperative);
    try std.testing.expect(job.thread == null);
    try std.testing.expect(!job.started);
    try std.testing.expect(!job.done.load(.acquire));
    try std.testing.expect(active(host));
    {
        const snapshot = try host.snapshot(alloc, .en);
        defer alloc.free(snapshot);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, snapshot, .{});
        defer parsed.deinit();
        const status = parsed.value.object.get("status").?.object;
        try std.testing.expectEqualStrings("compacting", status.get("phase").?.string);
        const elapsed = status.get("elapsed_ms").?;
        try std.testing.expect(elapsed == .integer);
        try std.testing.expect(elapsed.integer >= 0);
    }
    try std.testing.expect(cancel(host));
    try poll(host);
    try std.testing.expect(host.command_services.compact == null);
    try std.testing.expect(!host.command_services.compacting.load(.acquire));
    try std.testing.expect(!host.running.load(.acquire));
    {
        const snapshot = try host.snapshot(alloc, .en);
        defer alloc.free(snapshot);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, snapshot, .{});
        defer parsed.deinit();
        const status = parsed.value.object.get("status").?.object;
        try std.testing.expectEqualStrings("idle", status.get("phase").?.string);
    }
    const operation = host.runtime.worker.compactionActivitySnapshot().operation.?;
    try std.testing.expect(operation.phase == .terminal);
    try std.testing.expectEqual(@import("../output/compaction_activity.zig").Outcome.cancelled, operation.phase.terminal.outcome);
    try std.testing.expectEqual(@as(usize, 2), state.session_rt.agent.history.items.len);
    try std.testing.expectEqual(@as(usize, 4), state.session_rt.agent.history.items[0].compacted_summary.compaction_count);
    try std.testing.expectEqualStrings("latest completed answer", state.session_rt.agent.history.items[1].assistant.assistant);
    try std.testing.expectEqual(@as(usize, 2), state.wasm_state.?.history.len);
    try std.testing.expectEqual(@as(usize, 4), state.wasm_state.?.history[0].compacted_summary.compaction_count);
    try std.testing.expectEqualStrings("latest completed answer", state.wasm_state.?.history[1].assistant.assistant);
    try std.testing.expect(state.wasm_revision == null);
    try std.testing.expectEqual(@as(usize, 0), host.transcript.blocks.items.len);
    const events = host.events.replay(0);
    try std.testing.expect(events == .events);
    var feedback_count: usize = 0;
    for (events.events) |entry| {
        const value = entry.event;
        if (value.object.get("code")) |code| {
            if (code == .string and std.mem.eql(u8, code.string, "compact")) feedback_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), feedback_count);
    try poll(host);
    try std.testing.expect(host.command_services.compact == null);
}

test "cooperative host compaction still requires a real persistence backend" {
    const fixture = try TestHost.init("/workspace");
    defer fixture.destroy();
    const host = fixture.host;
    host.runtime.cfg.cooperative = true;
    host.runtime.cfg.auth_mode = .host_managed;
    try host.state().?.session_rt.appendAssistantHistoryTurn(std.testing.allocator, "request", "answer");
    try std.testing.expectError(error.SessionPersistenceUnavailable, execute(host, std.testing.allocator, .en, .compact, ""));
    try std.testing.expect(host.command_services.compact == null);
    try std.testing.expect(!host.command_services.compacting.load(.acquire));
    try std.testing.expect(!host.running.load(.acquire));
}
