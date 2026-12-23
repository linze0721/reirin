//! Host-owned `/computer` and `/workspace` commands. Runtime workspace access
//! changes only after the shared settings transaction has committed or reconciled.
//! Snapshot JSON and optional human text share one typed CLI contract value;
//! failure text preserves the same message emitted by the CLI error path.
const std = @import("std");
const command_specs = @import("../slash_commands/command_specs.zig");
const SessionHost = @import("session_host.zig").SessionHost;
const commands = @import("commands.zig");
const interactions = @import("interactions.zig");
const i18n = @import("../i18n/i18n.zig");
const app_messages = @import("../i18n/messages/app_commands.zig");
const cli_messages = @import("../i18n/messages/cli.zig");
const output_contracts = @import("../output/output_contracts.zig");
const computer_status = @import("../computer/status.zig");
const workspace_commands = @import("../workspace/workspace_commands.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const io_mod = @import("../shared/io.zig");
const Allocator = std.mem.Allocator;

/// Returned strings borrow alloc, the static locale catalog, or the broker.
/// The request allocator must not be used for installed runtime workspace access.
pub fn execute(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, kind: command_specs.SlashKind, args: []const u8) !commands.Outcome {
    var environment = host.environment.bind();
    defer environment.deinit();
    return switch (kind) {
        .computer => executeComputer(host, alloc, locale, args),
        .workspace => executeWorkspace(host, alloc, locale, args),
        else => error.InvalidParams,
    };
}

const ComputerOptions = struct {
    operation: computer_status.Operation = .status,
    probe: bool = false,
    json_requested: bool = false,
};

fn parseComputer(args: []const u8) !ComputerOptions {
    var words = std.mem.tokenizeAny(u8, args, " \t");
    const first = words.next() orelse return .{};
    if (std.mem.eql(u8, first, "--json")) {
        if (words.next() != null) return error.InvalidComputerArgs;
        return .{ .json_requested = true };
    }
    var options: ComputerOptions = .{
        .operation = std.meta.stringToEnum(computer_status.Operation, first) orelse return error.InvalidComputerArgs,
    };
    while (words.next()) |word| {
        if (std.mem.eql(u8, word, "--json") and !options.json_requested) {
            options.json_requested = true;
        } else if (std.mem.eql(u8, word, "--probe") and options.operation == .status and !options.probe) {
            options.probe = true;
        } else return error.InvalidComputerArgs;
    }
    return options;
}

fn computerKind(operation: computer_status.Operation) []const u8 {
    return switch (operation) {
        .status => "computer_status",
        .machines => "computer_machines",
    };
}

fn requestsJson(args: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, args, " \t");
    while (words.next()) |word| if (std.mem.eql(u8, word, "--json")) return true;
    return false;
}

// A JSON message opts into a snapshot and preserves the canonical diagnostic;
// body is always the existing CLI human message in the connection's locale.
fn failure(alloc: Allocator, locale: i18n.Locale, kind: []const u8, body: []const u8, err: anyerror, json_message: ?[]const u8) !commands.Outcome {
    const message = json_message orelse return .{ .text = body };
    const snapshot: output_contracts.CommandFailureSnapshot = .{
        .locale = locale,
        .kind = kind,
        .message = message,
        .code = @errorName(err),
    };
    return .{ .snapshot = .{ .snapshot_type = kind, .json = try snapshot.renderJson(alloc), .text = body } };
}

fn computerFailure(alloc: Allocator, locale: i18n.Locale, options: ComputerOptions, err: anyerror) !commands.Outcome {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const body = try cli_messages.allocFormat(alloc, locale, .computer_failed, .{@errorName(err)});
    const json_message = if (options.json_requested)
        (if (locale == .en) body else try cli_messages.allocFormat(alloc, .en, .computer_failed, .{@errorName(err)}))
    else
        null;
    return failure(alloc, locale, computerKind(options.operation), body, err, json_message);
}

fn collectComputer(host: *SessionHost, alloc: Allocator, options: ComputerOptions, collected: *computer_status.Collected) !void {
    try computer_status.collect(alloc, collected, .{
        .operation = options.operation,
        .probe = options.probe,
        .workspace_root = host.runtime.workspace_root,
        .virtual_desktop = host.runtime.computer_virtual_desktop,
    });
    collected.snapshot.computer_use = host.runtime.computer_use;
}

fn executeComputer(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, args: []const u8) !commands.Outcome {
    const options = parseComputer(args) catch {
        var words = std.mem.tokenizeAny(u8, args, " \t");
        const operation = if (words.next()) |first| std.meta.stringToEnum(computer_status.Operation, first) orelse .status else .status;
        return failure(alloc, locale, computerKind(operation), cli_messages.text(locale, .computer_usage), error.InvalidComputerArgs, if (requestsJson(args)) "invalid arguments" else null);
    };
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    var collected: computer_status.Collected = undefined;
    collectComputer(host, alloc, options, &collected) catch |err| return computerFailure(alloc, locale, options, err);
    defer collected.deinit(alloc);
    const snapshot: output_contracts.ComputerStatusSnapshot = .{ .locale = locale, .snapshot = collected.snapshot };
    return commands.snapshotOutcome(alloc, computerKind(options.operation), snapshot);
}

const WorkspaceOptions = struct {
    action: ?workspace_commands.Action = null,
    json_requested: bool = false,
};

fn parseWorkspace(args: []const u8) !WorkspaceOptions {
    var rest = std.mem.trim(u8, args, " \t");
    var options: WorkspaceOptions = .{};
    if (std.mem.eql(u8, rest, "--json")) return .{ .json_requested = true };
    if (std.mem.endsWith(u8, rest, " --json") or std.mem.endsWith(u8, rest, "\t--json")) {
        options.json_requested = true;
        rest = std.mem.trimEnd(u8, rest[0 .. rest.len - "--json".len], " \t");
    }
    if (rest.len == 0 or std.mem.eql(u8, rest, "list")) return options;
    if (std.mem.eql(u8, rest, "clear")) {
        options.action = .clear;
        return options;
    }
    inline for (.{ "add", "remove" }) |verb| {
        if (std.mem.startsWith(u8, rest, verb) and rest.len > verb.len and std.ascii.isWhitespace(rest[verb.len])) {
            const path = std.mem.trim(u8, rest[verb.len..], " \t");
            if (path.len == 0) return error.InvalidWorkspaceArgs;
            options.action = @unionInit(workspace_commands.Action, verb, path);
            return options;
        }
    }
    return error.InvalidWorkspaceArgs;
}

fn installWorkspace(host: *SessionHost, replacement: *workspace_access.WorkspaceAccess) !void {
    const changed = !host.runtime.workspace_access.eql(replacement);
    host.runtime.workspace_access.deinit(host.alloc);
    host.runtime.workspace_access = replacement.*;
    replacement.* = .{};
    if (changed) {
        try host.publishConfig();
        try host.file_completions.updateScope(host.alloc, host.runtime.workspace_access.scope(host.runtime.workspace_root), host.workspace_epoch);
    }
}

fn workspaceSnapshot(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, mutation: ?workspace_commands.Mutation) !commands.Outcome {
    var snapshot = output_contracts.WorkspaceSnapshot.fromAccess(host.runtime.workspace_root, &host.runtime.workspace_access);
    snapshot.locale = locale;
    snapshot.mutation = mutation;
    return commands.snapshotOutcome(alloc, "workspace", snapshot);
}

/// A `/workspace` outcome before presentation: the snapshot, or the localized CLI
/// failure body with its cause.
pub const WorkspaceRun = union(enum) {
    snapshot: commands.Outcome,
    failure: struct { body: []const u8, err: anyerror },
};

fn executeWorkspace(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, args: []const u8) !commands.Outcome {
    const options = parseWorkspace(args) catch return failure(alloc, locale, "workspace", app_messages.text(locale, .workspace_usage), error.InvalidWorkspaceArgs, if (requestsJson(args)) "invalid arguments" else null);
    return switch (try runWorkspace(host, alloc, locale, options.action)) {
        .snapshot => |outcome| outcome,
        .failure => |failed| failure(alloc, locale, "workspace", failed.body, failed.err, if (options.json_requested) failed.body else null),
    };
}

/// Typed `_reirin/workspace/folders|add_folder|remove_folder`: the same transaction,
/// busy rejection and snapshot as `/workspace list|add|remove`, without command text.
pub fn typed(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, action: ?workspace_commands.Action) !WorkspaceRun {
    var environment = host.environment.bind();
    defer environment.deinit();
    return runWorkspace(host, alloc, locale, action);
}

fn runWorkspace(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, requested: ?workspace_commands.Action) !WorkspaceRun {
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    const held = !host.running.load(.acquire) and !host.backgrounds.liveness().active() and !@import("admission.zig").active(host) and !host.command_extensions.busy() and host.runtime.worker.tryHoldTurnStart();
    defer if (held) host.runtime.worker.releaseTurnStartHold();
    const action = requested orelse {
        if (held) {
            var refreshed = host.runtime.workspace_access.stageAvailabilityRefresh(host.alloc, host.runtime.workspace_root) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                const reason = output_contracts.workspaceErrorMessageLocalized(err, locale) orelse app_messages.text(locale, .workspace_refresh_failed);
                var out: std.Io.Writer.Allocating = .init(alloc);
                defer out.deinit();
                try app_messages.format(&out.writer, locale, .workspace_refresh_rejected, .{reason});
                const body = try out.toOwnedSlice();
                return .{ .failure = .{ .body = body, .err = err } };
            };
            if (refreshed) |*access| {
                defer access.deinit(host.alloc);
                try installWorkspace(host, access);
            }
        }
        return .{ .snapshot = try workspaceSnapshot(host, alloc, locale, null) };
    };
    if (!held) return .{ .failure = .{ .body = app_messages.text(locale, .workspace_busy), .err = error.SessionBusy } };
    var phase: workspace_commands.FailurePhase = .stage;
    var result = workspace_commands.execute(host.alloc, host.runtime.workspace_root, &host.runtime.workspace_access, action, &phase) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const reason = output_contracts.workspaceErrorMessageLocalized(err, locale) orelse app_messages.text(locale, .workspace_update_failed);
        const prefix = switch (phase) {
            .stage => app_messages.text(locale, .workspace_update_rejected),
            .commit => app_messages.text(locale, .workspace_unchanged),
            .reconcile => app_messages.text(locale, .workspace_uncertain),
        };
        const body = try std.fmt.allocPrint(alloc, "{s}: {s}", .{ prefix, reason });
        return .{ .failure = .{ .body = body, .err = err } };
    };
    defer result.deinit(host.alloc);
    switch (result) {
        .updated => |*updated| {
            try installWorkspace(host, &updated.access);
            return .{ .snapshot = try workspaceSnapshot(host, alloc, locale, updated.mutation) };
        },
        .indeterminate => |*reconciliation| {
            const body = switch (reconciliation.*) {
                .intended => |*access| blk: {
                    try installWorkspace(host, access);
                    break :blk app_messages.text(locale, .workspace_reloaded_intended);
                },
                .previous => |*access| blk: {
                    try installWorkspace(host, access);
                    break :blk app_messages.text(locale, .workspace_reloaded_previous);
                },
                .unconfirmed => app_messages.text(locale, .workspace_reloaded_unknown),
            };
            return .{ .failure = .{ .body = body, .err = error.SettingsCommitIndeterminate } };
        },
    }
}

fn testHost(alloc: Allocator, environment: *const std.process.Environ.Map, primary: []const u8) !*SessionHost {
    const acp = @import("engine/runtime.zig");
    const context = @import("../../builtins/context.zig");
    const host = try alloc.create(SessionHost);
    errdefer alloc.destroy(host);
    host.* = .{
        .alloc = alloc,
        .runtime = acp.runtimeState(alloc, .{
            .default_model = "",
            .default_agent_step_limit = 8,
            .gateway_retry_count = 0,
            .gateway_chat_url = "http://127.0.0.1/unused",
            .gateway_models_path = "/v1/models",
            .provider_set = .{ .host_bundle = .{} },
            .prompt_policy = context.prompt_policy,
            .ignored_list_entries = &.{},
            .max_list_entries = 100,
            .max_read_file_bytes = 64 * 1024,
            .max_read_file_lines = 1000,
            .max_read_file_line_len = 4096,
            .max_command_output_bytes = 64 * 1024,
            .max_tool_result_bytes = 64 * 1024,
            .context_registry = .{ .default_provider = context.provider },
            .mode_registry = @import("../../builtins/modes.zig").registry,
        }, @import("../shared/jsonrpc.zig").Writer.init()),
        .environment = try @import("environment.zig").Environment.init(alloc, environment),
        .events = @import("event_log.zig").EventLog.init(alloc),
        .transcript = @import("transcript.zig").TranscriptModel.init(alloc),
        .interactions = interactions.Broker.init(alloc, "workspace-command-test"),
    };
    errdefer host.deinit();
    host.runtime.workspace_root = try alloc.dupe(u8, primary);
    const id = try alloc.dupe(u8, "workspace-command-test");
    errdefer alloc.free(id);
    const model = try alloc.dupe(u8, "");
    host.runtime.active_session = .{
        .session_id = id,
        .model = model,
        .mode = "ask",
        .workspace_root = host.runtime.workspace_root,
        .api_key = "",
        .agent_step_limit = 8,
        .max_tool_result_bytes = 64 * 1024,
        .fast_mode = false,
        .effort = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{},
        .cancel_flag = .init(false),
        .pending_prompt_id = null,
    };
    return host;
}

test "host workspace commands persist all mutations and retain request-independent access" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.tmp.dir.createDir(std.testing.io, "extra space", .default_dir);
    const extra = try io_mod.dirRealpathAlloc(alloc, home.tmp.dir, "extra space");
    defer alloc.free(extra);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const request = arena.allocator();
    const add = try std.fmt.allocPrint(alloc, "add {s}", .{extra});
    defer alloc.free(add);
    const added = try execute(host, request, .en, .workspace, add);
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, request, added.snapshot.json, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("add", parsed.value.object.get("action").?.string);
        try std.testing.expect(parsed.value.object.get("saved_changed").?.bool);
        try std.testing.expect(parsed.value.object.get("runtime_changed").?.bool);
    }
    _ = arena.reset(.free_all);
    try std.testing.expect(host.runtime.workspace_access.scope(home.root).contains(extra));
    var saved = try @import("../config/config_runtime.zig").loadMergedSettingsDetailed(alloc, home.root);
    defer saved.deinit(alloc);
    try std.testing.expectEqualStrings(extra, saved.additional_directories.?[0]);
    const remove = try std.fmt.allocPrint(request, "remove {s}", .{extra});
    const removed = try execute(host, request, .ja, .workspace, remove);
    try std.testing.expectEqualStrings("workspace", removed.snapshot.snapshot_type);
    try std.testing.expectEqual(@as(usize, 0), host.runtime.workspace_access.entries.len);
    _ = try execute(host, request, .en, .workspace, add);
    const cleared = try execute(host, request, .en, .workspace, "clear");
    var clear = try std.json.parseFromSlice(std.json.Value, request, cleared.snapshot.json, .{});
    defer clear.deinit();
    try std.testing.expectEqualStrings("clear", clear.value.object.get("action").?.string);
    try std.testing.expectEqual(@as(usize, 0), clear.value.object.get("additional_directories").?.array.items.len);
}

test "host workspace commands reject busy and invalid changes without widening access" {
    const alloc = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    const host = try testHost(alloc, &environment, "/primary");
    defer alloc.destroy(host);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const request = arena.allocator();
    host.running.store(true, .release);
    const busy = try execute(host, request, .ja, .workspace, "add /extra");
    try std.testing.expectEqualStrings(app_messages.text(.ja, .workspace_busy), busy.text);
    const listed = try execute(host, request, .en, .workspace, "list --json");
    try std.testing.expectEqualStrings("workspace", listed.snapshot.snapshot_type);
    host.running.store(false, .release);
    const active = host.state().?;
    host.backgrounds = try @import("background.zig").Runtime.init(alloc, .{
        .session_id = active.session_id,
        .session = &active.session_rt,
        .writable = null,
        .write_mutex = &active.session_write_mutex,
        .environment = host.environment.map(),
    });
    try host.backgrounds.enqueueFollowUp(.{ .blocks = "[]" });
    const pending_root = try execute(host, request, .en, .workspace, "clear");
    try std.testing.expectEqualStrings(app_messages.text(.en, .workspace_busy), pending_root.text);
    var follow_up = (try host.backgrounds.takeFollowUp(alloc)).?;
    follow_up.deinit(alloc);
    host.runtime.worker.turn_start_held = true;
    const queued = try execute(host, request, .en, .workspace, "clear --json");
    var rejection = try std.json.parseFromSlice(std.json.Value, request, queued.snapshot.json, .{});
    defer rejection.deinit();
    try std.testing.expectEqualStrings("SessionBusy", rejection.value.object.get("code").?.string);
    host.runtime.worker.turn_start_held = false;
    for ([_][]const u8{ "add", "remove", "clear extra", "list extra", "unknown" }) |args| {
        const invalid = try execute(host, request, .en, .workspace, args);
        try std.testing.expectEqualStrings(app_messages.text(.en, .workspace_usage), invalid.text);
    }
    try std.testing.expectEqual(@as(usize, 0), host.runtime.workspace_access.entries.len);
    try std.testing.expectError(error.InvalidParams, execute(host, request, .en, .status, ""));
}

test "host typed workspace folder mutations reject while busy and still list" {
    const alloc = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    const host = try testHost(alloc, &environment, "/primary");
    defer alloc.destroy(host);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const request = arena.allocator();
    host.running.store(true, .release);
    for ([_]workspace_commands.Action{ .{ .add = "/extra" }, .{ .remove = "/extra" } }) |action| {
        const busy = try typed(host, request, .zh, action);
        try std.testing.expectEqual(error.SessionBusy, busy.failure.err);
        try std.testing.expectEqualStrings(app_messages.text(.zh, .workspace_busy), busy.failure.body);
    }
    const listed = try typed(host, request, .en, null);
    try std.testing.expectEqualStrings("workspace", listed.snapshot.snapshot.snapshot_type);
    try std.testing.expectEqual(@as(usize, 0), host.runtime.workspace_access.entries.len);
}

test "host workspace list waits for worker unwind then refreshes one index generation" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.tmp.dir.createDir(std.testing.io, "observed", .default_dir);
    try home.tmp.dir.createDir(std.testing.io, "shared", .default_dir);
    const observed = try io_mod.dirRealpathAlloc(alloc, home.tmp.dir, "observed");
    defer alloc.free(observed);
    const shared = try io_mod.dirRealpathAlloc(alloc, home.tmp.dir, "shared");
    defer alloc.free(shared);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const request = arena.allocator();
    _ = try execute(host, request, .en, .workspace, try std.fmt.allocPrint(request, "add {s}", .{observed}));
    const index = &host.file_completions.index;
    if (index.loading_generation) |generation| generation.test_finished.waitUncancelable(std.testing.io);
    try host.file_completions.poll(alloc);
    const before = index.generation;
    try std.testing.expect(before > 0);
    try std.testing.expect(host.runtime.worker.beginDirectProcessing(1));
    var processing = true;
    defer if (processing) host.runtime.worker.finishProcessing();
    host.runtime.worker.requestInteractiveCancel();
    try home.tmp.dir.deleteTree(std.testing.io, "observed");
    const add = try std.fmt.allocPrint(request, "add {s}", .{shared});
    const rejected = try execute(host, request, .en, .workspace, add);
    try std.testing.expectEqualStrings(app_messages.text(.en, .workspace_busy), rejected.text);
    _ = try execute(host, request, .en, .workspace, "list");
    try std.testing.expect(host.runtime.workspace_access.entries[0].active);
    try std.testing.expectEqual(before, index.generation);
    var saved = try @import("../config/config_runtime.zig").loadMergedSettingsDetailedFromHome(alloc, home.home, home.root);
    defer saved.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), saved.additional_directories.?.len);
    try std.testing.expectEqualStrings(observed, saved.additional_directories.?[0]);
    host.runtime.worker.finishProcessing();
    processing = false;
    _ = try execute(host, request, .en, .workspace, "list");
    try std.testing.expect(!host.runtime.workspace_access.entries[0].available);
    try std.testing.expect(!host.runtime.workspace_access.entries[0].active);
    try std.testing.expectEqual(before + 1, index.generation);
    _ = try execute(host, request, .en, .workspace, "list");
    try std.testing.expectEqual(before + 1, index.generation);
    if (index.loading_generation) |generation| generation.test_finished.waitUncancelable(std.testing.io);
    try host.file_completions.poll(alloc);
    const added = try execute(host, request, .en, .workspace, add);
    const snapshot = try std.json.parseFromSlice(std.json.Value, request, added.snapshot.json, .{});
    defer snapshot.deinit();
    try std.testing.expect(snapshot.value.object.get("runtime_changed").?.bool);
    try std.testing.expect(host.runtime.workspace_access.scope(home.root).contains(shared));
    var updated = try @import("../config/config_runtime.zig").loadMergedSettingsDetailedFromHome(alloc, home.home, home.root);
    defer updated.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), updated.additional_directories.?.len);
    try std.testing.expectEqualStrings(observed, updated.additional_directories.?[0]);
    try std.testing.expectEqualStrings(shared, updated.additional_directories.?[1]);
}

test "host computer commands preserve grammar and live settings without provider credentials" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    host.runtime.computer_use = true;
    host.runtime.computer_virtual_desktop = true;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const request = arena.allocator();
    for ([_][]const u8{ "", "--json", "status", "status --probe --json", "machines --json" }) |args| {
        const outcome = try execute(host, request, .en, .computer, args);
        var parsed = try std.json.parseFromSlice(std.json.Value, request, outcome.snapshot.json, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("computer_use").?.bool);
        try std.testing.expect(parsed.value.object.get("computer_virtual_desktop").?.bool);
    }
    for ([_][]const u8{ "--json status", "pair Bad", "unpair box", "machines --probe", "status --probe --probe", "status --json --json" }) |args| {
        const outcome = try execute(host, request, .ja, .computer, args);
        switch (outcome) {
            .text => |text| try std.testing.expectEqualStrings(cli_messages.text(.ja, .computer_usage), text),
            .snapshot => |snapshot| {
                var parsed = try std.json.parseFromSlice(std.json.Value, request, snapshot.json, .{});
                defer parsed.deinit();
                try std.testing.expectEqualStrings("InvalidComputerArgs", parsed.value.object.get("code").?.string);
            },
            else => return error.UnexpectedCommandOutcome,
        }
    }
}

test "host workspace command commit failure preserves launch access and captured environment" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.tmp.dir.createDir(std.testing.io, "launch", .default_dir);
    const launch = try io_mod.dirRealpathAlloc(alloc, home.tmp.dir, "launch");
    defer alloc.free(launch);
    var empty: std.process.Environ.Map = .init(alloc);
    defer empty.deinit();
    const host = try testHost(alloc, &empty, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    host.runtime.workspace_access = try workspace_access.WorkspaceAccess.init(alloc, home.root, &.{}, &.{launch}, false);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const request = arena.allocator();
    const failed = try execute(host, request, .en, .workspace, "clear --json");
    var parsed = try std.json.parseFromSlice(std.json.Value, request, failed.snapshot.json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("HomeNotSet", parsed.value.object.get("code").?.string);
    try std.testing.expect(host.runtime.workspace_access.scope(home.root).contains(launch));
    try std.testing.expect(host.runtime.workspace_access.entries[0].command_line);
    try std.testing.expectEqual(@as(u64, 0), host.events.last_seq);
    const invalid = try execute(host, request, .en, .workspace, "add nonexistent --json");
    var rejected = try std.json.parseFromSlice(std.json.Value, request, invalid.snapshot.json, .{});
    defer rejected.deinit();
    try std.testing.expectEqualStrings("PathNotFound", rejected.value.object.get("code").?.string);
    try std.testing.expect(host.runtime.workspace_access.scope(home.root).contains(launch));
}

test "host workspace list refreshes availability only while idle and preserves source flags" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.tmp.dir.createDir(std.testing.io, "additional", .default_dir);
    const additional = try io_mod.dirRealpathAlloc(alloc, home.tmp.dir, "additional");
    defer alloc.free(additional);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    host.runtime.workspace_access = try workspace_access.WorkspaceAccess.init(alloc, home.root, &.{additional}, &.{additional}, true);
    try home.tmp.dir.deleteDir(std.testing.io, "additional");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const request = arena.allocator();
    host.running.store(true, .release);
    _ = try execute(host, request, .en, .workspace, "list");
    try std.testing.expect(host.runtime.workspace_access.entries[0].available);
    host.running.store(false, .release);
    const unavailable = try execute(host, request, .en, .workspace, "");
    var parsed = try std.json.parseFromSlice(std.json.Value, request, unavailable.snapshot.json, .{});
    defer parsed.deinit();
    const entry = parsed.value.object.get("additional_directories").?.array.items[0].object;
    try std.testing.expect(!entry.get("available").?.bool);
    try std.testing.expect(!entry.get("active").?.bool);
    try std.testing.expect(entry.get("saved").?.bool);
    try std.testing.expect(entry.get("command_line").?.bool);
    try std.testing.expect(parsed.value.object.get("saved_suppressed").?.bool);
    try home.tmp.dir.createDir(std.testing.io, "additional", .default_dir);
    _ = try execute(host, request, .en, .workspace, "list");
    try std.testing.expect(host.runtime.workspace_access.entries[0].available);
    try std.testing.expect(host.runtime.workspace_access.entries[0].active);
    try std.testing.expect(host.events.last_seq >= 2);
}

fn expectSnapshotMatchesCanonical(alloc: Allocator, outcome: commands.Outcome, kind: []const u8, snapshot: anytype) !void {
    try std.testing.expectEqualStrings(kind, outcome.snapshot.snapshot_type);
    const text = if (@hasDecl(@TypeOf(snapshot), "renderInteractiveBody"))
        try snapshot.renderInteractiveBody(alloc)
    else
        try snapshot.renderText(alloc);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(text, outcome.snapshot.text.?);
    const json = try snapshot.renderJson(alloc);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(json, outcome.snapshot.json);
}

test "host computer inspection snapshots match canonical CLI text in every locale" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    host.runtime.computer_use = true;
    host.runtime.computer_virtual_desktop = true;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const request = arena.allocator();
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        for ([_][]const u8{ "", "--json", "status", "status --probe --json", "machines", "machines --json" }) |args| {
            const outcome = try execute(host, request, locale, .computer, args);
            const options = try parseComputer(args);
            var collected: computer_status.Collected = undefined;
            try computer_status.collect(alloc, &collected, .{
                .operation = options.operation,
                .probe = options.probe,
                .workspace_root = home.root,
                .virtual_desktop = true,
            });
            defer collected.deinit(alloc);
            collected.snapshot.computer_use = true;
            try expectSnapshotMatchesCanonical(alloc, outcome, computerKind(options.operation), output_contracts.ComputerStatusSnapshot{
                .locale = locale,
                .snapshot = collected.snapshot,
            });
            try std.testing.expect(std.mem.findScalar(u8, outcome.snapshot.text.?, 0x1b) == null);
        }
    }
}

test "host workspace snapshots match canonical interactive bodies for lists and mutations in every locale" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.tmp.dir.createDir(std.testing.io, "extra space", .default_dir);
    const extra = try io_mod.dirRealpathAlloc(alloc, home.tmp.dir, "extra space");
    defer alloc.free(extra);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const request = arena.allocator();
    const add = try std.fmt.allocPrint(request, "add {s}", .{extra});
    const remove = try std.fmt.allocPrint(request, "remove {s} --json", .{extra});
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        for ([_][]const u8{ "", "list --json" }) |args| {
            const outcome = try execute(host, request, locale, .workspace, args);
            var snapshot = output_contracts.WorkspaceSnapshot.fromAccess(home.root, &host.runtime.workspace_access);
            snapshot.locale = locale;
            try expectSnapshotMatchesCanonical(alloc, outcome, "workspace", snapshot);
        }
        for ([_][]const u8{ add, remove, add, "clear --json" }, [_][]const u8{ "add", "remove", "add", "clear" }) |args, action| {
            const outcome = try execute(host, request, locale, .workspace, args);
            var snapshot = output_contracts.WorkspaceSnapshot.fromAccess(home.root, &host.runtime.workspace_access);
            snapshot.locale = locale;
            snapshot.mutation = .{
                .action = action,
                .path = if (std.mem.eql(u8, action, "clear")) null else extra,
                .saved_changed = true,
                .runtime_changed = true,
            };
            try expectSnapshotMatchesCanonical(alloc, outcome, "workspace", snapshot);
        }
    }
}

fn expectFailureSnapshotMatchesCli(alloc: Allocator, outcome: commands.Outcome, text: []const u8, snapshot: output_contracts.CommandFailureSnapshot) !void {
    try std.testing.expectEqualStrings(snapshot.kind, outcome.snapshot.snapshot_type);
    try std.testing.expectEqualStrings(text, outcome.snapshot.text.?);
    const json = try snapshot.renderJson(alloc);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(json, outcome.snapshot.json);
}

test "host computer error snapshots preserve canonical CLI messages and exclude inline secrets" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const request = arena.allocator();
    const Case = struct { args: []const u8, operation: computer_status.Operation, code: []const u8 };
    const cases = [_]Case{
        .{ .args = "status --bad --json", .operation = .status, .code = "InvalidComputerArgs" },
        .{ .args = "machines --probe --json", .operation = .machines, .code = "InvalidComputerArgs" },
    };
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        for (cases) |case| {
            const outcome = try execute(host, request, locale, .computer, case.args);
            // CLI JSON failures intentionally retain English diagnostic messages.
            const message = if (std.mem.eql(u8, case.code, "InvalidComputerArgs"))
                "invalid arguments"
            else
                try cli_messages.allocFormat(request, .en, .computer_failed, .{case.code});
            const text = if (std.mem.eql(u8, case.code, "InvalidComputerArgs"))
                cli_messages.text(locale, .computer_usage)
            else
                try cli_messages.allocFormat(request, locale, .computer_failed, .{case.code});
            try expectFailureSnapshotMatchesCli(alloc, outcome, text, .{
                .locale = locale,
                .kind = computerKind(case.operation),
                .message = message,
                .code = case.code,
            });
            try std.testing.expect(std.mem.find(u8, outcome.snapshot.json, "private-invalid-code") == null);
            try std.testing.expect(std.mem.find(u8, outcome.snapshot.text.?, "private-invalid-code") == null);
        }
    }
}

test "host workspace error snapshots retain localized CLI messages and canonical JSON" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const host = try testHost(alloc, &home.environ, home.root);
    defer alloc.destroy(host);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const request = arena.allocator();
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        const invalid = try execute(host, request, locale, .workspace, "unknown --json");
        try expectFailureSnapshotMatchesCli(alloc, invalid, app_messages.text(locale, .workspace_usage), .{
            .locale = locale,
            .kind = "workspace",
            .message = "invalid arguments",
            .code = "InvalidWorkspaceArgs",
        });
        host.running.store(true, .release);
        const busy = try execute(host, request, locale, .workspace, "clear --json");
        host.running.store(false, .release);
        try expectFailureSnapshotMatchesCli(alloc, busy, app_messages.text(locale, .workspace_busy), .{
            .locale = locale,
            .kind = "workspace",
            .message = app_messages.text(locale, .workspace_busy),
            .code = "SessionBusy",
        });
        const rejected = try execute(host, request, locale, .workspace, "add nonexistent --json");
        const message = try std.fmt.allocPrint(request, "{s}: {s}", .{
            app_messages.text(locale, .workspace_update_rejected),
            output_contracts.workspaceErrorMessageLocalized(error.PathNotFound, locale).?,
        });
        try expectFailureSnapshotMatchesCli(alloc, rejected, message, .{
            .locale = locale,
            .kind = "workspace",
            .message = message,
            .code = "PathNotFound",
        });
    }
}
