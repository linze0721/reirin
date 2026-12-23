const std = @import("std");
const builtin = @import("builtin");
const command_admission = @import("../permissions/command_admission.zig");
const command_contract = @import("command_contract.zig");
const command_environment = @import("command_environment.zig");
const command_runner = @import("command_runner.zig");
const contract = @import("managed_execution_contract.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const execution_router = @import("router.zig");
const local_executor = @import("local_executor.zig");
const io_mod = @import("../shared/io.zig");
const workspace_coordination = @import("../workspace/workspace_coordination.zig");
const types = @import("../shared/types.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const session_child_store = @import("../session/session_child_store.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const test_env = @import("../shared/test_env.zig");
const ui_wake = @import("../shared/ui_wake.zig");
const test_tier = @import("test_tier");

const Allocator = std.mem.Allocator;
/// Running, unread, and tombstone entries are bounded separately; see the
/// retention policy in managed_execution_contract.zig.
const max_entries = contract.max_live_entries +
    contract.max_unread_results +
    contract.max_tombstones;
const captured_stop_settle_timeout_ms: i64 = if (builtin.is_test)
    100
else
    command_runner.termination_settle_timeout_ms + 1_000;

/// A retained presentation callback. Execution identity and replay ownership
/// remain with the managed command when this binding changes.
pub const OutputBinding = struct {
    ctx: *anyopaque,
    on_output_chunk: command_runner.CommandOutputCallback,
};

pub const StartCapturedInput = struct {
    telemetry_ctx: telemetry.Context = .{},
    execution_id: []const u8,
    command: []const u8,
    cwd: []const u8,
    /// Owning workspace, which need not be the command cwd.
    workspace_root: ?[]const u8 = null,
    environment: command_environment.Environment,
    authority: command_admission.CommandExecutionAuthority,
    max_output_bytes: usize,
    timeout_ms: ?usize,
    command_artifact_dir: ?[]const u8,
    replay_capability: ?*const session_child_store.SessionChildCapability = null,
    output_chunk_lifecycle_id: ?types.ToolLifecycleId = null,
    /// Retained until command completion or Runtime.rebind_output_context.
    /// The caller must drain this context before destroying its owner.
    output_chunk_ctx: ?*anyopaque = null,
    on_output_chunk: ?command_runner.CommandOutputCallback = null,
    yield_time_ms: u32 = contract.default_yield_time_ms,
    /// Borrowed only for this startCaptured call's foreground wait. Yielded
    /// commands use Entry.cancel and never retain this pointer.
    cancel_flag: ?*std.atomic.Value(bool) = null,
};

pub const TtyCursor = struct {
    segment: u64 = 1,
    offset: u64 = 0,

    fn validate(self: TtyCursor) !void {
        if (self.segment == 0) return error.InvalidTtyCursor;
    }
};

pub const TtyUpdate = struct {
    execution_id: []const u8,
    command: []const u8,
    cwd: ?[]const u8 = null,
    state: SnapshotState,
    output: []const u8 = "",
    replay_output: ?[]const u8 = null,
    next_cursor: ?TtyCursor = null,
    output_incomplete: bool = false,
    error_name: ?[]const u8 = null,
    max_output_bytes: usize,
    published_running: bool,
    capacity_reserved: bool = false,
    replay_capability: ?*const session_child_store.SessionChildCapability = null,
};

pub const SnapshotState = union(enum) {
    running,
    completed: command_contract.CommandStatus,
    stopped: ?command_contract.CommandStatus,
    lost,
};

pub const Snapshot = struct {
    execution_id: []u8,
    command: []u8,
    cwd: []u8,
    retained: bool,
    state: SnapshotState,
    /// Runner-observed cancellation, independent of the final exit or signal.
    cancelled: bool = false,
    backend: contract.Backend = .captured,
    persistence: contract.Persistence = .process,
    output_delta: []u8,
    output_truncated: bool,
    output_incomplete: bool = false,
    duration_ms: ?u64 = null,
    timeout_ms: ?u64 = null,
    output_file: ?[]u8 = null,
    output_framed_bytes: usize = 0,
    stdout_bytes: usize = 0,
    stderr_bytes: usize = 0,
    error_name: ?[]u8 = null,

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        mem_utils.free(alloc, self.execution_id);
        mem_utils.free(alloc, self.command);
        mem_utils.free(alloc, self.cwd);
        mem_utils.free(alloc, self.output_delta);
        if (self.output_file) |value| mem_utils.free(alloc, value);
        if (self.error_name) |value| mem_utils.free(alloc, value);
        self.* = undefined;
    }
};

pub const PreparedSnapshot = struct {
    snapshot: Snapshot,
    reservation_id: u64,

    pub fn deinit(self: *PreparedSnapshot, alloc: Allocator) void {
        self.snapshot.deinit(alloc);
        self.* = undefined;
    }
};

fn findXmlOpenTagEnd(encoded: []const u8) ?usize {
    var in_quote: bool = false;
    for (encoded, 0..) |byte, idx| {
        if (byte == '"') {
            in_quote = !in_quote;
        } else if (byte == '>' and !in_quote) {
            return idx;
        }
    }
    return null;
}

pub fn modelOutputDelta(
    alloc: Allocator,
    encoded: []const u8,
) Allocator.Error!?[]u8 {
    if (std.mem.startsWith(u8, encoded, "<shell ") or std.mem.startsWith(u8, encoded, "<shell>")) {
        if (!std.mem.endsWith(u8, encoded, "</shell>")) return null;
        const close_tag = findXmlOpenTagEnd(encoded) orelse return null;
        const body_end = encoded.len - "</shell>".len;
        if (close_tag + 1 > body_end) return null;
        var body = encoded[close_tag + 1 .. body_end];
        if (std.mem.startsWith(u8, body, "\n")) body = body[1..];
        if (std.mem.eql(u8, body, "(no output)\n") or
            std.mem.eql(u8, body, "(running, no output yet)\n") or
            std.mem.eql(u8, body, "(no new output)\n") or
            std.mem.eql(u8, body, "(no printable output)\n"))
        {
            return try mem_utils.dupe(alloc, "");
        }
        return try mem_utils.dupe(alloc, body);
    }
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        alloc,
        encoded,
        .{},
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };
    const output_delta = switch (object.get("output_delta") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    return try mem_utils.dupe(alloc, output_delta);
}

pub const ListItem = struct {
    execution_id: []u8,
    command: []u8,
    state: SnapshotState,
    backend: contract.Backend,
    persistence: contract.Persistence,

    pub fn deinit(self: *ListItem, alloc: Allocator) void {
        mem_utils.free(alloc, self.execution_id);
        mem_utils.free(alloc, self.command);
        self.* = undefined;
    }
};

const CapturedAuthority = struct {
    route: local_executor.PreparedCommand,
};

const TtyAuthority = struct {
    session_id: []const u8,
    cursor: TtyCursor,
};

const BackendState = union(enum) {
    captured: CapturedAuthority,
    tty: TtyAuthority,
    tombstone,
};

const Entry = struct {
    telemetry_ctx: telemetry.Context = .{},
    runtime: *Runtime,
    arena: *std.heap.ArenaAllocator,
    execution_id: []const u8,
    command: []const u8,
    cwd: []const u8,
    workspace_root: []const u8 = "",
    writer_lease: ?workspace_coordination.Lease = null,
    environment: command_environment.Environment,
    process_environment: ?std.process.Environ.Map = null,
    diagnostic_path: ?[]const u8 = null,
    max_output_bytes: usize,
    timeout_ms: ?usize,
    command_artifact_dir: ?[]const u8,
    backend_kind: contract.Backend,
    persistence_kind: contract.Persistence,
    mutex: std.Io.Mutex = .init,
    state: contract.State = .starting,
    barrier: contract.CompletionBarrier = .{},
    backend_state: BackendState,
    output: std.ArrayList(u8) = .empty,
    replay_capture: ?*command_replay_store.Capture = null,
    replay_capability: ?*session_child_store.SessionChildCapability = null,
    output_chunk_lifecycle_id: ?types.ToolLifecycleId = null,
    /// Reads require this mutex or Runtime.mutex; binding changes require both.
    /// Held through presentation callbacks, never through capture/replay writes.
    output_chunk_mutex: std.Io.Mutex = .init,
    output_chunk_ctx: ?*anyopaque = null,
    on_output_chunk: ?command_runner.CommandOutputCallback = null,
    output_handle: ?[]const u8 = null,
    output_framed_bytes: usize = 0,
    stdout_bytes: usize = 0,
    stderr_bytes: usize = 0,
    output_truncated: bool = false,
    output_incomplete: bool = false,
    delivery: contract.DeliveryState = .{},
    active_waiter: ?u64 = null,
    preempted_waiter: ?u64 = null,
    result: ?command_contract.RunCommandResult = null,
    error_name: ?[]const u8 = null,
    cancel: std.atomic.Value(bool) = .init(false),
    force_cancel: std.atomic.Value(bool) = .init(false),
    start_gate: std.Io.Event = .unset,
    terminal_event: std.Io.Event = .unset,
    wait_epoch: std.atomic.Value(u32) = .init(0),
    /// Monotonic `io_mod.awakeMillis()` when the execution entry was created.
    started_at_ms: i64 = 0,
    /// Monotonic `io_mod.awakeMillis()` of the most recent captured output chunk.
    /// Guarded by `mutex`.
    last_output_ms: ?i64 = null,
    thread: ?std.Thread = null,
    /// Serializes joins of `thread`; see `Runtime.joinEntry`.
    join_mutex: std.Io.Mutex = .init,
    published_running: bool = false,
    tombstone_sequence: std.atomic.Value(u32) = .init(0),
    /// Order in which the execution became terminal; 0 while running.
    /// Guarded by `mutex`.
    finished_sequence: u64 = 0,
    active_operations: usize = 0,
    pending_delete: bool = false,

    fn init(runtime: *Runtime, input: StartCapturedInput) !*Entry {
        const entry = try runtime.alloc.create(Entry);
        errdefer runtime.alloc.destroy(entry);
        const arena = try runtime.alloc.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(runtime.alloc);
        errdefer {
            arena.deinit();
            runtime.alloc.destroy(arena);
        }
        const owned = arena.allocator();
        const workspace_root = try owned.dupe(u8, input.workspace_root orelse input.cwd);
        var writer_lease = try workspace_coordination.acquire_writer(owned, workspace_root);
        errdefer writer_lease.release();
        const command = try owned.dupe(u8, input.command);
        const cwd = try owned.dupe(u8, input.cwd);
        const execution_id = try owned.dupe(u8, input.execution_id);
        const environment = try dupeEnvironment(owned, input.environment);
        const process_environment = try io_mod.cloneEnvironMap(owned);
        const diagnostic_path = if (io_mod.scopedLogPath()) |path| try owned.dupe(u8, path) else null;
        const command_artifact_dir = if (input.command_artifact_dir) |path|
            try owned.dupe(u8, path)
        else
            null;
        const command_ctx = command_admission.CommandContext{
            .command = command,
            .resolved_cwd = cwd,
            .target_os = builtin.os.tag,
            .environment = environment,
        };
        const authority = rebindAuthority(input.authority, command_ctx);
        var route = try execution_router.prepareAuthorizedRoute(
            owned,
            command_ctx,
            authority,
        );
        errdefer route.deinit(owned);
        const replay_capability = try duplicateReplayCapability(
            runtime,
            input.replay_capability,
        );
        errdefer deinitReplayCapability(runtime, replay_capability);
        const replay_capture = if (replay_capability) |capability|
            try command_replay_store.Capture.create(owned, 0, capability)
        else
            try command_replay_store.Capture.createEphemeral(
                owned,
                0,
                &runtime.replay_store,
            );
        const output_chunk_lifecycle_id = if (input.output_chunk_lifecycle_id) |id|
            types.ToolLifecycleId{
                .turn_id = id.turn_id,
                .call_id = try owned.dupe(u8, id.call_id),
            }
        else
            null;
        var telemetry_ctx = input.telemetry_ctx;
        if (telemetry_ctx.session_id) |id| telemetry_ctx.session_id = try owned.dupe(u8, id);
        entry.* = .{
            .telemetry_ctx = telemetry_ctx,
            .runtime = runtime,
            .arena = arena,
            .execution_id = execution_id,
            .command = command,
            .cwd = cwd,
            .workspace_root = workspace_root,
            .writer_lease = writer_lease,
            .environment = environment,
            .process_environment = process_environment,
            .diagnostic_path = diagnostic_path,
            .max_output_bytes = input.max_output_bytes,
            .timeout_ms = input.timeout_ms,
            .command_artifact_dir = command_artifact_dir,
            .backend_kind = .captured,
            .persistence_kind = .process,
            .backend_state = .{ .captured = .{ .route = route } },
            .replay_capture = replay_capture,
            .replay_capability = replay_capability,
            .output_chunk_lifecycle_id = output_chunk_lifecycle_id,
            .output_chunk_ctx = input.output_chunk_ctx,
            .on_output_chunk = input.on_output_chunk,
            .started_at_ms = io_mod.awakeMillis(),
        };
        return entry;
    }

    fn initTty(runtime: *Runtime, input: TtyUpdate) !*Entry {
        if (input.next_cursor) |cursor| try cursor.validate();
        const entry = try runtime.alloc.create(Entry);
        errdefer runtime.alloc.destroy(entry);
        const arena = try runtime.alloc.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(runtime.alloc);
        errdefer {
            arena.deinit();
            runtime.alloc.destroy(arena);
        }
        const owned = arena.allocator();
        const execution_id = try owned.dupe(u8, input.execution_id);
        const command = try owned.dupe(u8, input.command);
        const cwd = try owned.dupe(u8, input.cwd orelse "");
        const replay_capability = try duplicateReplayCapability(
            runtime,
            input.replay_capability,
        );
        errdefer deinitReplayCapability(runtime, replay_capability);
        const replay_capture = if (replay_capability) |capability|
            try command_replay_store.Capture.create(owned, 0, capability)
        else
            try command_replay_store.Capture.createEphemeral(
                owned,
                0,
                &runtime.replay_store,
            );
        const raw_output = input.replay_output orelse input.output;
        if (raw_output.len != 0) {
            replay_capture.appendAccepted(owned, .stdout, raw_output);
        }
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(runtime.alloc);
        try output.appendSlice(runtime.alloc, input.output[0..@min(
            input.output.len,
            input.max_output_bytes,
        )]);
        const error_name = if (input.error_name) |value|
            try owned.dupe(u8, value)
        else
            null;
        entry.* = .{
            .runtime = runtime,
            .arena = arena,
            .execution_id = execution_id,
            .started_at_ms = io_mod.awakeMillis(),
            .command = command,
            .cwd = cwd,
            .environment = .legacy,
            .max_output_bytes = input.max_output_bytes,
            .timeout_ms = null,
            .command_artifact_dir = null,
            .backend_kind = .tty,
            .persistence_kind = .session,
            .state = contractStateFromSnapshot(input.state),
            .backend_state = .{ .tty = .{
                .session_id = execution_id,
                .cursor = input.next_cursor orelse .{},
            } },
            .output = output,
            .replay_capture = replay_capture,
            .replay_capability = replay_capability,
            .published_running = input.published_running,
            .output_truncated = input.output.len > input.max_output_bytes,
            .output_incomplete = input.output_incomplete,
            .stdout_bytes = raw_output.len,
            .error_name = error_name,
        };
        if (entry.isTerminal()) {
            entry.finalizeReplayLocked();
            entry.noteTerminalLocked();
        }
        return entry;
    }

    fn deinit(self: *Entry) void {
        std.debug.assert(self.active_operations == 0);
        std.debug.assert(self.thread == null);
        if (self.writer_lease) |*lease| lease.release();
        switch (self.backend_state) {
            .captured => |*captured| captured.route.deinit(self.arena.allocator()),
            .tty, .tombstone => {},
        }
        if (self.replay_capture) |capture| {
            capture.releaseRetained(self.arena.allocator());
        }
        deinitReplayCapability(self.runtime, self.replay_capability);
        self.output.deinit(self.runtime.alloc);
        self.arena.deinit();
        self.runtime.alloc.destroy(self.arena);
        self.runtime.alloc.destroy(self);
    }

    fn matchesCapturedInput(self: *const Entry, input: StartCapturedInput) bool {
        return self.backend_kind == .captured and
            std.mem.eql(u8, self.command, input.command) and
            std.mem.eql(u8, self.cwd, input.cwd) and
            std.mem.eql(u8, self.workspace_root, input.workspace_root orelse input.cwd) and
            self.environment.eql(input.environment) and
            self.max_output_bytes == input.max_output_bytes and
            self.timeout_ms == input.timeout_ms and
            mem_utils.optionalEql(self.command_artifact_dir, input.command_artifact_dir);
    }

    fn statusSnapshot(self: *Entry) SnapshotState {
        return switch (self.state) {
            .starting, .running, .stopping => .running,
            .completed => |status| .{ .completed = status },
            .stopped => |status| .{ .stopped = status },
            .lost => .lost,
        };
    }

    fn isTerminal(self: *Entry) bool {
        return self.state.isTerminal();
    }

    fn notifyWaitersLocked(self: *Entry, zio: std.Io) void {
        _ = self.wait_epoch.fetchAdd(1, .release);
        zio.futexWake(u32, &self.wait_epoch.raw, std.math.maxInt(u32));
    }

    /// Records when the execution first became terminal so unread results
    /// are evicted in finish order. Caller holds `mutex`.
    fn noteTerminalLocked(self: *Entry) void {
        if (self.finished_sequence != 0 or !self.isTerminal()) return;
        self.finished_sequence = self.runtime.next_finished_sequence.fetchAdd(1, .seq_cst);
        if (self.backend() == .captured) {
            const zio = io_mod.getIo();
            self.terminal_event.set(zio);
            self.notifyWaitersLocked(zio);
            self.runtime.capturedStatusChanged();
        }
    }

    fn backend(self: *const Entry) contract.Backend {
        return self.backend_kind;
    }

    fn persistence(self: *const Entry) contract.Persistence {
        return self.persistence_kind;
    }

    fn appendBoundedOutput(self: *Entry, chunk: []const u8) !void {
        const available = self.max_output_bytes -| self.output.items.len;
        const retained = @min(available, chunk.len);
        if (retained != 0) {
            try self.output.appendSlice(self.runtime.alloc, chunk[0..retained]);
        }
        if (retained != chunk.len) self.output_truncated = true;
    }

    fn appendOutput(raw: *anyopaque, _: ?@import("../shared/types.zig").ToolLifecycleId, stream: command_contract.CommandOutputStream, chunk: []const u8) !void {
        const self: *Entry = @ptrCast(@alignCast(raw));
        if (chunk.len == 0) return;
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.replay_capture) |capture| {
            capture.appendAccepted(self.arena.allocator(), stream, chunk);
        }
        switch (stream) {
            .stdout => self.stdout_bytes +|= chunk.len,
            .stderr => self.stderr_bytes +|= chunk.len,
        }
        try self.appendBoundedOutput(chunk);
        self.last_output_ms = io_mod.awakeMillis();
        self.notifyWaitersLocked(zio);
    }

    fn forwardOutput(raw: *anyopaque, lifecycle_id: ?types.ToolLifecycleId, stream: command_contract.CommandOutputStream, chunk: []const u8) !void {
        const self: *Entry = @ptrCast(@alignCast(raw));
        const zio = io_mod.getIo();
        self.output_chunk_mutex.lockUncancelable(zio);
        defer self.output_chunk_mutex.unlock(zio);
        const ctx = self.output_chunk_ctx orelse return;
        const callback = self.on_output_chunk orelse return;
        try callback(ctx, lifecycle_id, stream, chunk);
    }

    fn workerMain(self: *Entry) void {
        defer {
            if (self.writer_lease) |*lease| lease.release();
            self.writer_lease = null;
        }
        self.start_gate.waitUncancelable(io_mod.getIo());
        const captured = switch (self.backend_state) {
            .captured => |*value| value,
            .tty, .tombstone => return,
        };
        const forward_output = blk: {
            const zio = io_mod.getIo();
            self.output_chunk_mutex.lockUncancelable(zio);
            defer self.output_chunk_mutex.unlock(zio);
            break :blk self.output_chunk_ctx != null and self.on_output_chunk != null;
        };
        const started_ms = io_mod.milliTimestamp();
        const routed = local_executor.executePreparedCommand(.{
            .telemetry_ctx = self.telemetry_ctx,
            .workspace_root = self.workspace_root,
            .max_command_output_bytes = self.max_output_bytes,
            .cancel_flag = &self.cancel,
            .force_cancel_flag = &self.force_cancel,
            .output_chunk_lifecycle_id = self.output_chunk_lifecycle_id,
            .output_chunk_ctx = if (forward_output) self else null,
            .on_output_chunk = if (forward_output) forwardOutput else null,
            .accepted_output_chunk_ctx = self,
            .on_accepted_output_chunk = appendOutput,
            .callback_projection = .raw,
            .timeout_ms = self.timeout_ms,
            .timeout_started_ms = started_ms,
            .command_artifact_dir = self.command_artifact_dir,
        }, self.arena.allocator(), captured.route) catch |err| {
            const zio = io_mod.getIo();
            self.mutex.lockUncancelable(zio);
            self.finalizeReplayLocked();
            self.error_name = @errorName(err);
            telemetry.log(.err, "core", self.telemetry_ctx, "managed execution became lost boundary=worker_route execution_id={s} err={s}", .{ self.execution_id, @errorName(err) });
            self.state = state_for_worker_error(err);
            self.barrier.output_drained = true;
            self.noteTerminalLocked();
            self.mutex.unlock(zio);
            return;
        };

        const status = statusFromResult(self.execution_id, routed.result, self.telemetry_ctx);
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        self.finalizeReplayLocked();
        self.result = routed.result;
        var next = contract.transition(
            self.state,
            self.barrier,
            .{ .process_terminated = status },
        );
        next = contract.transition(next.state, next.barrier, .output_drained);
        self.state = next.state;
        self.barrier = next.barrier;
        self.noteTerminalLocked();
        self.mutex.unlock(zio);
    }

    fn finalizeReplayLocked(self: *Entry) void {
        if (self.output_handle != null) return;
        const capture = self.replay_capture orelse return;
        const replay = capture.retain(self.arena.allocator()) orelse return;
        switch (replay) {
            .available => |descriptor| {
                self.output_handle = self.arena.allocator().dupe(
                    u8,
                    descriptor.handle,
                ) catch |err| blk: {
                    telemetry.log(.warn, "core", self.telemetry_ctx, "managed execution replay handle retention failed err={s}", .{@errorName(err)});
                    break :blk null;
                };
                self.output_framed_bytes = descriptor.framed_bytes;
            },
            .unavailable => {},
        }
        capture.releaseRetained(self.arena.allocator());
    }
};

const TestRuntimeBoundary = enum {
    output_rebind_pinned,
    join_requested,
    join_acquired,
};

const TestRuntimeObserver = struct {
    ctx: *anyopaque,
    observe: *const fn (*anyopaque, *Entry, TestRuntimeBoundary) void,
};

/// A process group survives conversation replacement without moving a live
/// runtime's mutexes, threads, entry back-pointers, or replay capabilities.
pub const SharedRuntime = struct {
    alloc: Allocator,
    references: std.atomic.Value(usize) = .init(1),
    runtime: Runtime,

    pub fn create(alloc: Allocator) !*SharedRuntime {
        const shared = try alloc.create(SharedRuntime);
        shared.* = .{ .alloc = alloc, .runtime = Runtime.init(alloc) };
        return shared;
    }

    pub fn retain(self: *SharedRuntime) *SharedRuntime {
        const previous = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(previous != 0 and previous != std.math.maxInt(usize));
        return self;
    }

    pub fn release(self: *SharedRuntime) void {
        if (self.references.fetchSub(1, .acq_rel) != 1) return;
        self.runtime.deinit();
        self.alloc.destroy(self);
    }
};

pub const Runtime = struct {
    alloc: Allocator,
    mutex: std.Io.Mutex = .init,
    entries: [max_entries]?*Entry = @splat(null),
    next_reservation_id: u64 = 1,
    next_generated_id: u64 = 1,
    next_tombstone_sequence: std.atomic.Value(u32) = .init(1),
    next_finished_sequence: std.atomic.Value(u64) = .init(1),
    /// Ring of hashed ids most recently evicted as unread results, so a
    /// later read reports `ExecutionOutputExpired` instead of
    /// `ExecutionNotFound`. Zero marks an unused slot.
    expired_ids: [contract.max_expired_ids]u64 = @splat(0),
    expired_next: usize = 0,
    shutting_down: bool = false,
    replay_store: command_replay_store.EphemeralStore,
    short_handle_mutex: std.Io.Mutex = .init,
    next_short_handle_id: u64 = 0,
    pending_admissions: usize = 0,
    captured_status_dirty: std.atomic.Value(bool) = .init(false),
    test_observer: if (builtin.is_test) ?TestRuntimeObserver else void = if (builtin.is_test) null else {},

    inline fn observeTestBoundary(self: *Runtime, entry: *Entry, boundary: TestRuntimeBoundary) void {
        if (comptime builtin.is_test) {
            if (self.test_observer) |observer| observer.observe(observer.ctx, entry, boundary);
        }
    }

    pub fn init(alloc: Allocator) Runtime {
        return .{
            .alloc = alloc,
            .replay_store = command_replay_store.EphemeralStore.init(alloc),
        };
    }

    pub fn deinit(self: *Runtime) void {
        self.shutdown();
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        for (&self.entries) |*slot| {
            const entry = slot.* orelse continue;
            std.debug.assert(entry.active_operations == 0);
            slot.* = null;
            self.joinEntry(entry);
            entry.deinit();
        }
        self.replay_store.deinit();
        self.mutex.unlock(zio);
        self.* = undefined;
    }

    /// Atomically promotes a truncated command's random spool filename
    /// (`cmd-r<8hex>-<16hex>.bin`) to a self-encoding sequential short handle
    /// (`cmd-c{N}-<16hex>.bin`) while preserving SHA-256 content-digest auth.
    /// Stateless across 200K compaction and `--session` resume, and idempotent.
    pub fn promoteShortHandle(
        self: *Runtime,
        alloc: Allocator,
        capability: ?*session_child_store.SessionChildCapability,
        snapshot: *Snapshot,
    ) !void {
        const old_handle = snapshot.output_file orelse return;
        if (command_replay_store.extractShortOrdinal(old_handle) != null) return;
        const zio = io_mod.getIo();
        self.short_handle_mutex.lockUncancelable(zio);
        defer self.short_handle_mutex.unlock(zio);

        if (self.next_short_handle_id == 0) {
            var max_n: u64 = self.replay_store.maxShortOrdinal();
            if (capability) |cap| {
                if (cap.iterate(alloc, .command_artifacts)) |entries_val| {
                    var entries = entries_val;
                    defer entries.deinit();
                    for (entries.names) |name| {
                        if (command_replay_store.extractShortOrdinal(name)) |n| {
                            if (n > max_n) max_n = n;
                        }
                    }
                } else |_| {}
            }
            self.next_short_handle_id = max_n + 1;
        }

        // Preserve `-<16hex>.bin` digest suffix for saved artifacts, or `.bin` for ephemeral.
        const suffix: []const u8 = if (command_replay_store.hasContentDigest(old_handle)) blk: {
            const dash = std.mem.lastIndexOfScalar(u8, old_handle, '-') orelse return;
            break :blk old_handle[dash..];
        } else ".bin";

        var attempts: usize = 0;
        while (attempts < 1024) : (attempts += 1) {
            const id_num = self.next_short_handle_id;
            self.next_short_handle_id += 1;
            const new_handle = try std.fmt.allocPrint(alloc, "cmd-c{d}{s}", .{ id_num, suffix });
            errdefer mem_utils.free(alloc, new_handle);

            if (capability) |cap| {
                if (cap.stat(.command_artifacts, new_handle)) |_| {
                    mem_utils.free(alloc, new_handle);
                    continue;
                } else |err| switch (err) {
                    error.FileNotFound => {},
                    else => {
                        mem_utils.free(alloc, new_handle);
                        return;
                    },
                }
                cap.rename(.command_artifacts, old_handle, new_handle) catch {
                    mem_utils.free(alloc, new_handle);
                    return;
                };
            } else {
                self.replay_store.renameKey(old_handle, new_handle) catch |err| switch (err) {
                    error.ReplayNameCollision => {
                        mem_utils.free(alloc, new_handle);
                        continue;
                    },
                    else => {
                        mem_utils.free(alloc, new_handle);
                        return;
                    },
                };
            }

            // Update the live Entry's cached output_handle so subsequent reads are idempotent.
            self.mutex.lockUncancelable(zio);
            defer self.mutex.unlock(zio);
            for (self.entries) |maybe_entry| {
                const entry = maybe_entry orelse continue;
                if (std.mem.eql(u8, entry.execution_id, snapshot.execution_id)) {
                    entry.mutex.lockUncancelable(zio);
                    defer entry.mutex.unlock(zio);
                    if (entry.arena.allocator().dupe(u8, new_handle)) |entry_handle| {
                        entry.output_handle = entry_handle;
                    } else |_| {}
                    break;
                }
            }
            mem_utils.free(alloc, old_handle);
            snapshot.output_file = new_handle;
            return;
        }
    }

    pub fn generatedId(self: *Runtime, buffer: []u8) ![]const u8 {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const value = self.next_generated_id;
        self.next_generated_id +%= 1;
        if (self.next_generated_id == 0) self.next_generated_id = 1;
        return std.fmt.bufPrint(buffer, "shell-{d}", .{value});
    }

    pub fn replayStore(
        self: *Runtime,
    ) *command_replay_store.EphemeralStore {
        return &self.replay_store;
    }

    /// Replaces every retained callback belonging to old_ctx; null detaches it.
    /// Returns only after callbacks borrowing old_ctx have returned. Commands,
    /// cancellation state, handles, output reservations and replay are unchanged.
    ///
    /// First stop/join callers that could admit another command for old_ctx.
    /// Their startCaptured/wait calls must finish before freeing borrowed cancel
    /// flags; the managed worker itself uses only its entry-owned cancel flags.
    /// Call outside coordinator/session locks needed by callbacks, and never
    /// from a callback being rebound. Runtime must outlive this operation.
    pub fn rebind_output_context(
        self: *Runtime,
        old_ctx: *anyopaque,
        replacement: ?OutputBinding,
    ) void {
        const zio = io_mod.getIo();
        var retained: [max_entries]*Entry = undefined;
        var retained_len: usize = 0;
        self.mutex.lockUncancelable(zio);
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            if (entry.output_chunk_ctx != old_ctx) continue;
            entry.active_operations += 1;
            retained[retained_len] = entry;
            retained_len += 1;
        }
        self.mutex.unlock(zio);

        for (retained[0..retained_len]) |entry| {
            // No registry lock spans the drain: callbacks may query Runtime.
            self.observeTestBoundary(entry, .output_rebind_pinned);
            entry.output_chunk_mutex.lockUncancelable(zio);
            self.mutex.lockUncancelable(zio);
            // Another rebind may have won while we waited for the callback.
            if (entry.output_chunk_ctx == old_ctx) {
                entry.output_chunk_ctx = if (replacement) |binding| binding.ctx else null;
                entry.on_output_chunk = if (replacement) |binding| binding.on_output_chunk else null;
            }
            self.mutex.unlock(zio);
            entry.output_chunk_mutex.unlock(zio);
            self.releaseEntry(entry);
        }
    }

    pub fn startCaptured(
        self: *Runtime,
        alloc: Allocator,
        input: StartCapturedInput,
    ) !PreparedSnapshot {
        if (input.yield_time_ms > contract.max_yield_time_ms) {
            return error.InvalidYieldTime;
        }
        const admission = try self.admitCaptured(input);
        const entry = admission.entry;
        var published = false;
        errdefer if (admission.created and !published) {
            self.cancelUnpublished(entry.execution_id);
        };

        if (!admission.created) {
            published = true;
            return self.prepareSnapshot(alloc, entry.execution_id);
        }

        if (input.yield_time_ms == 0) {
            const prepared = try self.prepareSnapshot(alloc, entry.execution_id);
            const zio = io_mod.getIo();
            entry.mutex.lockUncancelable(zio);
            entry.published_running = true;
            entry.mutex.unlock(zio);
            self.capturedStatusChanged();
            published = true;
            entry.start_gate.set(zio);
            return prepared;
        }

        const zio = io_mod.getIo();
        entry.start_gate.set(zio);
        // If timeout_ms <= max_yield_time_ms and yield_time_ms covers timeout_ms,
        // wait an extra 5s (termination_settle_timeout_ms) so the command's own
        // timeout settles cleanly instead of auto-backgrounding into a ghost race.
        const effective_wait_ms: u64 = if (input.timeout_ms) |t_ms|
            if (t_ms <= contract.max_yield_time_ms and @as(u64, input.yield_time_ms) >= t_ms)
                @as(u64, input.yield_time_ms) + 5_000
            else
                input.yield_time_ms
        else
            input.yield_time_ms;
        const deadline = std.Io.Clock.Timestamp.fromNow(zio, .{
            .clock = .awake,
            .raw = .fromMilliseconds(@intCast(effective_wait_ms)),
        });
        while (!entry.terminal_event.isSet()) {
            var wake_deadline = deadline;
            if (input.cancel_flag) |flag| {
                if (flag.load(.seq_cst)) {
                    entry.cancel.store(true, .seq_cst);
                    self.joinEntry(entry);
                    break;
                }
                const now = std.Io.Clock.Timestamp.now(zio, .awake);
                if (!now.compare(.lt, deadline)) break;
                // The borrowed atomic has no wake signal. Recheck it within 5 ms,
                // but always let worker completion (including timeout) wake us sooner.
                const cancel_check = now.addDuration(.{ .clock = .awake, .raw = .fromMilliseconds(5) });
                if (cancel_check.compare(.lt, deadline)) wake_deadline = cancel_check;
            }
            entry.terminal_event.waitTimeout(zio, .{ .deadline = wake_deadline }) catch |err| switch (err) {
                error.Timeout => if (input.cancel_flag != null) continue else break,
                error.Canceled => return error.Canceled,
            };
            break;
        }

        const prepared = try self.prepareSnapshot(alloc, entry.execution_id);
        entry.mutex.lockUncancelable(zio);
        const backgrounded = !entry.isTerminal();
        if (backgrounded) entry.published_running = true;
        entry.mutex.unlock(zio);
        if (backgrounded) self.capturedStatusChanged();
        published = true;
        return prepared;
    }

    pub fn registerTty(
        self: *Runtime,
        alloc: Allocator,
        input: TtyUpdate,
    ) !PreparedSnapshot {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.shutting_down) {
            self.mutex.unlock(zio);
            return error.RuntimeStopping;
        }
        if (self.findEntryLocked(input.execution_id)) |existing| {
            if (input.capacity_reserved and self.pending_admissions != 0) {
                self.pending_admissions -= 1;
            }
            existing.active_operations += 1;
            self.mutex.unlock(zio);
            defer self.releaseEntry(existing);
            return self.updateTtyEntry(alloc, existing, input);
        }
        if (input.capacity_reserved) {
            if (self.pending_admissions == 0) {
                self.mutex.unlock(zio);
                return error.InvalidCapacityReservation;
            }
        } else if (input.state == .running and contract.decideAdmission(
            self.runningCountLocked() + self.pending_admissions,
        ) == .capacity_exhausted) {
            // Only a running session needs a live slot; an already finished
            // one is indexed as an unread result.
            self.mutex.unlock(zio);
            return error.ExecutionCapacityExceeded;
        }
        self.evictForAdmissionLocked();
        const slot = self.emptySlotLocked() orelse {
            self.mutex.unlock(zio);
            return error.ExecutionCapacityExceeded;
        };
        const entry = Entry.initTty(self, input) catch |err| {
            self.mutex.unlock(zio);
            return err;
        };
        entry.active_operations = 1;
        self.entries[slot] = entry;
        if (input.capacity_reserved) self.pending_admissions -= 1;
        self.mutex.unlock(zio);
        defer self.releaseEntry(entry);
        return self.prepareSnapshotForEntry(alloc, entry);
    }

    pub fn reserveTtyCapacity(self: *Runtime) !void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.shutting_down) return error.RuntimeStopping;
        if (contract.decideAdmission(
            self.runningCountLocked() + self.pending_admissions,
        ) == .capacity_exhausted) {
            return error.ExecutionCapacityExceeded;
        }
        self.pending_admissions += 1;
    }

    pub fn releaseTtyCapacity(self: *Runtime) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.pending_admissions != 0) self.pending_admissions -= 1;
    }

    pub fn updateTty(
        self: *Runtime,
        alloc: Allocator,
        input: TtyUpdate,
    ) !PreparedSnapshot {
        const entry = self.acquireEntry(input.execution_id) orelse
            return self.missingError(input.execution_id);
        defer self.releaseEntry(entry);
        return self.updateTtyEntry(alloc, entry, input);
    }

    pub fn observeTtyState(
        self: *Runtime,
        execution_id: []const u8,
        state: SnapshotState,
    ) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.backend() != .tty or entry.backend_state == .tombstone) {
            entry.mutex.unlock(zio);
            return;
        }
        entry.state = contractStateFromSnapshot(state);
        entry.noteTerminalLocked();
        entry.mutex.unlock(zio);
    }

    pub fn backendFor(
        self: *Runtime,
        execution_id: []const u8,
    ) ?contract.Backend {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.backend();
    }

    /// Copies retained captured-command metadata without reserving output or changing authority.
    /// The caller owns the returned bytes. Missing and TTY executions return null.
    pub fn captured_command_alloc(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
    ) Allocator.Error!?[]u8 {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        if (entry.backend() != .captured) return null;
        return try mem_utils.dupe(alloc, entry.command);
    }

    pub fn stateFor(
        self: *Runtime,
        execution_id: []const u8,
    ) ?SnapshotState {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.statusSnapshot();
    }

    pub fn ttyCursorFor(
        self: *Runtime,
        execution_id: []const u8,
    ) ?TtyCursor {
        const entry = self.acquireEntry(execution_id) orelse return null;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return switch (entry.backend_state) {
            .tty => |tty| tty.cursor,
            .captured, .tombstone => null,
        };
    }

    pub fn refreshTty(
        self: *Runtime,
        input: TtyUpdate,
    ) !void {
        const entry = self.acquireEntry(input.execution_id) orelse
            return self.missingError(input.execution_id);
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        try applyTtyUpdateLocked(entry, input);
    }

    pub fn retainedTerminalSnapshot(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
    ) !?PreparedSnapshot {
        const entry = self.acquireEntry(execution_id) orelse
            return self.missingError(execution_id);
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        const tombstone = entry.backend_state == .tombstone;
        entry.mutex.unlock(zio);
        if (!tombstone) return null;
        return try self.prepareSnapshotForEntry(alloc, entry);
    }

    pub fn isTombstone(
        self: *Runtime,
        execution_id: []const u8,
    ) bool {
        const entry = self.acquireEntry(execution_id) orelse return false;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.backend_state == .tombstone;
    }

    pub fn reserveExternalWait(
        self: *Runtime,
        execution_id: []const u8,
    ) !u64 {
        const entry = self.acquireEntry(execution_id) orelse
            return self.missingError(execution_id);
        defer self.releaseEntry(entry);
        const waiter_id = self.nextReservationId();
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        if (entry.active_waiter != null or entry.delivery.reservation != null) {
            return error.ExecutionBusy;
        }
        entry.active_waiter = waiter_id;
        return waiter_id;
    }

    pub fn externalWaitPreempted(
        self: *Runtime,
        execution_id: []const u8,
        waiter_id: u64,
    ) bool {
        const entry = self.acquireEntry(execution_id) orelse return true;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        return entry.preempted_waiter == waiter_id;
    }

    pub fn releaseExternalWait(
        self: *Runtime,
        execution_id: []const u8,
        waiter_id: u64,
    ) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        self.clearActiveWaiter(entry, waiter_id);
    }

    pub fn preemptWait(
        self: *Runtime,
        execution_id: []const u8,
    ) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.active_waiter) |waiter_id| {
            entry.preempted_waiter = waiter_id;
            entry.notifyWaitersLocked(zio);
        }
        entry.mutex.unlock(zio);
    }

    pub fn wait(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
        wait_ceiling_ms: u32,
        cancel_flag: ?*std.atomic.Value(bool),
    ) !PreparedSnapshot {
        return self.waitWithCondition(alloc, execution_id, wait_ceiling_ms, .{}, cancel_flag);
    }

    pub fn waitWithCondition(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
        wait_ceiling_ms: u32,
        condition: contract.WaitCondition,
        cancel_flag: ?*std.atomic.Value(bool),
    ) !PreparedSnapshot {
        if (wait_ceiling_ms > contract.max_wait_ceiling_ms) {
            return error.InvalidWaitCeiling;
        }
        try condition.validate();
        const entry = self.acquireEntry(execution_id) orelse return self.missingError(execution_id);
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        const waiter_id = self.nextReservationId();
        entry.mutex.lockUncancelable(zio);
        const captured = entry.backend() == .captured;
        if (!captured) {
            entry.mutex.unlock(zio);
            return error.TtyEffectRequired;
        }
        if (entry.active_waiter != null or entry.delivery.reservation != null) {
            entry.mutex.unlock(zio);
            return error.ExecutionBusy;
        }
        entry.active_waiter = waiter_id;
        entry.mutex.unlock(zio);
        defer self.clearActiveWaiter(entry, waiter_id);
        const started_ms = io_mod.awakeMillis();
        const deadline_ms = started_ms + @as(i64, wait_ceiling_ms);
        var scanned_output_len: usize = 0;
        while (true) {
            entry.mutex.lockUncancelable(zio);
            const terminal = entry.isTerminal();
            const preempted = entry.preempted_waiter == waiter_id;
            const text_matched = if (condition.wait_for_text) |needle| blk: {
                if (entry.output.items.len == scanned_output_len) break :blk false;
                const scan_start = @min(scanned_output_len, entry.output.items.len) -| (needle.len - 1);
                const found = std.mem.find(u8, entry.output.items[scan_start..], needle) != null;
                scanned_output_len = entry.output.items.len;
                break :blk found;
            } else false;
            const last_output_ms = entry.last_output_ms;
            const observed_epoch = entry.wait_epoch.load(.acquire);
            entry.mutex.unlock(zio);

            if (preempted) return error.WaitPreempted;
            if (terminal) break;
            if (cancel_flag) |flag| {
                if (flag.load(.seq_cst)) return error.Cancelled;
            }
            if (text_matched) break;

            const now_ms = io_mod.awakeMillis();
            if (now_ms >= deadline_ms) break;
            var remaining_ms: i64 = deadline_ms - now_ms;

            if (condition.wait_for_quiet_ms) |quiet_ms| {
                const quiet_anchor_ms = if (last_output_ms) |last| @max(started_ms, last) else started_ms;
                const quiet_deadline_ms = quiet_anchor_ms + @as(i64, quiet_ms);
                if (now_ms >= quiet_deadline_ms) break;
                remaining_ms = @min(remaining_ms, quiet_deadline_ms - now_ms);
            }

            const sleep_ms: i64 = if (cancel_flag != null) @min(remaining_ms, 5) else remaining_ms;
            try zio.futexWaitTimeout(u32, &entry.wait_epoch.raw, observed_epoch, .{
                .duration = .{
                    .clock = .awake,
                    .raw = .fromMilliseconds(sleep_ms),
                },
            });
        }
        return self.prepareSnapshotForEntry(alloc, entry);
    }

    pub fn stop(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
        force: bool,
    ) !PreparedSnapshot {
        return self.stop_with_ceiling(
            alloc,
            execution_id,
            force,
            captured_stop_settle_timeout_ms,
        );
    }

    fn stop_with_ceiling(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
        force: bool,
        settle_timeout_ms: i64,
    ) !PreparedSnapshot {
        const entry = self.acquireEntry(execution_id) orelse return self.missingError(execution_id);
        defer self.releaseEntry(entry);
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.backend() != .captured) {
            entry.mutex.unlock(zio);
            return error.TtyEffectRequired;
        }
        if (!entry.isTerminal()) {
            const next = contract.transition(entry.state, entry.barrier, .stop_requested);
            entry.state = next.state;
            entry.barrier = next.barrier;
            // Force only escalates: a later cooperative stop must not undo a
            // force-kill already requested, such as the one at process exit.
            if (force) entry.force_cancel.store(true, .seq_cst);
            entry.cancel.store(true, .seq_cst);
            if (entry.active_waiter) |waiter_id| {
                entry.preempted_waiter = waiter_id;
                entry.notifyWaitersLocked(zio);
            }
        }
        entry.mutex.unlock(zio);
        const started_ms = io_mod.milliTimestamp();
        while (true) {
            entry.mutex.lockUncancelable(zio);
            const terminal = entry.isTerminal();
            entry.mutex.unlock(zio);
            if (terminal) break;
            const now_ms = io_mod.milliTimestamp();
            if (stop_wait_expired(started_ms, now_ms, settle_timeout_ms)) {
                telemetry.log(.err, "core", entry.telemetry_ctx, "managed execution stop became lost boundary=settle_deadline execution_id={s} force={s}", .{ execution_id, if (force) "true" else "false" });
                var prepared = try self.prepareSnapshotForEntry(alloc, entry);
                if (prepared.snapshot.state == .running) {
                    prepared.snapshot.state = .lost;
                    prepared.snapshot.output_incomplete = true;
                    if (prepared.snapshot.error_name) |name| mem_utils.free(alloc, name);
                    prepared.snapshot.error_name = try alloc.dupe(
                        u8,
                        "StopSettlementTimedOut",
                    );
                }
                return prepared;
            }
            try io_mod.sleep(10 * std.time.ns_per_ms);
        }
        return self.prepareSnapshotForEntry(alloc, entry);
    }

    pub const RunningItem = struct {
        execution_id: []u8,
        /// Command prefix of at most `max_running_command_bytes` bytes.
        command: []u8,
        command_truncated: bool,
    };

    pub const RunningSummary = struct {
        /// Executions holding a live slot, including admissions still starting.
        running_count: usize,
        /// The first running executions in slot order, at most the requested limit.
        items: []RunningItem,

        pub fn deinit(self: *RunningSummary, alloc: Allocator) void {
            for (self.items) |item| {
                mem_utils.free(alloc, item.execution_id);
                mem_utils.free(alloc, item.command);
            }
            alloc.free(self.items);
            self.* = undefined;
        }
    };

    pub const max_running_command_bytes: usize = 80;

    /// Counts captured executions that run in the background: nonterminal
    /// and published to their caller. A command still inside its foreground
    /// yield wait belongs to the running turn and is not counted. TTY
    /// projections and pending capacity reservations are not included.
    pub fn runningCapturedCount(self: *Runtime) usize {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        var count: usize = 0;
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            if (entry.backend() == .captured and !entry.isTerminal() and entry.published_running) count += 1;
            entry.mutex.unlock(zio);
        }
        return count;
    }

    /// Stop processes already handed back as running; keep replay and the shared
    /// runtime usable in both the source and the new conversation.
    pub fn stopBackgroundProcesses(self: *Runtime) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            defer entry.mutex.unlock(zio);
            if (entry.backend() != .captured or entry.isTerminal() or !entry.published_running) continue;
            const next = contract.transition(entry.state, entry.barrier, .stop_requested);
            entry.state = next.state;
            entry.barrier = next.barrier;
            entry.cancel.store(true, .seq_cst);
            if (entry.active_waiter) |waiter| {
                entry.preempted_waiter = waiter;
                entry.notifyWaitersLocked(zio);
            }
        }
    }

    /// Drained by the UI's existing worker fact collector, including when no
    /// visible animation is scheduled. Multiple lifecycle changes coalesce.
    pub fn takeCapturedStatusChanged(self: *Runtime) bool {
        return self.captured_status_dirty.swap(false, .acq_rel);
    }

    fn capturedStatusChanged(self: *Runtime) void {
        self.captured_status_dirty.store(true, .release);
        ui_wake.notify();
    }

    /// Describes what occupies the live capacity so a capacity failure can
    /// name the executions to observe or stop. The caller owns the result.
    pub fn runningSummary(
        self: *Runtime,
        alloc: Allocator,
        max_items: usize,
    ) Allocator.Error!RunningSummary {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        var items: std.ArrayList(RunningItem) = .empty;
        errdefer {
            for (items.items) |item| {
                mem_utils.free(alloc, item.execution_id);
                mem_utils.free(alloc, item.command);
            }
            items.deinit(alloc);
        }
        var running_count: usize = self.pending_admissions;
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            defer entry.mutex.unlock(zio);
            if (entry.isTerminal()) continue;
            running_count += 1;
            if (items.items.len >= max_items) continue;
            const command = text_utils.utf8PrefixByBytes(
                entry.command,
                max_running_command_bytes,
            );
            const execution_id = try mem_utils.dupe(alloc, entry.execution_id);
            errdefer mem_utils.free(alloc, execution_id);
            const owned_command = try mem_utils.dupe(alloc, command);
            errdefer mem_utils.free(alloc, owned_command);
            try items.append(alloc, .{
                .execution_id = execution_id,
                .command = owned_command,
                .command_truncated = command.len != entry.command.len,
            });
        }
        return .{
            .running_count = running_count,
            .items = try items.toOwnedSlice(alloc),
        };
    }

    pub fn list(self: *Runtime, alloc: Allocator) ![]ListItem {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        var result: std.ArrayList(ListItem) = .empty;
        errdefer {
            for (result.items) |*item| item.deinit(alloc);
            result.deinit(alloc);
        }
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            defer entry.mutex.unlock(zio);
            if (entry.isTerminal() and
                (entry.backend() != .tty or entry.backend_state == .tombstone))
            {
                continue;
            }
            try result.append(alloc, .{
                .execution_id = try mem_utils.dupe(alloc, entry.execution_id),
                .command = try mem_utils.dupe(alloc, entry.command),
                .state = entry.statusSnapshot(),
                .backend = entry.backend(),
                .persistence = entry.persistence(),
            });
        }
        return result.toOwnedSlice(alloc);
    }

    pub fn commitDelivery(
        self: *Runtime,
        execution_id: []const u8,
        reservation_id: u64,
    ) !void {
        const entry = self.acquireEntry(execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        return self.commitEntryDelivery(entry, reservation_id);
    }

    fn commitEntryDelivery(
        self: *Runtime,
        entry: *Entry,
        reservation_id: u64,
    ) !void {
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        const reservation = entry.delivery.reservation orelse {
            entry.mutex.unlock(zio);
            return error.UnknownReservation;
        };
        const next = try entry.delivery.commit(reservation_id);
        const delivered: usize = @intCast(reservation.range.end - reservation.range.start);
        if (delivered > entry.output.items.len) {
            entry.mutex.unlock(zio);
            return error.InvalidOutputRange;
        }
        if (delivered != 0) {
            std.mem.copyForwards(
                u8,
                entry.output.items[0 .. entry.output.items.len - delivered],
                entry.output.items[delivered..],
            );
            entry.output.items.len -= delivered;
        }
        entry.delivery = next;
        entry.output_truncated = false;
        const terminal = entry.isTerminal();
        const should_remove = terminal and !entry.published_running;
        if (terminal and entry.published_running) self.clearAuthorityLocked(entry);
        entry.mutex.unlock(zio);
        if (should_remove) self.markDelete(entry);
    }

    pub fn cancelDelivery(
        self: *Runtime,
        execution_id: []const u8,
        reservation_id: u64,
    ) !void {
        const entry = self.acquireEntry(execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        return self.cancelEntryDelivery(entry, reservation_id);
    }

    fn cancelEntryDelivery(
        _: *Runtime,
        entry: *Entry,
        reservation_id: u64,
    ) !void {
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        entry.delivery = try entry.delivery.cancel(reservation_id);
        entry.mutex.unlock(zio);
    }

    pub fn commitReservation(
        self: *Runtime,
        reservation_id: u64,
    ) !void {
        const entry = self.acquireEntryForReservation(reservation_id) orelse
            return error.UnknownReservation;
        defer self.releaseEntry(entry);
        return self.commitEntryDelivery(entry, reservation_id);
    }

    pub fn cancelReservation(
        self: *Runtime,
        reservation_id: u64,
    ) !void {
        const entry = self.acquireEntryForReservation(reservation_id) orelse
            return error.UnknownReservation;
        defer self.releaseEntry(entry);
        return self.cancelEntryDelivery(entry, reservation_id);
    }

    pub fn shutdown(self: *Runtime) void {
        self.stopAllAndJoin(.cooperative);
    }

    /// Process exit: force-kill every live command's process group instead of
    /// granting the cooperative termination grace, then wait only for each
    /// worker thread to observe the kill so no command outlives reirin.
    pub fn terminateForProcessExit(self: *Runtime) void {
        self.stopAllAndJoin(.force);
    }

    const StopMode = enum { cooperative, force };

    fn stopAllAndJoin(self: *Runtime, mode: StopMode) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.shutting_down) {
            self.mutex.unlock(zio);
            return;
        }
        self.shutting_down = true;
        var live: [max_entries]*Entry = undefined;
        var live_len: usize = 0;
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            if (!entry.isTerminal()) {
                if (mode == .force) entry.force_cancel.store(true, .seq_cst);
                entry.cancel.store(true, .seq_cst);
                entry.start_gate.set(zio);
                live[live_len] = entry;
                live_len += 1;
            }
            entry.mutex.unlock(zio);
        }
        self.mutex.unlock(zio);
        for (live[0..live_len]) |entry| self.joinEntry(entry);
    }

    const AdmissionResult = struct {
        entry: *Entry,
        created: bool,
    };

    fn admitCaptured(self: *Runtime, input: StartCapturedInput) !AdmissionResult {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.shutting_down) return error.RuntimeStopping;
        if (self.findEntryLocked(input.execution_id)) |existing| {
            if (!existing.matchesCapturedInput(input)) {
                return error.ExecutionIdentityConflict;
            }
            return .{ .entry = existing, .created = false };
        }
        const running_count = self.runningCountLocked() + self.pending_admissions;
        if (contract.decideAdmission(running_count) == .capacity_exhausted) {
            return error.ExecutionCapacityExceeded;
        }
        self.evictForAdmissionLocked();
        const slot = self.emptySlotLocked() orelse return error.ExecutionCapacityExceeded;
        const entry = try Entry.init(self, input);
        self.entries[slot] = entry;
        if (comptime builtin.single_threaded) {
            self.entries[slot] = null;
            entry.deinit();
            return error.ManagedExecutionUnavailable;
        } else {
            var environment_scope = io_mod.bindEnvironmentWithLogPath(&entry.process_environment.?, entry.diagnostic_path);
            defer environment_scope.deinit();
            entry.thread = io_mod.spawnThread(.{}, Entry.workerMain, .{entry}) catch |err| {
                self.entries[slot] = null;
                entry.deinit();
                return err;
            };
        }
        const next = contract.transition(entry.state, entry.barrier, .child_started);
        entry.state = next.state;
        entry.barrier = next.barrier;
        self.capturedStatusChanged();
        return .{ .entry = entry, .created = true };
    }

    fn prepareSnapshot(
        self: *Runtime,
        alloc: Allocator,
        execution_id: []const u8,
    ) !PreparedSnapshot {
        const entry = self.acquireEntry(execution_id) orelse return error.ExecutionNotFound;
        defer self.releaseEntry(entry);
        return self.prepareSnapshotForEntry(alloc, entry);
    }

    fn prepareSnapshotForEntry(
        self: *Runtime,
        alloc: Allocator,
        entry: *Entry,
    ) !PreparedSnapshot {
        const reservation_id = self.nextReservationId();
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        defer entry.mutex.unlock(zio);
        entry.delivery = try entry.delivery.prepare(
            reservation_id,
            entry.delivery.committed + entry.output.items.len,
        );
        errdefer entry.delivery = entry.delivery.cancel(reservation_id) catch unreachable;
        const metadata = if (entry.result) |result|
            result.command_result orelse return error.InvalidCommandResult
        else
            null;
        const execution_id = try mem_utils.dupe(alloc, entry.execution_id);
        errdefer mem_utils.free(alloc, execution_id);
        const command = try mem_utils.dupe(alloc, entry.command);
        errdefer mem_utils.free(alloc, command);
        const cwd = try mem_utils.dupe(alloc, entry.cwd);
        errdefer mem_utils.free(alloc, cwd);
        const output_delta = try mem_utils.dupe(alloc, entry.output.items);
        errdefer mem_utils.free(alloc, output_delta);
        const output_file = if (entry.output_handle) |handle|
            try mem_utils.dupe(alloc, handle)
        else
            null;
        errdefer if (output_file) |value| mem_utils.free(alloc, value);
        const error_name = if (entry.error_name) |name|
            try mem_utils.dupe(alloc, name)
        else
            null;
        return .{
            .reservation_id = reservation_id,
            .snapshot = .{
                .execution_id = execution_id,
                .command = command,
                .cwd = cwd,
                .retained = entry.published_running or !entry.isTerminal(),
                .state = entry.statusSnapshot(),
                .cancelled = if (entry.result) |result| result.cancelled else false,
                .backend = entry.backend(),
                .persistence = entry.persistence(),
                .output_delta = output_delta,
                .output_truncated = entry.output_truncated or
                    if (metadata) |value| value.truncated else false,
                .output_incomplete = entry.output_incomplete or
                    if (metadata) |value| value.output_incomplete else false,
                .duration_ms = if (metadata) |value|
                    value.duration_ms
                else
                    @as(u64, @intCast(@max(@as(i64, 0), io_mod.awakeMillis() - entry.started_at_ms))),
                .timeout_ms = entry.timeout_ms,
                .output_file = output_file,
                .output_framed_bytes = entry.output_framed_bytes,
                .stdout_bytes = if (metadata) |value|
                    value.stdout_bytes
                else
                    entry.stdout_bytes,
                .stderr_bytes = if (metadata) |value|
                    value.stderr_bytes
                else
                    entry.stderr_bytes,
                .error_name = error_name,
            },
        };
    }

    fn updateTtyEntry(
        self: *Runtime,
        alloc: Allocator,
        entry: *Entry,
        input: TtyUpdate,
    ) !PreparedSnapshot {
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.backend() != .tty or entry.backend_state == .tombstone) {
            entry.mutex.unlock(zio);
            return error.InvalidBackend;
        }
        applyTtyUpdateLocked(entry, input) catch |err| {
            entry.mutex.unlock(zio);
            return err;
        };
        entry.mutex.unlock(zio);
        return self.prepareSnapshotForEntry(alloc, entry);
    }

    fn nextReservationId(self: *Runtime) u64 {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const result = self.next_reservation_id;
        self.next_reservation_id +%= 1;
        if (self.next_reservation_id == 0) self.next_reservation_id = 1;
        return result;
    }

    fn clearActiveWaiter(
        _: *Runtime,
        entry: *Entry,
        waiter_id: u64,
    ) void {
        const zio = io_mod.getIo();
        entry.mutex.lockUncancelable(zio);
        if (entry.active_waiter == waiter_id) entry.active_waiter = null;
        if (entry.preempted_waiter == waiter_id) entry.preempted_waiter = null;
        entry.mutex.unlock(zio);
    }

    fn cancelUnpublished(self: *Runtime, execution_id: []const u8) void {
        const entry = self.acquireEntry(execution_id) orelse return;
        entry.cancel.store(true, .seq_cst);
        entry.start_gate.set(io_mod.getIo());
        self.joinEntry(entry);
        self.markDelete(entry);
        self.releaseEntry(entry);
    }

    fn acquireEntry(self: *Runtime, execution_id: []const u8) ?*Entry {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const entry = self.findEntryLocked(execution_id) orelse return null;
        entry.active_operations += 1;
        return entry;
    }

    fn acquireEntryForReservation(
        self: *Runtime,
        reservation_id: u64,
    ) ?*Entry {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            const matches = if (entry.delivery.reservation) |reservation|
                reservation.waiter_id == reservation_id
            else
                false;
            entry.mutex.unlock(zio);
            if (matches) {
                entry.active_operations += 1;
                return entry;
            }
        }
        return null;
    }

    fn releaseEntry(self: *Runtime, entry: *Entry) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        std.debug.assert(entry.active_operations > 0);
        entry.active_operations -= 1;
        const destroy = entry.active_operations == 0 and entry.pending_delete;
        if (destroy) self.removeEntryLocked(entry);
        self.mutex.unlock(zio);
        if (destroy) {
            self.joinEntry(entry);
            entry.deinit();
        }
    }

    fn markDelete(self: *Runtime, entry: *Entry) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        entry.pending_delete = true;
        self.mutex.unlock(zio);
    }

    fn clearAuthorityLocked(self: *Runtime, entry: *Entry) void {
        if (entry.backend_state == .tombstone) return;
        self.joinEntry(entry);
        switch (entry.backend_state) {
            .captured => |*captured| captured.route.deinit(entry.arena.allocator()),
            .tty => {},
            .tombstone => unreachable,
        }
        if (entry.replay_capture) |capture| {
            capture.releaseRetained(entry.arena.allocator());
            entry.replay_capture = null;
        }
        deinitReplayCapability(self, entry.replay_capability);
        entry.replay_capability = null;
        entry.backend_state = .tombstone;
        entry.tombstone_sequence.store(
            self.next_tombstone_sequence.fetchAdd(1, .seq_cst),
            .seq_cst,
        );
    }

    /// Joins the entry's worker thread exactly once. A cancelled foreground
    /// wait and runtime shutdown can both reach this concurrently; the second
    /// caller blocks until the first join finishes, so every caller returns
    /// only after the thread has exited.
    fn joinEntry(self: *Runtime, entry: *Entry) void {
        const zio = io_mod.getIo();
        self.observeTestBoundary(entry, .join_requested);
        entry.join_mutex.lockUncancelable(zio);
        defer entry.join_mutex.unlock(zio);
        self.observeTestBoundary(entry, .join_acquired);
        if (entry.thread) |thread| {
            thread.join();
            entry.thread = null;
        }
    }

    fn findEntryLocked(self: *Runtime, execution_id: []const u8) ?*Entry {
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            if (std.mem.eql(u8, entry.execution_id, execution_id)) return entry;
        }
        return null;
    }

    /// Counts executions that hold a live slot: those whose process has not
    /// reached a terminal state. Finished executions with unread output and
    /// tombstones never hold one.
    fn runningCountLocked(self: *Runtime) usize {
        var count: usize = 0;
        const zio = io_mod.getIo();
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            if (!entry.isTerminal()) count += 1;
            entry.mutex.unlock(zio);
        }
        return count;
    }

    fn emptySlotLocked(self: *Runtime) ?usize {
        for (self.entries, 0..) |entry, index| {
            if (entry == null) return index;
        }
        return null;
    }

    /// Enforces the retention policy before one admission so finished work
    /// never blocks a new execution. Entries pinned by an operation, a
    /// delivery reservation, or a waiter are skipped and stay readable.
    fn evictForAdmissionLocked(self: *Runtime) void {
        while (self.evictOldestUnreadLocked()) {}
        while (self.evictOldestTombstoneLocked()) {}
    }

    /// Evicts the unread result that finished earliest while more than
    /// `max_unread_results` are held, remembering its id as expired. Returns
    /// whether an entry was evicted.
    fn evictOldestUnreadLocked(self: *Runtime) bool {
        const zio = io_mod.getIo();
        var unread_count: usize = 0;
        var oldest: ?*Entry = null;
        var oldest_sequence: u64 = 0;
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            entry.mutex.lockUncancelable(zio);
            defer entry.mutex.unlock(zio);
            if (entry.backend_state == .tombstone or !entry.isTerminal()) continue;
            unread_count += 1;
            // Unpublished results still belong to the call that started
            // them; that call delivers or deletes them.
            if (!entry.published_running or
                entry.active_operations != 0 or
                entry.pending_delete or
                entry.delivery.reservation != null or
                entry.active_waiter != null)
            {
                continue;
            }
            if (oldest == null or entry.finished_sequence < oldest_sequence) {
                oldest = entry;
                oldest_sequence = entry.finished_sequence;
            }
        }
        if (unread_count <= contract.max_unread_results) return false;
        const entry = oldest orelse return false;
        self.rememberExpiredLocked(entry.execution_id);
        self.removeEntryLocked(entry);
        // A terminal worker only releases its workspace lease before exit.
        self.joinEntry(entry);
        entry.deinit();
        return true;
    }

    /// Evicts the oldest unpinned tombstone while at least `max_tombstones`
    /// are held. Returns whether an entry was evicted.
    fn evictOldestTombstoneLocked(self: *Runtime) bool {
        var tombstone_count: usize = 0;
        var oldest: ?*Entry = null;
        for (self.entries) |candidate| {
            const entry = candidate orelse continue;
            if (entry.backend_state != .tombstone) continue;
            tombstone_count += 1;
            if (entry.active_operations != 0) continue;
            if (oldest == null or
                entry.tombstone_sequence.load(.seq_cst) <
                    oldest.?.tombstone_sequence.load(.seq_cst))
            {
                oldest = entry;
            }
        }
        if (tombstone_count < contract.max_tombstones) return false;
        const entry = oldest orelse return false;
        self.removeEntryLocked(entry);
        entry.deinit();
        return true;
    }

    /// Reports whether `execution_id` was evicted as an unread result within
    /// the last `max_expired_ids` evictions.
    pub fn isExpired(self: *Runtime, execution_id: []const u8) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const hash = expiredIdHash(execution_id);
        for (self.expired_ids) |value| {
            if (value == hash) return true;
        }
        return false;
    }

    /// Error for an id without an entry: an evicted unread result reports
    /// that its output expired instead of claiming it never existed.
    fn missingError(
        self: *Runtime,
        execution_id: []const u8,
    ) error{ ExecutionNotFound, ExecutionOutputExpired } {
        return if (self.isExpired(execution_id))
            error.ExecutionOutputExpired
        else
            error.ExecutionNotFound;
    }

    fn rememberExpiredLocked(self: *Runtime, execution_id: []const u8) void {
        self.expired_ids[self.expired_next] = expiredIdHash(execution_id);
        self.expired_next = (self.expired_next + 1) % contract.max_expired_ids;
    }

    fn removeEntryLocked(self: *Runtime, entry: *Entry) void {
        for (&self.entries) |*slot| {
            if (slot.* != entry) continue;
            slot.* = null;
            return;
        }
        unreachable;
    }
};

fn expiredIdHash(execution_id: []const u8) u64 {
    const hash = std.hash.Wyhash.hash(0, execution_id);
    // Zero marks an unused ring slot.
    return if (hash == 0) 1 else hash;
}

fn applyTtyUpdateLocked(entry: *Entry, input: TtyUpdate) !void {
    const tty = switch (entry.backend_state) {
        .tty => |*value| value,
        .captured, .tombstone => return error.InvalidBackend,
    };
    if (input.next_cursor) |cursor| {
        try cursor.validate();
        if (cursor.segment < tty.cursor.segment or
            (cursor.segment == tty.cursor.segment and
                cursor.offset < tty.cursor.offset))
        {
            return error.InvalidTtyCursor;
        }
        tty.cursor = cursor;
    }
    if (!entry.state.isTerminal()) {
        entry.state = contractStateFromSnapshot(input.state);
    }
    entry.published_running = entry.published_running or input.published_running;
    const replay_output = input.replay_output orelse input.output;
    if (replay_output.len != 0) {
        entry.stdout_bytes +|= replay_output.len;
        if (entry.replay_capture) |capture| {
            capture.appendAccepted(
                entry.arena.allocator(),
                .stdout,
                replay_output,
            );
        }
    }
    try entry.appendBoundedOutput(input.output);
    entry.output_truncated = entry.output_truncated or input.output_incomplete;
    entry.output_incomplete = entry.output_incomplete or input.output_incomplete;
    if (input.error_name) |error_name| {
        entry.error_name = try entry.arena.allocator().dupe(u8, error_name);
    }
    if (entry.isTerminal()) {
        entry.finalizeReplayLocked();
        entry.noteTerminalLocked();
    }
}

fn duplicateReplayCapability(
    runtime: *Runtime,
    source: ?*const session_child_store.SessionChildCapability,
) !?*session_child_store.SessionChildCapability {
    const value = source orelse return null;
    const owned = try runtime.alloc.create(
        session_child_store.SessionChildCapability,
    );
    errdefer runtime.alloc.destroy(owned);
    owned.* = try value.duplicate(runtime.alloc);
    return owned;
}

fn deinitReplayCapability(
    runtime: *Runtime,
    capability: ?*session_child_store.SessionChildCapability,
) void {
    const value = capability orelse return;
    value.deinit();
    runtime.alloc.destroy(value);
}

fn dupeEnvironment(
    alloc: Allocator,
    environment: command_environment.Environment,
) !command_environment.Environment {
    return switch (environment) {
        .legacy => .legacy,
        .workspace_clean => .workspace_clean,
        .clean => |path| .{ .clean = try mem_utils.dupe(alloc, path) },
        .user => |path| .{ .user = try mem_utils.dupe(alloc, path) },
    };
}

fn rebindAuthority(
    authority: command_admission.CommandExecutionAuthority,
    command_ctx: command_admission.CommandContext,
) command_admission.CommandExecutionAuthority {
    return switch (authority) {
        .direct_only => .{ .direct_only = .init(command_ctx) },
        .shell_allowed => |shell| .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = shell.source,
        } },
    };
}

fn statusFromResult(
    execution_id: []const u8,
    result: command_contract.RunCommandResult,
    telemetry_ctx: telemetry.Context,
) command_contract.CommandStatus {
    const command = result.command_result orelse {
        telemetry.log(.err, "core", telemetry_ctx, "managed execution termination indeterminate boundary=missing_command_result execution_id={s}", .{execution_id});
        return .indeterminate;
    };
    if (command.termination_indeterminate) {
        telemetry.log(.err, "core", telemetry_ctx, "managed execution termination indeterminate boundary=command_result execution_id={s}", .{execution_id});
        return .indeterminate;
    }
    if (command.exit_code) |code| return .{ .exit_code = code };
    if (command.signal) |signal| return .{ .signal = signal };
    return .finished;
}

fn state_for_worker_error(err: anyerror) contract.State {
    return if (err == error.TimeoutExpired)
        .{ .stopped = null }
    else
        .lost;
}

fn stop_wait_expired(started_ms: i64, now_ms: i64, settle_timeout_ms: i64) bool {
    return now_ms >= started_ms and
        now_ms - started_ms >= settle_timeout_ms;
}

fn contractStateFromSnapshot(state: SnapshotState) contract.State {
    return switch (state) {
        .running => .running,
        .completed => |status| .{ .completed = status },
        .stopped => |status| .{ .stopped = status },
        .lost => .lost,
    };
}

fn testAuthority(input: StartCapturedInput) command_admission.CommandExecutionAuthority {
    const ctx = command_admission.CommandContext{
        .command = input.command,
        .resolved_cwd = input.cwd,
        .target_os = builtin.os.tag,
        .environment = input.environment,
    };
    return .{ .shell_allowed = .{
        .fingerprint = .init(ctx),
        .source = .yolo,
    } };
}

const TestOutputOwner = struct {
    calls: std.atomic.Value(usize) = .init(0),
    entered: std.Io.Event = .unset,
    returned: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    block: bool = false,
    runtime: ?*Runtime = null,
    execution_id: []const u8 = "",
    saw_running: std.atomic.Value(bool) = .init(false),

    fn append(raw: *anyopaque, _: ?types.ToolLifecycleId, _: command_contract.CommandOutputStream, _: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        _ = self.calls.fetchAdd(1, .seq_cst);
        self.entered.set(io_mod.getIo());
        if (self.block) self.release.waitUncancelable(io_mod.getIo());
        if (self.runtime) |runtime| {
            // Detaching must not retain Runtime.mutex while draining us.
            const state = runtime.stateFor(self.execution_id);
            self.saw_running.store(state != null and state.? == .running, .release);
        }
        self.returned.set(io_mod.getIo());
    }
};

fn waitForTestOutput(event: *std.Io.Event) !void {
    try event.waitTimeout(std.testing.io, .{
        .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
    });
}

fn joinTestWorker(runtime: *Runtime, execution_id: []const u8) !void {
    const entry = runtime.acquireEntry(execution_id) orelse return error.TestUnexpectedResult;
    defer runtime.releaseEntry(entry);
    runtime.joinEntry(entry);
}

fn releaseTestFifo(dir: std.Io.Dir, path: []const u8) !void {
    const fifo = try dir.openFile(std.testing.io, path, .{ .mode = .write_only });
    defer fifo.close(std.testing.io);
    try fifo.writeStreamingAll(std.testing.io, "\n");
}

test "captured owner detach preserves running command output handle replay and cancellation ownership" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "captured shell execution requires POSIX");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var owner: TestOutputOwner = .{};
    var owner_cancel = std.atomic.Value(bool).init(false);
    var input = StartCapturedInput{
        .execution_id = "owner-carry-forward",
        .command = "mkfifo continue && printf 'before\\n' && read -r line < continue; printf 'after\\n'",
        .cwd = cwd,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 10_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
        .output_chunk_ctx = &owner,
        .on_output_chunk = TestOutputOwner.append,
        .cancel_flag = &owner_cancel,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    try waitForTestOutput(&owner.returned);

    // Once startCaptured yields, cancellation belongs to the entry, not the
    // root that launched it. Session replacement may cancel and free that root.
    owner_cancel.store(true, .seq_cst);
    runtime.rebind_output_context(&owner, null);
    try std.testing.expectEqual(SnapshotState.running, runtime.stateFor(input.execution_id).?);
    const before_detach = owner.calls.load(.acquire);
    var retained = try runtime.wait(alloc, input.execution_id, 0, null);
    defer retained.deinit(alloc);
    try std.testing.expectEqual(SnapshotState.running, retained.snapshot.state);
    try std.testing.expectEqualStrings("before\n", retained.snapshot.output_delta);
    try runtime.commitDelivery(retained.snapshot.execution_id, retained.reservation_id);

    try releaseTestFifo(tmp.dir, "continue");
    try joinTestWorker(&runtime, input.execution_id);
    var completed = try runtime.wait(alloc, input.execution_id, 0, null);
    defer completed.deinit(alloc);
    try std.testing.expectEqual(SnapshotState{ .completed = .{ .exit_code = 0 } }, completed.snapshot.state);
    try std.testing.expectEqualStrings("after\n", completed.snapshot.output_delta);
    try std.testing.expectEqual(before_detach, owner.calls.load(.acquire));
    const replay_handle = completed.snapshot.output_file orelse return error.TestUnexpectedResult;
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);
    try std.testing.expect(runtime.isTombstone(input.execution_id));
    const replay = try command_replay_store.readAgentPageEphemeral(alloc, runtime.replayStore(), replay_handle, 1, 4096);
    defer alloc.free(replay);
    // Agent replay pages preserve literal newlines without \x0a escaping.
    try std.testing.expect(std.mem.find(u8, replay, "\\x0a") == null);
    try std.testing.expect(std.mem.find(u8, replay, "before\n") != null);
    try std.testing.expect(std.mem.find(u8, replay, "after\n") != null);
}

test "captured owner rebind drains borrowed callback without holding runtime lock" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "captured shell execution requires POSIX");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var owner: TestOutputOwner = .{
        .block = true,
        .runtime = &runtime,
        .execution_id = "owner-rebind",
    };
    // Always release the callback before runtime teardown, including failures.
    defer owner.release.set(std.testing.io);
    var replacement: TestOutputOwner = .{};
    var input = StartCapturedInput{
        .execution_id = owner.execution_id,
        .command = "mkfifo continue && printf 'before\\n' && read -r line < continue; printf 'after\\n'",
        .cwd = cwd,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 10_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
        .output_chunk_ctx = &owner,
        .on_output_chunk = TestOutputOwner.append,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    try waitForTestOutput(&owner.entered);

    const Rebind = struct {
        runtime: *Runtime,
        owner: *TestOutputOwner,
        replacement: *TestOutputOwner,
        finished: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.runtime.rebind_output_context(self.owner, .{
                .ctx = self.replacement,
                .on_output_chunk = TestOutputOwner.append,
            });
            self.finished.set(std.testing.io);
        }
    };
    var rebind: Rebind = .{ .runtime = &runtime, .owner = &owner, .replacement = &replacement };
    var pinned: std.Io.Event = .unset;
    const Observe = struct {
        fn observe(raw: *anyopaque, _: *Entry, boundary: TestRuntimeBoundary) void {
            const event: *std.Io.Event = @ptrCast(@alignCast(raw));
            if (boundary == .output_rebind_pinned) event.set(std.testing.io);
        }
    };
    runtime.test_observer = .{ .ctx = &pinned, .observe = Observe.observe };
    defer runtime.test_observer = null;
    const thread = try io_mod.spawnThread(.{}, Rebind.run, .{&rebind});
    defer {
        owner.release.set(std.testing.io);
        thread.join();
    }
    try waitForTestOutput(&pinned);
    try std.testing.expect(!rebind.finished.isSet());
    owner.release.set(std.testing.io);
    try waitForTestOutput(&rebind.finished);
    try std.testing.expect(owner.returned.isSet());
    try std.testing.expect(owner.saw_running.load(.acquire));

    // A stale old-owner detach cannot clear the replacement owner's binding.
    runtime.rebind_output_context(&owner, null);
    try releaseTestFifo(tmp.dir, "continue");
    try joinTestWorker(&runtime, input.execution_id);
    var completed = try runtime.wait(alloc, input.execution_id, 0, null);
    defer completed.deinit(alloc);
    try std.testing.expectEqual(SnapshotState{ .completed = .{ .exit_code = 0 } }, completed.snapshot.state);
    try std.testing.expectEqual(@as(usize, 1), owner.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), replacement.calls.load(.acquire));
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);
    runtime.rebind_output_context(&replacement, null);
}

test "captured shutdown still stops an owner-detached command" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "captured shell execution requires POSIX");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var owner: TestOutputOwner = .{};
    var input = StartCapturedInput{
        .execution_id = "owner-detached-shutdown",
        .command = "mkfifo hold && printf 'ready\\n' && read -r line < hold",
        .cwd = lease_home.root,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = null,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
        .output_chunk_ctx = &owner,
        .on_output_chunk = TestOutputOwner.append,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    try waitForTestOutput(&owner.returned);
    runtime.rebind_output_context(&owner, null);
    try std.testing.expectEqual(SnapshotState.running, runtime.stateFor(input.execution_id).?);
    runtime.shutdown();
    var stopped = try runtime.wait(alloc, input.execution_id, 0, null);
    defer stopped.deinit(alloc);
    try std.testing.expect(stopped.snapshot.state != .running);
    try std.testing.expect(stopped.snapshot.state != .lost);
    try runtime.commitDelivery(stopped.snapshot.execution_id, stopped.reservation_id);
    try std.testing.expectError(error.RuntimeStopping, runtime.startCaptured(alloc, input));
}

test "foreground cancellation still stops a captured command before yielding" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "captured shell execution requires POSIX");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var owner: TestOutputOwner = .{ .block = true };
    var owner_cancel = std.atomic.Value(bool).init(false);
    var input = StartCapturedInput{
        .execution_id = "owner-foreground-cancel",
        .command = "mkfifo hold && printf 'ready\\n' && read -r line < hold",
        .cwd = lease_home.root,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = null,
        .command_artifact_dir = null,
        .yield_time_ms = 300_000,
        .output_chunk_ctx = &owner,
        .on_output_chunk = TestOutputOwner.append,
        .cancel_flag = &owner_cancel,
    };
    input.authority = testAuthority(input);
    const Foreground = struct {
        runtime: *Runtime,
        input: StartCapturedInput,
        result: ?PreparedSnapshot = null,
        finished: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.result = self.runtime.startCaptured(std.testing.allocator, self.input) catch null;
            self.finished.set(std.testing.io);
        }
    };
    var foreground: Foreground = .{ .runtime = &runtime, .input = input };
    const thread = try io_mod.spawnThread(.{}, Foreground.run, .{&foreground});
    defer {
        owner_cancel.store(true, .seq_cst);
        owner.release.set(std.testing.io);
        thread.join();
        if (foreground.result) |*result| result.deinit(alloc);
    }
    try waitForTestOutput(&owner.entered);
    owner_cancel.store(true, .seq_cst);
    owner.release.set(std.testing.io);
    try waitForTestOutput(&foreground.finished);
    const result = foreground.result orelse return error.TestUnexpectedResult;
    try std.testing.expect(result.snapshot.state != .running);
    try std.testing.expect(result.snapshot.state != .lost);
    runtime.rebind_output_context(&owner, null);
    try runtime.commitDelivery(result.snapshot.execution_id, result.reservation_id);
}

test "running captured count excludes TTY admissions and terminal results" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "captured shell execution requires POSIX");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    try std.testing.expectEqual(@as(usize, 0), runtime.runningCapturedCount());
    try std.testing.expect(!runtime.takeCapturedStatusChanged());

    try runtime.reserveTtyCapacity();
    defer runtime.releaseTtyCapacity();
    var tty = try runtime.registerTty(alloc, .{
        .execution_id = "captured-count-tty",
        .command = "interactive",
        .state = .running,
        .max_output_bytes = 64,
        .published_running = true,
    });
    defer tty.deinit(alloc);
    try runtime.commitDelivery(tty.snapshot.execution_id, tty.reservation_id);
    try std.testing.expectEqual(@as(usize, 0), runtime.runningCapturedCount());
    try std.testing.expect(!runtime.takeCapturedStatusChanged());

    var input = StartCapturedInput{
        .execution_id = "captured-count",
        .command = "while [ ! -f continue ]; do sleep 0.01; done",
        .cwd = cwd,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 1024,
        .timeout_ms = 10_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    try std.testing.expectEqual(@as(usize, 1), runtime.runningCapturedCount());
    try std.testing.expect(runtime.takeCapturedStatusChanged());
    try std.testing.expect(!runtime.takeCapturedStatusChanged());

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "continue", .data = "" });
    var completed = try runtime.wait(alloc, input.execution_id, 5_000, null);
    defer completed.deinit(alloc);
    try std.testing.expectEqual(SnapshotState{ .completed = .{ .exit_code = 0 } }, completed.snapshot.state);
    try std.testing.expectEqual(@as(usize, 0), runtime.runningCapturedCount());
    try std.testing.expect(runtime.takeCapturedStatusChanged());
    try std.testing.expect(!runtime.takeCapturedStatusChanged());
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);
    try std.testing.expect(runtime.isTombstone(input.execution_id));
    try std.testing.expectEqual(@as(usize, 0), runtime.runningCapturedCount());
    try std.testing.expect(!runtime.takeCapturedStatusChanged());
}

test "running captured count leaves out a command in its foreground wait and counts it once yielded" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "captured shell execution requires POSIX");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var owner: TestOutputOwner = .{};
    var input = StartCapturedInput{
        .execution_id = "captured-count-foreground",
        .command = "mkfifo continue && printf 'ready\\n' && read -r line < continue",
        .cwd = cwd,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 1024,
        .timeout_ms = 10_000,
        .command_artifact_dir = null,
        .yield_time_ms = 2_000,
        .output_chunk_ctx = &owner,
        .on_output_chunk = TestOutputOwner.append,
    };
    input.authority = testAuthority(input);
    const Foreground = struct {
        runtime: *Runtime,
        input: StartCapturedInput,
        result: ?PreparedSnapshot = null,
        finished: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.result = self.runtime.startCaptured(std.testing.allocator, self.input) catch null;
            self.finished.set(std.testing.io);
        }
    };
    var foreground: Foreground = .{ .runtime = &runtime, .input = input };
    const thread = try std.Thread.spawn(.{}, Foreground.run, .{&foreground});
    var joined = false;
    defer if (!joined) {
        releaseTestFifo(tmp.dir, "continue") catch {};
        thread.join();
        if (foreground.result) |*result| result.deinit(alloc);
    };

    // The command runs, but its turn is still waiting on it in the foreground.
    try waitForTestOutput(&owner.entered);
    try std.testing.expect(!foreground.finished.isSet());
    try std.testing.expectEqual(@as(usize, 0), runtime.runningCapturedCount());

    // Once the yield window passes, the command continues in the background.
    try waitForTestOutput(&foreground.finished);
    thread.join();
    joined = true;
    var started = foreground.result orelse return error.TestUnexpectedResult;
    defer started.deinit(alloc);
    try std.testing.expectEqual(SnapshotState.running, started.snapshot.state);
    runtime.rebind_output_context(&owner, null);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    try std.testing.expectEqual(@as(usize, 1), runtime.runningCapturedCount());
    try std.testing.expect(runtime.takeCapturedStatusChanged());

    try releaseTestFifo(tmp.dir, "continue");
    var completed = try runtime.wait(alloc, input.execution_id, 5_000, null);
    defer completed.deinit(alloc);
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);
    try std.testing.expectEqual(@as(usize, 0), runtime.runningCapturedCount());
}

test "captured managed execution yields one handle and delivers ordered output once" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi)
        return test_tier.skip(.platform_unsupported, "captured shell execution is unavailable on WASI");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var input = StartCapturedInput{
        .execution_id = "managed-yield",
        .command = "printf first; printf second",
        .cwd = lease_home.root,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 2_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try std.testing.expectEqual(SnapshotState.running, started.snapshot.state);
    try std.testing.expectEqualStrings("", started.snapshot.output_delta);
    try std.testing.expectEqual(@as(?[]u8, null), try runtime.captured_command_alloc(alloc, "missing"));
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, runtime.captured_command_alloc(failing.allocator(), input.execution_id));
    const command = (try runtime.captured_command_alloc(alloc, input.execution_id)).?;
    defer alloc.free(command);
    try std.testing.expectEqualStrings(input.command, command);
    command[0] = 'P';
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);

    var completed = try runtime.wait(alloc, input.execution_id, 2_000, null);
    defer completed.deinit(alloc);
    try std.testing.expectEqual(SnapshotState{ .completed = .{ .exit_code = 0 } }, completed.snapshot.state);
    try std.testing.expectEqualStrings("firstsecond", completed.snapshot.output_delta);
    const first_in_started = std.mem.find(u8, started.snapshot.output_delta, "first") != null;
    const first_in_completed = std.mem.find(u8, completed.snapshot.output_delta, "first") != null;
    const second_in_started = std.mem.find(u8, started.snapshot.output_delta, "second") != null;
    const second_in_completed = std.mem.find(u8, completed.snapshot.output_delta, "second") != null;
    try std.testing.expect(first_in_started != first_in_completed);
    try std.testing.expect(second_in_started != second_in_completed);
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);

    var repeated = try runtime.wait(alloc, input.execution_id, 0, null);
    defer repeated.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), repeated.snapshot.output_delta.len);
    try runtime.commitDelivery(repeated.snapshot.execution_id, repeated.reservation_id);
    const retained_command = (try runtime.captured_command_alloc(alloc, input.execution_id)).?;
    defer alloc.free(retained_command);
    try std.testing.expectEqualStrings(input.command, retained_command);
    try std.testing.expect(runtime.isTombstone(input.execution_id));
}

test "process-exit termination joins a command a cancelled foreground wait is already joining" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "captured shell execution requires POSIX");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var owner: TestOutputOwner = .{ .block = true };
    defer owner.release.set(std.testing.io);
    var cancel = std.atomic.Value(bool).init(false);
    var input = StartCapturedInput{
        .execution_id = "exit-while-cancelling",
        .command = "mkfifo hold && trap '' TERM && printf 'ready\\n' && read -r line < hold",
        .cwd = lease_home.root,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 30_000,
        .command_artifact_dir = null,
        .yield_time_ms = 30_000,
        .cancel_flag = &cancel,
        .output_chunk_ctx = &owner,
        .on_output_chunk = TestOutputOwner.append,
    };
    input.authority = testAuthority(input);

    const JoinObserver = struct {
        first_acquired: std.Io.Event = .unset,
        second_requested: std.Io.Event = .unset,
        requests: std.atomic.Value(usize) = .init(0),
        acquired: std.atomic.Value(usize) = .init(0),
        force_before_second: bool = false,
        second_contended: bool = false,

        fn observe(raw: *anyopaque, entry: *Entry, boundary: TestRuntimeBoundary) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (boundary) {
                .join_requested => {
                    if (self.requests.fetchAdd(1, .seq_cst) == 1) {
                        self.force_before_second = entry.force_cancel.load(.seq_cst);
                        const available = entry.join_mutex.tryLock();
                        if (available) entry.join_mutex.unlock(std.testing.io);
                        self.second_contended = !available;
                        self.second_requested.set(std.testing.io);
                    }
                },
                .join_acquired => {
                    if (self.acquired.fetchAdd(1, .seq_cst) == 0)
                        self.first_acquired.set(std.testing.io);
                },
                .output_rebind_pinned => {},
            }
        }
    };
    var observer: JoinObserver = .{};
    runtime.test_observer = .{ .ctx = &observer, .observe = JoinObserver.observe };
    defer runtime.test_observer = null;

    const Foreground = struct {
        runtime: *Runtime,
        input: StartCapturedInput,
        result: ?PreparedSnapshot = null,
        finished: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.result = self.runtime.startCaptured(std.testing.allocator, self.input) catch null;
            self.finished.set(std.testing.io);
        }
    };
    var foreground: Foreground = .{ .runtime = &runtime, .input = input };
    const foreground_thread = try io_mod.spawnThread(.{}, Foreground.run, .{&foreground});
    defer {
        cancel.store(true, .seq_cst);
        owner.release.set(std.testing.io);
        foreground_thread.join();
        if (foreground.result) |*result| result.deinit(alloc);
    }
    // The callback proves the shell installed its TERM trap, and keeps the
    // worker alive until both callers have reached the same join boundary.
    try waitForTestOutput(&owner.entered);
    cancel.store(true, .seq_cst);
    try waitForTestOutput(&observer.first_acquired);

    const ProcessExit = struct {
        runtime: *Runtime,
        finished: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.runtime.terminateForProcessExit();
            self.finished.set(std.testing.io);
        }
    };
    var process_exit: ProcessExit = .{ .runtime = &runtime };
    const exit_thread = try io_mod.spawnThread(.{}, ProcessExit.run, .{&process_exit});
    defer {
        owner.release.set(std.testing.io);
        exit_thread.join();
    }
    try waitForTestOutput(&observer.second_requested);
    // Force escalation precedes the contended join, rather than waiting for
    // the foreground caller's cooperative termination grace to expire.
    try std.testing.expect(observer.force_before_second);
    try std.testing.expect(observer.second_contended);
    try std.testing.expectEqual(@as(usize, 2), observer.requests.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), observer.acquired.load(.seq_cst));
    try std.testing.expect(!foreground.finished.isSet());
    try std.testing.expect(!process_exit.finished.isSet());
    try std.testing.expect(!owner.returned.isSet());

    owner.release.set(std.testing.io);
    try waitForTestOutput(&foreground.finished);
    try waitForTestOutput(&process_exit.finished);
    try std.testing.expectEqual(@as(usize, 2), observer.acquired.load(.seq_cst));
    const result = foreground.result orelse return error.TestUnexpectedResult;
    try std.testing.expect(result.snapshot.state != .running);
    try std.testing.expect(result.snapshot.state != .lost);
    try std.testing.expect(owner.returned.isSet());
    try runtime.commitDelivery(result.snapshot.execution_id, result.reservation_id);
}

test "captured stop returns lost when its worker cannot settle" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi)
        return test_tier.skip(.platform_unsupported, "captured shell execution is unavailable on WASI");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var owner: TestOutputOwner = .{ .block = true };
    defer owner.release.set(std.testing.io);
    var input = StartCapturedInput{
        .execution_id = "managed-stop-stalled",
        .command = "printf 'ready\\n'",
        .cwd = lease_home.root,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = null,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
        .output_chunk_ctx = &owner,
        .on_output_chunk = TestOutputOwner.append,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    try waitForTestOutput(&owner.entered);

    var stopped = try runtime.stop(alloc, input.execution_id, true);
    defer stopped.deinit(alloc);
    // stop must return its lost snapshot while the worker is still blocked,
    // without joining it or requiring the borrowed callback to return first.
    try std.testing.expect(!owner.returned.isSet());
    try std.testing.expectEqual(SnapshotState.lost, stopped.snapshot.state);
    try std.testing.expect(stopped.snapshot.output_incomplete);
    try std.testing.expectEqualStrings("StopSettlementTimedOut", stopped.snapshot.error_name orelse return error.TestUnexpectedResult);
    try runtime.commitDelivery(stopped.snapshot.execution_id, stopped.reservation_id);
    owner.release.set(std.testing.io);
    try joinTestWorker(&runtime, input.execution_id);
}

test "captured managed execution capacity rejects before spawn" {
    if (comptime builtin.os.tag == .wasi)
        return test_tier.skip(.platform_unsupported, "captured admission is unavailable on WASI");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var reservations: usize = 0;
    defer while (reservations != 0) {
        runtime.releaseTtyCapacity();
        reservations -= 1;
    };
    for (0..contract.max_live_entries) |_| {
        try runtime.reserveTtyCapacity();
        reservations += 1;
    }
    var overflow = StartCapturedInput{
        .execution_id = "managed-capacity-overflow",
        .command = "printf should-not-run",
        .cwd = lease_home.root,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 1024,
        .timeout_ms = 1_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    overflow.authority = testAuthority(overflow);
    try std.testing.expectError(
        error.ExecutionCapacityExceeded,
        runtime.startCaptured(alloc, overflow),
    );
}

fn startUnreadFinished(
    runtime: *Runtime,
    alloc: Allocator,
    cwd: []const u8,
    index: usize,
    id_buffer: []u8,
    command_buffer: []u8,
) ![]const u8 {
    const execution_id = try std.fmt.bufPrint(id_buffer, "unread-{d}", .{index});
    var owner: TestOutputOwner = .{ .block = true };
    defer {
        owner.release.set(std.testing.io);
        runtime.rebind_output_context(&owner, null);
    }
    var input = StartCapturedInput{
        .execution_id = execution_id,
        .command = try std.fmt.bufPrint(command_buffer, "printf out-{d}", .{index}),
        .cwd = cwd,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 1024,
        .timeout_ms = 10_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
        .output_chunk_ctx = &owner,
        .on_output_chunk = TestOutputOwner.append,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try std.testing.expectEqual(SnapshotState.running, started.snapshot.state);
    // Keep completion behind the initial running delivery: committing after
    // completion would clear authority and turn this into a tombstone.
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    owner.release.set(std.testing.io);
    try joinTestWorker(runtime, execution_id);
    try std.testing.expectEqual(
        SnapshotState{ .completed = .{ .exit_code = 0 } },
        runtime.stateFor(execution_id) orelse return error.TestUnexpectedResult,
    );
    try std.testing.expect(!runtime.isTombstone(execution_id));
    return execution_id;
}

test "finished unread executions never block admission and expire oldest first" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "captured shell execution requires POSIX");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    const unread_total = 70;
    var ids: [unread_total + 1][32]u8 = undefined;
    var id_lengths: [ids.len]usize = undefined;
    var command_buffer: [64]u8 = undefined;
    for (0..unread_total) |index| {
        const id = try startUnreadFinished(&runtime, alloc, lease_home.root, index + 1, &ids[index], &command_buffer);
        id_lengths[index] = id.len;
    }

    // The 71st command starts although 70 earlier ones finished unread.
    const last = try startUnreadFinished(
        &runtime,
        alloc,
        lease_home.root,
        unread_total + 1,
        &ids[unread_total],
        &command_buffer,
    );
    id_lengths[unread_total] = last.len;

    var expired: usize = 0;
    var readable: usize = 0;
    for (&ids, id_lengths, 0..) |*buffer, length, index| {
        const id = buffer[0..length];
        var prepared = runtime.wait(alloc, id, 0, null) catch |err| {
            try std.testing.expectEqual(error.ExecutionOutputExpired, err);
            try std.testing.expectError(
                error.ExecutionOutputExpired,
                runtime.retainedTerminalSnapshot(alloc, id),
            );
            try std.testing.expect(runtime.isExpired(id));
            // Eviction keeps the newest unread results.
            try std.testing.expectEqual(expired, index);
            expired += 1;
            continue;
        };
        defer prepared.deinit(alloc);
        var expected_buffer: [32]u8 = undefined;
        const expected = try std.fmt.bufPrint(&expected_buffer, "out-{d}", .{index + 1});
        try std.testing.expectEqualStrings(expected, prepared.snapshot.output_delta);
        try std.testing.expect(prepared.snapshot.state != .running);
        try runtime.commitDelivery(prepared.snapshot.execution_id, prepared.reservation_id);
        readable += 1;
    }
    try std.testing.expect(expired > 0);
    try std.testing.expect(readable >= contract.max_unread_results);
    try std.testing.expectEqual(ids.len, expired + readable);
    try std.testing.expectError(error.ExecutionNotFound, runtime.wait(alloc, "never-started", 0, null));
}

test "capacity is exhausted only by genuinely running executions" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "captured shell execution requires POSIX");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    var id_buffer: [32]u8 = undefined;
    var command_buffer: [64]u8 = undefined;
    // One finished unread result must not count against the running cap.
    _ = try startUnreadFinished(&runtime, alloc, lease_home.root, 0, &id_buffer, &command_buffer);
    for (0..contract.max_live_entries) |index| {
        const execution_id = try std.fmt.bufPrint(&id_buffer, "running-{d}", .{index});
        var input = StartCapturedInput{
            .execution_id = execution_id,
            .command = "sleep 30",
            .cwd = lease_home.root,
            .environment = .legacy,
            .authority = undefined,
            .max_output_bytes = 1024,
            .timeout_ms = 60_000,
            .command_artifact_dir = null,
            .yield_time_ms = 0,
        };
        input.authority = testAuthority(input);
        var started = try runtime.startCaptured(alloc, input);
        defer started.deinit(alloc);
        try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    }
    var overflow = StartCapturedInput{
        .execution_id = "running-overflow",
        .command = "printf should-not-run",
        .cwd = lease_home.root,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 1024,
        .timeout_ms = 1_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    overflow.authority = testAuthority(overflow);
    if (runtime.startCaptured(alloc, overflow)) |value| {
        var unexpected = value;
        defer unexpected.deinit(alloc);
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(error.ExecutionCapacityExceeded, err);
    }
    var summary = try runtime.runningSummary(alloc, 10);
    defer summary.deinit(alloc);
    try std.testing.expectEqual(contract.max_live_entries, summary.running_count);
    try std.testing.expectEqual(@as(usize, 10), summary.items.len);
    for (summary.items) |item| {
        try std.testing.expect(std.mem.startsWith(u8, item.execution_id, "running-"));
        try std.testing.expectEqualStrings("sleep 30", item.command);
        try std.testing.expect(!item.command_truncated);
    }

    // Stopping one running execution frees a slot even though its final
    // output stays unread.
    var stopped = try runtime.stop(alloc, "running-0", true);
    defer stopped.deinit(alloc);
    try runtime.cancelDelivery(stopped.snapshot.execution_id, stopped.reservation_id);
    try joinTestWorker(&runtime, "running-0");
    try std.testing.expect((runtime.stateFor("running-0") orelse return error.TestUnexpectedResult) != .running);
    var admitted = try runtime.startCaptured(alloc, overflow);
    defer admitted.deinit(alloc);
    try runtime.commitDelivery(admitted.snapshot.execution_id, admitted.reservation_id);
}

test "captured background execution holds the workspace writer lease until it completes" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "captured shell execution requires POSIX");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    const home = lease_home.home;
    const root = lease_home.root;

    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var owner: TestOutputOwner = .{};
    var input = StartCapturedInput{
        .execution_id = "managed-background-lease",
        .command = "mkfifo release && printf 'ready\\n' && read -r line < release",
        .cwd = root,
        .workspace_root = root,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 1024,
        .timeout_ms = 10_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
        .output_chunk_ctx = &owner,
        .on_output_chunk = TestOutputOwner.append,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try std.testing.expectEqual(SnapshotState.running, started.snapshot.state);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    try waitForTestOutput(&owner.returned);

    // The starting turn is gone; only the background entry owns a lease.
    var workspace = try workspace_coordination.Workspace.open(alloc, home, root);
    defer workspace.deinit(alloc);
    try std.testing.expectError(error.LockBusy, workspace.acquire_checkpoint());

    try releaseTestFifo(lease_home.tmp.dir, "workspace/release");
    // Joining also waits for the worker's deferred writer-lease release,
    // which follows publication of the terminal snapshot.
    try joinTestWorker(&runtime, input.execution_id);
    var completed = try runtime.wait(alloc, input.execution_id, 0, null);
    defer completed.deinit(alloc);
    try std.testing.expect(completed.snapshot.state != .running);
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);

    var checkpoint = try workspace.acquire_checkpoint();
    checkpoint.release();
}

test "captured managed execution exposes full output only by opaque replay handle" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi)
        return test_tier.skip(.platform_unsupported, "captured shell execution is unavailable on WASI");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var input = StartCapturedInput{
        .execution_id = "managed-large-output",
        .command = "i=0; while [ $i -lt 100 ]; do printf 'chunk-%03d\\n' \"$i\"; i=$((i+1)); done",
        .cwd = lease_home.root,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 64,
        .timeout_ms = 2_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    var completed = try runtime.wait(alloc, input.execution_id, 2_000, null);
    defer completed.deinit(alloc);
    try std.testing.expect(completed.snapshot.output_truncated);
    const handle = completed.snapshot.output_file orelse return error.TestExpectedEqual;
    try std.testing.expect(std.fs.path.dirname(handle) == null);
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);

    var reader = try command_replay_store.Reader.openEphemeralHandle(
        alloc,
        runtime.replayStore(),
        handle,
    );
    defer reader.deinit();
    var replay: std.ArrayList(u8) = .empty;
    defer replay.deinit(alloc);
    while (try reader.next(alloc)) |frame| {
        defer alloc.free(frame.payload);
        try replay.appendSlice(alloc, frame.payload);
    }
    try std.testing.expect(std.mem.find(u8, replay.items, "chunk-099") != null);
}

test "managed execution retains thirty two authority free terminal snapshots" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var ids: [contract.max_tombstones + 1][32]u8 = undefined;
    var id_lengths: [ids.len]usize = undefined;
    for (0..ids.len) |index| {
        const id = try std.fmt.bufPrint(&ids[index], "tty-tombstone-{d}", .{index});
        id_lengths[index] = id.len;
        var prepared = try runtime.registerTty(alloc, .{
            .execution_id = id,
            .command = "true",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .max_output_bytes = 64,
            .published_running = true,
        });
        defer prepared.deinit(alloc);
        try runtime.commitDelivery(
            prepared.snapshot.execution_id,
            prepared.reservation_id,
        );
    }
    try std.testing.expectError(
        error.ExecutionNotFound,
        runtime.retainedTerminalSnapshot(alloc, ids[0][0..id_lengths[0]]),
    );
    var retained = (try runtime.retainedTerminalSnapshot(
        alloc,
        ids[ids.len - 1][0..id_lengths[id_lengths.len - 1]],
    )).?;
    defer retained.deinit(alloc);
    try std.testing.expect(retained.snapshot.state != .running);
    try runtime.commitDelivery(
        retained.snapshot.execution_id,
        retained.reservation_id,
    );
}

test "delivery reservation pins a tombstone across capacity eviction" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var ids: [contract.max_tombstones + 1][32]u8 = undefined;
    var lengths: [ids.len]usize = undefined;
    for (0..contract.max_tombstones) |index| {
        const id = try std.fmt.bufPrint(&ids[index], "tty-pinned-{d}", .{index});
        lengths[index] = id.len;
        var prepared = try runtime.registerTty(alloc, .{
            .execution_id = id,
            .command = "true",
            .state = .{ .completed = .{ .exit_code = 0 } },
            .max_output_bytes = 64,
            .published_running = true,
        });
        defer prepared.deinit(alloc);
        try runtime.commitDelivery(
            prepared.snapshot.execution_id,
            prepared.reservation_id,
        );
    }

    var reserved = (try runtime.retainedTerminalSnapshot(
        alloc,
        ids[0][0..lengths[0]],
    )).?;
    defer reserved.deinit(alloc);
    const pinned = runtime.acquireEntryForReservation(
        reserved.reservation_id,
    ) orelse return error.TestExpectedEqual;
    defer runtime.releaseEntry(pinned);

    const replacement_id = try std.fmt.bufPrint(
        &ids[contract.max_tombstones],
        "tty-pinned-{d}",
        .{contract.max_tombstones},
    );
    lengths[contract.max_tombstones] = replacement_id.len;
    var replacement = try runtime.registerTty(alloc, .{
        .execution_id = replacement_id,
        .command = "true",
        .state = .{ .completed = .{ .exit_code = 0 } },
        .max_output_bytes = 64,
        .published_running = true,
    });
    defer replacement.deinit(alloc);
    try runtime.commitDelivery(
        replacement.snapshot.execution_id,
        replacement.reservation_id,
    );

    try runtime.commitEntryDelivery(pinned, reserved.reservation_id);
    var retained = (try runtime.retainedTerminalSnapshot(
        alloc,
        ids[0][0..lengths[0]],
    )).?;
    defer retained.deinit(alloc);
    try runtime.commitDelivery(
        retained.snapshot.execution_id,
        retained.reservation_id,
    );
    try std.testing.expectError(
        error.ExecutionNotFound,
        runtime.retainedTerminalSnapshot(
            alloc,
            ids[1][0..lengths[1]],
        ),
    );
}

test "terminal tombstone retains raw output behind an opaque replay handle" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var prepared = try runtime.registerTty(alloc, .{
        .execution_id = "tty-replay",
        .command = "full-screen-command",
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output = "current screen",
        .replay_output = "raw-frame-one\nraw-frame-two\n",
        .max_output_bytes = 8,
        .published_running = true,
    });
    defer prepared.deinit(alloc);
    const handle = prepared.snapshot.output_file orelse
        return error.TestExpectedEqual;
    try std.testing.expect(prepared.snapshot.output_truncated);
    try runtime.commitDelivery(
        prepared.snapshot.execution_id,
        prepared.reservation_id,
    );
    var reader = try command_replay_store.Reader.openEphemeralHandle(
        alloc,
        runtime.replayStore(),
        handle,
    );
    defer reader.deinit();
    const frame = (try reader.next(alloc)) orelse return error.TestExpectedEqual;
    defer alloc.free(frame.payload);
    try std.testing.expectEqualStrings(
        "raw-frame-one\nraw-frame-two\n",
        frame.payload,
    );
}

test "terminal tombstone releases consumed replay authority" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var prepared = try runtime.registerTty(alloc, .{
        .execution_id = "tty-saved-replay",
        .command = "saved-replay-command",
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output = "current screen",
        .replay_output = "durable raw output\n",
        .max_output_bytes = 64,
        .published_running = true,
        .replay_capability = &capability,
    });
    defer prepared.deinit(alloc);
    const handle = prepared.snapshot.output_file orelse
        return error.TestExpectedEqual;
    try runtime.commitDelivery(
        prepared.snapshot.execution_id,
        prepared.reservation_id,
    );

    const entry = runtime.acquireEntry(prepared.snapshot.execution_id) orelse
        return error.TestExpectedEqual;
    defer runtime.releaseEntry(entry);
    try std.testing.expect(entry.backend_state == .tombstone);
    try std.testing.expect(entry.replay_capture == null);
    try std.testing.expect(entry.replay_capability == null);

    var reader = try command_replay_store.Reader.openHandle(
        alloc,
        &capability,
        handle,
    );
    defer reader.deinit();
    const frame = (try reader.next(alloc)) orelse return error.TestExpectedEqual;
    defer alloc.free(frame.payload);
    try std.testing.expectEqualStrings("durable raw output\n", frame.payload);
}

test "TTY cursor advances monotonically and delivers each delta once" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var started = try runtime.registerTty(alloc, .{
        .execution_id = "tty-cursor",
        .command = "interactive",
        .state = .running,
        .next_cursor = .{ .segment = 1, .offset = 5 },
        .max_output_bytes = 64,
        .published_running = true,
    });
    defer started.deinit(alloc);
    try runtime.commitDelivery(
        started.snapshot.execution_id,
        started.reservation_id,
    );
    try std.testing.expectEqual(@as(?[]u8, null), try runtime.captured_command_alloc(alloc, "tty-cursor"));

    try runtime.refreshTty(.{
        .execution_id = "tty-cursor",
        .command = "interactive",
        .state = .running,
        .output = "ab",
        .replay_output = "ab",
        .next_cursor = .{ .segment = 1, .offset = 7 },
        .max_output_bytes = 64,
        .published_running = true,
    });
    var delivered = try runtime.updateTty(alloc, .{
        .execution_id = "tty-cursor",
        .command = "interactive",
        .state = .running,
        .next_cursor = .{ .segment = 1, .offset = 7 },
        .max_output_bytes = 64,
        .published_running = true,
    });
    defer delivered.deinit(alloc);
    try std.testing.expectEqualStrings("ab", delivered.snapshot.output_delta);
    try runtime.commitDelivery(
        delivered.snapshot.execution_id,
        delivered.reservation_id,
    );
    try std.testing.expectEqual(
        TtyCursor{ .segment = 1, .offset = 7 },
        runtime.ttyCursorFor("tty-cursor").?,
    );
    try std.testing.expectError(error.InvalidTtyCursor, runtime.refreshTty(.{
        .execution_id = "tty-cursor",
        .command = "interactive",
        .state = .running,
        .next_cursor = .{ .segment = 1, .offset = 6 },
        .max_output_bytes = 64,
        .published_running = true,
    }));
}

fn checkSnapshotAllocationFailures(alloc: Allocator, runtime: *Runtime) !void {
    var prepared = try runtime.prepareSnapshot(alloc, "snapshot-oom");
    defer prepared.deinit(alloc);
    defer runtime.cancelDelivery(prepared.snapshot.execution_id, prepared.reservation_id) catch unreachable;
    try std.testing.expectEqualStrings("snapshot-oom", prepared.snapshot.execution_id);
    try std.testing.expectEqualStrings("interactive", prepared.snapshot.command);
    try std.testing.expectEqualStrings("/workspace", prepared.snapshot.cwd);
    try std.testing.expectEqualStrings("OutputInterrupted", prepared.snapshot.error_name.?);
    try std.testing.expectEqualStrings("snapshot-output", prepared.snapshot.output_delta);
}

test "snapshot allocation failure releases owned strings and delivery reservation" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var started = try runtime.registerTty(alloc, .{
        .execution_id = "snapshot-oom",
        .command = "interactive",
        .cwd = "/workspace",
        .state = .running,
        .max_output_bytes = 64,
        .published_running = true,
    });
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    try runtime.refreshTty(.{
        .execution_id = "snapshot-oom",
        .command = "interactive",
        .cwd = "/workspace",
        .state = .running,
        .output = "snapshot-output",
        .replay_output = "snapshot-output",
        .error_name = "OutputInterrupted",
        .next_cursor = .{ .segment = 1, .offset = 15 },
        .max_output_bytes = 64,
        .published_running = true,
    });
    try std.testing.checkAllAllocationFailures(alloc, checkSnapshotAllocationFailures, .{&runtime});
}

test "waitWithCondition rejects invalid wait conditions before lookup" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    try std.testing.expectError(
        error.InvalidWaitCondition,
        runtime.waitWithCondition(alloc, "missing", 1_000, .{ .wait_for_text = "" }, null),
    );
    try std.testing.expectError(
        error.InvalidWaitCondition,
        runtime.waitWithCondition(alloc, "missing", 1_000, .{ .wait_for_quiet_ms = 0 }, null),
    );
}

test "waitWithCondition returns early on wait_for_text match and on wait_for_quiet_ms silence" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "captured shell execution requires POSIX");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    var input = StartCapturedInput{
        .execution_id = "wait-condition-early",
        .command = "mkfifo done && printf 'boot\\n' && printf 'SERVER_READY\\n' && read -r _ < done",
        .cwd = cwd,
        .environment = .legacy,
        .authority = undefined,
        .max_output_bytes = 4096,
        .timeout_ms = 15_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    };
    input.authority = testAuthority(input);
    var started = try runtime.startCaptured(alloc, input);
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    var done_released = false;
    defer if (!done_released) releaseTestFifo(tmp.dir, "done") catch {};

    var matched = try runtime.waitWithCondition(
        alloc,
        input.execution_id,
        10_000,
        .{ .wait_for_text = "SERVER_READY" },
        null,
    );
    defer matched.deinit(alloc);
    try std.testing.expectEqual(SnapshotState.running, matched.snapshot.state);
    try std.testing.expect(std.mem.find(u8, matched.snapshot.output_delta, "SERVER_READY") != null);
    try runtime.commitDelivery(matched.snapshot.execution_id, matched.reservation_id);

    // While blocked on `done` with no further output, wait_for_quiet_ms returns once silent.
    var quiet = try runtime.waitWithCondition(
        alloc,
        input.execution_id,
        10_000,
        .{ .wait_for_quiet_ms = 80 },
        null,
    );
    defer quiet.deinit(alloc);
    try std.testing.expectEqual(SnapshotState.running, quiet.snapshot.state);
    try runtime.commitDelivery(quiet.snapshot.execution_id, quiet.reservation_id);
    done_released = true;
    try releaseTestFifo(tmp.dir, "done");
    var completed = try runtime.wait(alloc, input.execution_id, 5_000, null);
    defer completed.deinit(alloc);
    try std.testing.expectEqual(SnapshotState{ .completed = .{ .exit_code = 0 } }, completed.snapshot.state);
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);
}

test "modelOutputDelta extracts XML shell bodies across sentinels nested tags and quoted attrs" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: ?[]const u8 }{
        .{ .input = "<shell exit_code=\"0\">\nhello\n</shell>", .expected = "hello\n" },
        .{ .input = "<shell exit_code=\"0\">\n</shell>\n</shell>", .expected = "</shell>\n" },
        .{ .input = "<shell exit_code=\"0\" cmd=\"echo a > b\">\nhi\n</shell>", .expected = "hi\n" },
        .{ .input = "<shell status=\"failed\" output_incomplete=\"true\">\n[note] incomplete\nline\n</shell>", .expected = "[note] incomplete\nline\n" },
        .{ .input = "<shell exit_code=\"0\" cmd=\"true\">\n(no output)\n</shell>", .expected = "" },
        .{ .input = "<shell state=\"running\">\n(running, no output yet)\n</shell>", .expected = "" },
        .{ .input = "<shell exit_code=\"0\">\n(no new output)\n</shell>", .expected = "" },
        .{ .input = "<shell exit_code=\"0\">\n(no printable output)\n</shell>", .expected = "" },
        .{ .input = "<shell></shell>", .expected = "" },
        .{ .input = "<shell exit_code=\"0\">\nunclosed", .expected = null },
        .{ .input = "<shell </shell>", .expected = null },
    };
    for (cases) |case| {
        const actual = try modelOutputDelta(alloc, case.input);
        defer if (actual) |value| alloc.free(value);
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, actual orelse return error.TestUnexpectedResult);
        } else {
            try std.testing.expect(actual == null);
        }
    }
}
