const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../../shared/mem_utils.zig");
const skill_contract = @import("../../skills/skill_contract.zig");
const types = @import("../../shared/types.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const io_mod = @import("../../shared/io.zig");
const workspace_files = @import("../../workspace/workspace_files.zig");
const otel = @import("../../telemetry/telemetry.zig");

const runtime_deps = @import("deps.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");
const speculation_runtime = @import("speculation.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const PermissionGrant = types.PermissionGrant;
const ToolCall = types.ToolCall;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;

pub fn isReadOnlyCall(registry: tool_dispatch.Registry, call: ToolCall) bool {
    if (call.native != null or call.provider_result != null) return false;

    const tool = registry.lookup(call.name) orelse return false;
    // Turn control and evidence are permission-read-only but execution-ordered:
    // array order selects the finish/done condition and enforces decision limits.
    return switch (tool.executor_kind) {
        .glob_files => tool.activity_kind == .list,
        .read_file,
        .read_tool_result,
        .grep_files,
        .skill,
        .web_fetch,
        .web_search,
        .gateway,
        .ask_model,
        => tool.activity_kind == .read,
        else => false,
    };
}

pub fn parallelReadOnlyPrefixLen(registry: tool_dispatch.Registry, calls: []const ToolCall) usize {
    var len: usize = 0;
    while (len < calls.len and isReadOnlyCall(registry, calls[len])) : (len += 1) {}
    return len;
}

pub const GroupKind = enum { none, read_only };

pub const LeadingGroup = struct {
    kind: GroupKind = .none,
    len: usize = 0,
};

pub fn leadingParallelGroup(
    registry: tool_dispatch.Registry,
    calls: []const ToolCall,
) LeadingGroup {
    const read_only_len = parallelReadOnlyPrefixLen(registry, calls);
    if (read_only_len > 0) return .{ .kind = .read_only, .len = read_only_len };
    return .{};
}

pub const ParallelToolResult = struct {
    call_id: []const u8,
    tool_name: []const u8,
    execution: ToolExecutionResult,
};

pub const ParallelToolAttempt = union(enum) {
    completed: ParallelToolResult,
    cancelled,
};

pub const ParallelRunResult = struct {
    attempts: []ParallelToolAttempt,
    first_cancelled_index: ?usize = null,

    pub fn deinit(self: *ParallelRunResult, alloc: Allocator) void {
        for (self.attempts) |attempt| freeParallelToolAttempt(alloc, attempt);
        mem_utils.free(alloc, self.attempts);
        self.* = undefined;
    }
};

pub const ParallelHookExecContext = struct {
    skill_locations: ?*const skill_contract.Locations = null,
    banned_skill_names: []const []const u8 = &.{},
    /// Borrowed from the native group until every worker has joined.
    workspace_discovery_memo: ?*workspace_files.DiscoveryMemo = null,
    hooks: *const AgentRuntimeDeps,
    turn_capture: ?*@import("turn_capture.zig").TurnCapture = null,
    turn_id: u64,
    step_id: u64 = 0,
    telemetry_ctx: otel.Context = .{},
    root_user_intent_context: []const u8,
    current_turn_messages: []const ChatMessage,
    session_grants: []const PermissionGrant,
    permission_mode: types.PermissionMode,
    advertised_dynamic_tool_names: []const []const u8,
    max_tool_result_bytes: usize,
    classification_complete: []const bool = &.{},
    speculation: ?*speculation_runtime.Speculation = null,
    mutation_epoch: u64 = 0,
    ask_model_turn: ?*@import("ask_model_executor.zig").AskModelTurn = null,
    turn_deadline_ms: ?i64 = null,
    native_vision: bool = false,
};

const ParallelExecuteFn = *const fn (*anyopaque, Allocator, ToolCall, usize) anyerror!ToolExecutionResult;
const ParallelFormatErrorFn = *const fn (*anyopaque, Allocator, []const u8, anyerror) anyerror![]const u8;
const ParallelAttemptObserverFn = *const fn (*anyopaque, Allocator, ToolCall, ParallelToolAttempt, usize) void;

pub const ParallelAttemptObserver = struct {
    ctx: *anyopaque,
    notify: ParallelAttemptObserverFn,
};

pub const ParallelRunOptions = struct {
    telemetry_ctx: otel.Context = .{},
    exec_ctx: *anyopaque,
    execute: ParallelExecuteFn,
    format_ctx: *anyopaque,
    format_error: ParallelFormatErrorFn,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    attempt_observer: ?ParallelAttemptObserver = null,
};

const ParallelCompletionState = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
};

const ParallelWorkerSlot = struct {
    arena_state: std.heap.ArenaAllocator,
    thread: ?std.Thread = null,
    result: ?ToolExecutionResult = null,
    err: ?anyerror = null,
    owner_cancelled_at_error: bool = false,
    completed: bool = false,
    observed: bool = false,
};

pub fn runSequentialCalls(
    alloc: Allocator,
    calls: []const ToolCall,
    options: ParallelRunOptions,
) Allocator.Error!ParallelRunResult {
    const attempts = try alloc.alloc(ParallelToolAttempt, calls.len);
    var initialized: usize = 0;
    errdefer {
        for (attempts[0..initialized]) |attempt| freeParallelToolAttempt(alloc, attempt);
        mem_utils.free(alloc, attempts);
    }

    var first_cancelled_index: ?usize = null;
    for (calls, 0..) |call, index| {
        var scratch_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer mem_utils.deinit_arena(scratch_state);
        const scratch = scratch_state.allocator();
        const attempt: ParallelToolAttempt = if (cancelRequested(options.cancel_flag)) cancelled: {
            if (first_cancelled_index == null) first_cancelled_index = index;
            break :cancelled .cancelled;
        } else completed: {
            const execution = options.execute(options.exec_ctx, scratch, call, index) catch |err| blk: {
                otel.log(.err, "tool", options.telemetry_ctx, "sequential tool execution failed call_id={s} name={s} err={s}", .{ call.id, call.name, @errorName(err) });
                const output = options.format_error(options.format_ctx, scratch, call.name, err) catch |format_err| fallback: {
                    otel.log(.err, "tool", options.telemetry_ctx, "tool error formatting failed call_id={s} name={s} err={s}", .{ call.id, call.name, @errorName(format_err) });
                    break :fallback try std.fmt.allocPrint(scratch, "Tool execution failed: {s}", .{@errorName(err)});
                };
                break :blk ToolExecutionResult{
                    .status = .failure,
                    .model_output = output,
                };
            };
            break :completed .{
                .completed = try duplicateParallelToolResult(alloc, call, execution),
            };
        };
        attempts[index] = attempt;
        initialized += 1;
        observeParallelAttempt(options, alloc, call, attempt, index);
    }
    return .{ .attempts = attempts, .first_cancelled_index = first_cancelled_index };
}

pub fn runParallelCalls(
    alloc: Allocator,
    calls: []const ToolCall,
    options: ParallelRunOptions,
) Allocator.Error!ParallelRunResult {
    var completion_state = ParallelCompletionState{};
    const slots = try alloc.alloc(ParallelWorkerSlot, calls.len);
    defer mem_utils.free(alloc, slots);
    for (slots) |*slot| {
        slot.* = .{ .arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator) };
    }
    defer {
        for (slots) |*slot| {
            if (slot.thread) |thread| thread.join();
            slot.arena_state.deinit();
        }
    }

    const initialized = try alloc.alloc(bool, calls.len);
    defer mem_utils.free(alloc, initialized);
    @memset(initialized, false);
    const attempts = try alloc.alloc(ParallelToolAttempt, calls.len);
    errdefer {
        for (attempts, initialized) |attempt, is_initialized| {
            if (is_initialized) freeParallelToolAttempt(alloc, attempt);
        }
        mem_utils.free(alloc, attempts);
    }

    for (calls, 0..) |call, index| {
        slots[index].thread = io_mod.spawnThread(.{}, parallelWorkerMain, .{ &completion_state, &slots[index], options, call, index }) catch |err| {
            otel.log(.err, "tool", options.telemetry_ctx, "parallel tool worker start failed call_id={s} name={s} err={s}", .{ call.id, call.name, @errorName(err) });
            return error.OutOfMemory;
        };
    }

    var completed_count: usize = 0;
    var first_cancelled_index: ?usize = null;
    while (completed_count < calls.len) : (completed_count += 1) {
        const index = waitForCompletedSlot(&completion_state, slots);
        const slot = &slots[index];
        if (slot.thread) |thread| {
            thread.join();
            slot.thread = null;
        }
        const attempt = try materializeParallelAttempt(alloc, calls[index], slot, options);
        attempts[index] = attempt;
        initialized[index] = true;
        if (attempt == .cancelled) {
            first_cancelled_index = if (first_cancelled_index) |current|
                @min(current, index)
            else
                index;
        }
        observeParallelAttempt(options, alloc, calls[index], attempt, index);
    }

    return .{
        .attempts = attempts,
        .first_cancelled_index = first_cancelled_index,
    };
}

fn parallelWorkerMain(
    completion_state: *ParallelCompletionState,
    slot: *ParallelWorkerSlot,
    options: ParallelRunOptions,
    call: ToolCall,
    index: usize,
) void {
    defer markParallelWorkerCompleted(completion_state, slot);
    if (cancelRequested(options.cancel_flag)) {
        slot.err = error.Cancelled;
        slot.owner_cancelled_at_error = true;
        return;
    }
    const worker_alloc = slot.arena_state.allocator();
    slot.result = options.execute(options.exec_ctx, worker_alloc, call, index) catch |err| {
        slot.err = err;
        slot.owner_cancelled_at_error =
            err == error.Cancelled and cancelRequested(options.cancel_flag);
        return;
    };
}

fn markParallelWorkerCompleted(state: *ParallelCompletionState, slot: *ParallelWorkerSlot) void {
    const io = io_mod.getIo();
    state.mutex.lockUncancelable(io);
    slot.completed = true;
    state.changed.broadcast(io);
    state.mutex.unlock(io);
}

fn waitForCompletedSlot(state: *ParallelCompletionState, slots: []ParallelWorkerSlot) usize {
    const io = io_mod.getIo();
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    while (true) {
        for (slots, 0..) |*slot, index| {
            if (!slot.completed or slot.observed) continue;
            slot.observed = true;
            return index;
        }
        state.changed.waitUncancelable(io, &state.mutex);
    }
}

fn materializeParallelAttempt(
    alloc: Allocator,
    call: ToolCall,
    slot: *const ParallelWorkerSlot,
    options: ParallelRunOptions,
) !ParallelToolAttempt {
    if (slot.err) |err| {
        if (err == error.Cancelled and slot.owner_cancelled_at_error) return .cancelled;
        otel.log(.err, "tool", options.telemetry_ctx, "parallel tool execution failed call_id={s} name={s} err={s}", .{ call.id, call.name, @errorName(err) });
    }

    var formatted_failure: ?[]const u8 = null;
    defer if (formatted_failure) |output| mem_utils.free(alloc, output);
    const execution: ToolExecutionResult = if (slot.err) |err| .{
        .status = .failure,
        .model_output = blk: {
            const output = options.format_error(options.format_ctx, alloc, call.name, err) catch |format_err| fallback: {
                otel.log(.err, "tool", options.telemetry_ctx, "tool error formatting failed call_id={s} name={s} err={s}", .{ call.id, call.name, @errorName(format_err) });
                break :fallback try std.fmt.allocPrint(
                    alloc,
                    "Tool execution failed: {s}; additionally failed to format error: {s}",
                    .{ @errorName(err), @errorName(format_err) },
                );
            };
            formatted_failure = output;
            break :blk output;
        },
    } else slot.result.?;
    return .{ .completed = try duplicateParallelToolResult(alloc, call, execution) };
}

fn observeParallelAttempt(
    options: ParallelRunOptions,
    alloc: Allocator,
    call: ToolCall,
    attempt: ParallelToolAttempt,
    index: usize,
) void {
    const observer = options.attempt_observer orelse return;
    observer.notify(observer.ctx, alloc, call, attempt, index);
}

fn cancelRequested(cancel_flag: ?*std.atomic.Value(bool)) bool {
    return if (cancel_flag) |flag| flag.load(.seq_cst) else false;
}

pub fn parallelHookExecute(ctx: *anyopaque, alloc: Allocator, call: ToolCall, index: usize) !ToolExecutionResult {
    const exec_ctx: *ParallelHookExecContext = @ptrCast(@alignCast(ctx));
    const speculation: runtime_tool_contracts.SpeculationLookup = if (exec_ctx.speculation) |state|
        state.lookup(alloc, call, null, exec_ctx.mutation_epoch)
    else
        .{};
    return speculation_runtime.dispatch(exec_ctx.hooks, .{
        .speculation = speculation,
        .ask_model_turn = exec_ctx.ask_model_turn,
        .turn_deadline_ms = exec_ctx.turn_deadline_ms,
        .native_vision = exec_ctx.native_vision,
        .skill_locations = exec_ctx.skill_locations,
        .banned_skill_names = exec_ctx.banned_skill_names,
        .turn_capture = exec_ctx.turn_capture,
        .workspace_discovery_memo = exec_ctx.workspace_discovery_memo,
        .call_allocator = alloc,
        .result_allocator = alloc,
        .call = call,
        .authority = .ordinary,
        .permission_mode = exec_ctx.permission_mode,
        .root_user_intent_context = exec_ctx.root_user_intent_context,
        .current_turn_messages = exec_ctx.current_turn_messages,
        .session_grants = exec_ctx.session_grants,
        .advertised_dynamic_tool_names = exec_ctx.advertised_dynamic_tool_names,
        .max_tool_result_bytes = exec_ctx.max_tool_result_bytes,
        .classification_complete = index < exec_ctx.classification_complete.len and
            exec_ctx.classification_complete[index],
        .lifecycle_id = .{ .turn_id = exec_ctx.turn_id, .call_id = call.id },
        .step_id = exec_ctx.step_id,
        .telemetry_ctx = exec_ctx.telemetry_ctx,
    });
}

pub fn parallelHookFormatError(ctx: *anyopaque, alloc: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
    const exec_ctx: *ParallelHookExecContext = @ptrCast(@alignCast(ctx));
    return exec_ctx.hooks.format_tool_execution_error(exec_ctx.hooks.ctx, alloc, tool_name, err);
}

fn duplicateParallelToolResult(alloc: Allocator, call: ToolCall, execution: ToolExecutionResult) Allocator.Error!ParallelToolResult {
    const call_id = try mem_utils.dupe(alloc, call.id);
    errdefer mem_utils.free(alloc, call_id);
    const tool_name = try mem_utils.dupe(alloc, call.name);
    errdefer mem_utils.free(alloc, tool_name);

    if (execution.diff_entry != null or
        execution.finish_turn or
        execution.selected_dynamic_tools.len != 0 or
        execution.retired_dynamic_tool_names.len != 0 or
        execution.tool_result_memory_prepared or
        execution.committed_file_handoff != null or
        execution.deferred_tool_completion != null)
    {
        return .{
            .call_id = call_id,
            .tool_name = tool_name,
            .execution = .{
                .status = .failure,
                .model_output = try mem_utils.dupe(alloc, "Parallel tool returned an unsupported side-effect payload."),
            },
        };
    }
    var duplicated_execution: ToolExecutionResult = .{
        .model_content_kind = execution.model_content_kind,
        .status = execution.status,
        .model_output = try mem_utils.dupe(alloc, execution.model_output),
        .web_search_completion = execution.web_search_completion,
        .web_fetch_completion = execution.web_fetch_completion,
        .inner_usage = execution.inner_usage,
    };
    errdefer freeOwnedToolExecutionResult(alloc, duplicated_execution);
    if (execution.status_detail) |detail| {
        duplicated_execution.status_detail = try mem_utils.dupe(alloc, detail);
    }
    if (execution.system_notice) |notice| {
        duplicated_execution.system_notice = try mem_utils.dupe(alloc, notice);
    }
    if (execution.interactive_notice) |notice| {
        duplicated_execution.interactive_notice = try types.dupeSemanticNotice(alloc, notice);
    }
    duplicated_execution.context_notices = try duplicateContextNotices(alloc, execution.context_notices);
    duplicated_execution.skill_discovery_notices = try skill_contract.dupeDiscoveryNotices(alloc, execution.skill_discovery_notices);
    if (execution.command_result_json) |json| {
        duplicated_execution.command_result_json = try mem_utils.dupe(alloc, json);
    }
    duplicated_execution.tool_result_memory = try duplicateToolResultMemory(
        alloc,
        execution.tool_result_memory,
    );

    return .{
        .call_id = call_id,
        .tool_name = tool_name,
        .execution = duplicated_execution,
    };
}

fn duplicateToolResultMemory(
    alloc: Allocator,
    source: ?types.ToolResultMemory,
) Allocator.Error!?types.ToolResultMemory {
    const memory = source orelse return null;
    return try types.dupeToolResultMemory(alloc, memory);
}

pub fn reportInnerToolUsage(hooks: *const AgentRuntimeDeps, tool_name: []const u8, execution: ToolExecutionResult) void {
    const usage = execution.inner_usage orelse return;
    const report = hooks.report_inner_tool_usage orelse return;
    report(hooks.ctx, tool_name, usage);
}

fn freeParallelToolAttempt(alloc: Allocator, attempt: ParallelToolAttempt) void {
    switch (attempt) {
        .completed => |result| freeParallelToolResult(alloc, result),
        .cancelled => {},
    }
}

fn freeParallelToolResult(alloc: Allocator, result: ParallelToolResult) void {
    mem_utils.free(alloc, result.call_id);
    mem_utils.free(alloc, result.tool_name);
    freeOwnedToolExecutionResult(alloc, result.execution);
}

fn freeOwnedToolExecutionResult(alloc: Allocator, result: ToolExecutionResult) void {
    mem_utils.free(alloc, result.model_output);
    if (result.status_detail) |value| mem_utils.free(alloc, value);
    if (result.system_notice) |value| mem_utils.free(alloc, value);
    if (result.interactive_notice) |notice| types.freeSemanticNotice(alloc, notice);
    freeContextNotices(alloc, result.context_notices);
    skill_contract.freeDiscoveryNotices(alloc, result.skill_discovery_notices);
    if (result.command_result_json) |value| mem_utils.free(alloc, value);
    if (result.tool_result_memory) |memory| types.freeToolResultMemory(alloc, memory);
}

fn duplicateContextNotices(alloc: Allocator, notices: []const []const u8) Allocator.Error![]const []const u8 {
    if (notices.len == 0) return &.{};

    const duplicated = try alloc.alloc([]const u8, notices.len);
    var copied: usize = 0;
    errdefer {
        for (duplicated[0..copied]) |notice| mem_utils.free(alloc, notice);
        mem_utils.free(alloc, duplicated);
    }
    for (notices, 0..) |notice, i| {
        duplicated[i] = try mem_utils.dupe(alloc, notice);
        copied += 1;
    }
    return duplicated;
}

fn freeContextNotices(alloc: Allocator, notices: []const []const u8) void {
    for (notices) |notice| mem_utils.free(alloc, notice);
    mem_utils.free(alloc, notices);
}

const ParallelTestPlan = struct {
    output: []const u8 = "",
    err: ?anyerror = null,
    gate: ?*std.Io.Event = null,
    // Set once this attempt is executing, so a peer can order after it.
    started: ?*std.Io.Event = null,
    cancel: bool = false,
};

const ParallelTestFixture = struct {
    plans: []const ParallelTestPlan,
    cancel_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    in_flight: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    max_in_flight: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    synchronize_start: bool = false,
    all_started: std.Io.Event = .unset,
    started_count: std.atomic.Value(usize) = .init(0),
    observed: []const ?*std.Io.Event = &.{},

    fn observe(raw: *anyopaque, _: Allocator, _: ToolCall, _: ParallelToolAttempt, index: usize) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (index < self.observed.len) {
            if (self.observed[index]) |event| event.set(io_mod.getIo());
        }
    }
};

fn runParallelCallsForTest(
    alloc: Allocator,
    calls: []const ToolCall,
    fixture: *ParallelTestFixture,
) Allocator.Error!ParallelRunResult {
    return runParallelCalls(alloc, calls, .{
        .exec_ctx = fixture,
        .execute = parallelTestExecute,
        .format_ctx = fixture,
        .format_error = parallelTestFormatError,
        .cancel_flag = &fixture.cancel_flag,
        .attempt_observer = .{ .ctx = fixture, .notify = ParallelTestFixture.observe },
    });
}

fn parallelTestExecute(ctx: *anyopaque, alloc: Allocator, call: ToolCall, index: usize) !ToolExecutionResult {
    _ = call;
    const fixture: *ParallelTestFixture = @ptrCast(@alignCast(ctx));
    const in_flight = fixture.in_flight.fetchAdd(1, .seq_cst) + 1;
    updateMaxInFlight(&fixture.max_in_flight, in_flight);
    defer _ = fixture.in_flight.fetchSub(1, .seq_cst);

    const plan = fixture.plans[index];
    if (plan.started) |started| started.set(io_mod.getIo());
    if (fixture.synchronize_start) {
        if (fixture.started_count.fetchAdd(1, .seq_cst) + 1 == fixture.plans.len)
            fixture.all_started.set(io_mod.getIo());
        try fixture.all_started.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    }
    if (plan.gate) |gate| {
        try gate.waitTimeout(io_mod.getIo(), .{ .duration = .{
            .clock = .awake,
            .raw = .fromSeconds(5),
        } });
    }
    if (plan.cancel) fixture.cancel_flag.store(true, .seq_cst);
    if (plan.err) |err| return err;
    return .{ .status = .success, .model_output = try mem_utils.dupe(alloc, plan.output) };
}

fn updateMaxInFlight(max_in_flight: *std.atomic.Value(usize), candidate: usize) void {
    var current = max_in_flight.load(.seq_cst);
    while (candidate > current) {
        const result = max_in_flight.cmpxchgWeak(current, candidate, .seq_cst, .seq_cst);
        if (result == null) return;
        current = result.?;
    }
}

fn parallelTestFormatError(_: *anyopaque, alloc: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s} failed with {s}", .{ tool_name, @errorName(err) });
}

fn toolCall(id: []const u8, name: []const u8, args: []const u8) ToolCall {
    return .{ .id = id, .name = name, .arguments_json = args };
}

const ParallelObserverCapture = struct {
    indices: [2]usize = undefined,
    count: usize = 0,
    fast_observed: std.Io.Event = .unset,

    fn notify(raw: *anyopaque, _: Allocator, _: ToolCall, _: ParallelToolAttempt, index: usize) void {
        const self: *ParallelObserverCapture = @ptrCast(@alignCast(raw));
        self.indices[self.count] = index;
        self.count += 1;
        if (index == 1) self.fast_observed.set(io_mod.getIo());
    }
};

const ParallelObserverRun = struct {
    calls: []const ToolCall,
    fixture: *ParallelTestFixture,
    capture: *ParallelObserverCapture,
    result: ?ParallelRunResult = null,
    err: ?anyerror = null,

    fn run(self: *ParallelObserverRun) void {
        self.result = runParallelCalls(std.testing.allocator, self.calls, .{
            .exec_ctx = self.fixture,
            .execute = parallelTestExecute,
            .format_ctx = self.fixture,
            .format_error = parallelTestFormatError,
            .cancel_flag = &self.fixture.cancel_flag,
            .attempt_observer = .{ .ctx = self.capture, .notify = ParallelObserverCapture.notify },
        }) catch |err| {
            self.err = err;
            return;
        };
    }
};

test "parallel hook forwards step telemetry and a group memo while retaining owned results" {
    if (comptime @import("../../hosts/target.zig").is_wasm) return test_tier.skip(.platform_unsupported, "parallel execution requires native threads");
    const support = @import("tests/support.zig");
    const Fixture = struct {
        root: []const u8,
        expected_ctx: otel.Context,
        expected_memo: ?*workspace_files.DiscoveryMemo = null,
        calls: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn execute(raw: *anyopaque, request: runtime_tool_contracts.ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(request.workspace_discovery_memo == self.expected_memo);
            try std.testing.expectEqualDeep(self.expected_ctx, request.telemetry_ctx);
            _ = self.calls.fetchAdd(1, .seq_cst);
            const memo = request.workspace_discovery_memo orelse return .{ .model_output = "unshared" };
            const discovered = try memo.discover(self.root, .{ .force_fallback = true });
            try std.testing.expectEqual(@as(usize, 1), discovered.files.len);
            // Deliberately borrow memo storage: fan-in must own the returned copy.
            return .{ .model_output = discovered.files[0] };
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "shared.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "shared\n");
    }
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const expected_ctx: otel.Context = .{
        .trace_id = @splat(1),
        .span_id = @splat(2),
        .turn_id = 1,
        .step_id = 2,
        .subagent_id = 3,
    };
    var fixture = Fixture{ .root = root, .expected_ctx = expected_ctx };
    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    fake.tool_execution_override = .{ .context = &fixture, .execute_fn = Fixture.execute };
    const hooks = fake.deps();
    var exec_ctx = ParallelHookExecContext{
        .hooks = &hooks,
        .turn_id = 1,
        .step_id = expected_ctx.step_id,
        .telemetry_ctx = expected_ctx,
        .root_user_intent_context = "",
        .current_turn_messages = &.{},
        .session_grants = &.{},
        .permission_mode = .full_access,
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = 1024,
    };
    const calls = [_]ToolCall{
        toolCall("first", "glob_files", "{}"),
        toolCall("second", "grep_files", "{}"),
    };
    const unshared = try parallelHookExecute(&exec_ctx, alloc, calls[0], 0);
    try std.testing.expectEqualStrings("unshared", unshared.model_output);
    var result: ParallelRunResult = undefined;
    {
        var memo = workspace_files.DiscoveryMemo.init(alloc);
        defer {
            exec_ctx.workspace_discovery_memo = null;
            memo.deinit();
        }
        fixture.expected_memo = &memo;
        exec_ctx.workspace_discovery_memo = &memo;
        result = try runParallelCalls(alloc, &calls, .{
            .exec_ctx = &exec_ctx,
            .execute = parallelHookExecute,
            .format_ctx = &exec_ctx,
            .format_error = parallelTestFormatError,
        });
    }
    defer result.deinit(alloc);
    try std.testing.expect(exec_ctx.workspace_discovery_memo == null);
    try std.testing.expectEqual(@as(usize, 3), fixture.calls.load(.seq_cst));
    for (result.attempts) |attempt| {
        const completed = switch (attempt) {
            .completed => |completed| completed,
            .cancelled => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(runtime_tool_contracts.ToolExecutionStatus.success, completed.execution.status);
        try std.testing.expectEqualStrings("shared.txt", completed.execution.model_output);
    }
    fixture.expected_memo = null;
    const after_group = try parallelHookExecute(&exec_ctx, alloc, calls[0], 0);
    try std.testing.expectEqualStrings("unshared", after_group.model_output);
}

test "parallel sequential fallback retains owned output metadata and formatted failures" {
    const Fixture = struct {
        fn execute(_: *anyopaque, alloc: Allocator, _: ToolCall, index: usize) !ToolExecutionResult {
            const temporary = try alloc.alloc(u8, 256 * 1024);
            @memset(temporary, 'x');
            if (index == 1) return error.SequentialToolFailure;
            return .{
                .model_output = try alloc.dupe(u8, "sequential retained output"),
                .system_notice = try alloc.dupe(u8, "sequential retained notice"),
                .tool_result_memory = .{ .code_result = try alloc.dupe(u8, "{\"retained\":true}") },
            };
        }
    };
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{ toolCall("ok", "read_file", "{}"), toolCall("failed", "read_file", "{}") };
    var context: u8 = 0;
    var result = try runSequentialCalls(alloc, &calls, .{
        .exec_ctx = &context,
        .execute = Fixture.execute,
        .format_ctx = &context,
        .format_error = parallelTestFormatError,
    });
    defer result.deinit(alloc);
    const success = result.attempts[0].completed.execution;
    try std.testing.expectEqualStrings("sequential retained output", success.model_output);
    try std.testing.expectEqualStrings("sequential retained notice", success.system_notice.?);
    try std.testing.expectEqualStrings("{\"retained\":true}", success.tool_result_memory.?.code_result.?);
    const failure = result.attempts[1].completed.execution;
    try std.testing.expectEqual(runtime_tool_contracts.ToolExecutionStatus.failure, failure.status);
    try std.testing.expectEqualStrings("read_file failed with SequentialToolFailure", failure.model_output);
}

test "parallel classifier keeps only a leading safe read-only group and rejects prompts, approvals, dynamic tools, mutations, and evidence tools" {
    const builtin_tools = @import("../../../builtins/tools.zig");
    const tools = [_]tool_dispatch.Tool{
        builtin_tools.read_file,
        builtin_tools.grep_files,
        builtin_tools.write_file,
    };
    const registry = tool_dispatch.Registry{ .tools = &tools };
    const calls = [_]ToolCall{
        toolCall("read_1", "read_file", "{\"path\":\"src/main.zig\"}"),
        toolCall("grep_1", "grep_files", "{\"pattern\":\"processQueuedPrompt\"}"),
        toolCall("write_1", "write_file", "{\"path\":\"tmp.txt\",\"content\":\"x\"}"),
        toolCall("read_2", "read_file", "{\"path\":\"README.md\"}"),
    };

    try std.testing.expectEqual(@as(usize, 2), parallelReadOnlyPrefixLen(registry, &calls));
    try std.testing.expect(isReadOnlyCall(registry, calls[0]));
    try std.testing.expect(isReadOnlyCall(registry, calls[1]));
    try std.testing.expect(!isReadOnlyCall(registry, calls[2]));

    const rejected_tools = [_]tool_dispatch.Tool{
        builtin_tools.ask_user_question,
        builtin_tools.find_tool,
        builtin_tools.subagent,
        builtin_tools.install_skill,
        builtin_tools.shell,
        builtin_tools.read_file,
    };
    const rejected_registry = tool_dispatch.Registry{ .tools = &rejected_tools };
    const cases = [_]ToolCall{
        toolCall("ask_1", "ask_user_question", "{\"questions\":[]}"),
        toolCall("mcp_1", "find_tool", "{\"name\":\"tool\"}"),
        toolCall("subagent_1", "subagent", "{\"command\":{\"inspect\":{\"id\":\"01J00000000000000000000000\",\"sections\":[\"status\"]}}}"),
        toolCall("skill_1", "install_skill", "{\"source\":\"repo\"}"),
        toolCall("browser_1", "browser_snapshot", "{}"),
        toolCall("command_1", "run_command", "{\"command\":\"git status --short\"}"),
        toolCall("unknown_1", "dynamic_mcp_tool", "{}"),
    };

    for (cases) |call| {
        try std.testing.expect(!isReadOnlyCall(rejected_registry, call));
    }

    var provider_call = toolCall("provider_1", "read_file", "{\"path\":\"README.md\"}");
    provider_call.provider_result = "provider result";
    try std.testing.expect(!isReadOnlyCall(rejected_registry, provider_call));
}

test "parallel read-only execution preserves order and failure fan-in" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
        toolCall("third", "glob_files", "{\"pattern\":\"c\"}"),
    };
    const plans = [_]ParallelTestPlan{
        .{ .output = "first output" },
        .{ .err = error.TestExpectedEqual },
        .{ .output = "third output" },
    };
    var fixture = ParallelTestFixture{ .plans = &plans, .synchronize_start = true };

    var run = try runParallelCallsForTest(alloc, &calls, &fixture);
    defer run.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), run.attempts.len);
    try std.testing.expectEqualStrings("first", run.attempts[0].completed.call_id);
    try std.testing.expectEqualStrings("first output", run.attempts[0].completed.execution.model_output);
    try std.testing.expectEqualStrings("second", run.attempts[1].completed.call_id);
    try std.testing.expectEqual(.failure, run.attempts[1].completed.execution.status);
    try std.testing.expect(std.mem.find(u8, run.attempts[1].completed.execution.model_output, "TestExpectedEqual") != null);
    try std.testing.expectEqualStrings("third", run.attempts[2].completed.call_id);
    try std.testing.expectEqualStrings("third output", run.attempts[2].completed.execution.model_output);
    try std.testing.expect(run.first_cancelled_index == null);
    try std.testing.expect(fixture.max_in_flight.load(.seq_cst) > 1);
}

test "parallel completion observer runs before slower siblings finish while results stay ordered" {
    const alloc = std.testing.allocator;
    var release_slow: std.Io.Event = .unset;
    const calls = [_]ToolCall{
        toolCall("slow", "read_file", "{\"path\":\"slow\"}"),
        toolCall("fast", "grep_files", "{\"pattern\":\"fast\"}"),
    };
    const plans = [_]ParallelTestPlan{
        .{ .output = "slow output", .gate = &release_slow },
        .{ .output = "fast output" },
    };
    var fixture = ParallelTestFixture{ .plans = &plans };
    var capture = ParallelObserverCapture{};
    var run = ParallelObserverRun{
        .calls = &calls,
        .fixture = &fixture,
        .capture = &capture,
    };
    var thread = try io_mod.spawnThread(.{}, ParallelObserverRun.run, .{&run});
    var joined = false;
    defer if (!joined) {
        release_slow.set(io_mod.getIo());
        thread.join();
    };

    try capture.fast_observed.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(5),
    } });
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expectEqual(@as(usize, 1), capture.indices[0]);

    release_slow.set(io_mod.getIo());
    thread.join();
    joined = true;
    if (run.err) |err| return err;
    var result = run.result.?;
    defer result.deinit(alloc);

    try std.testing.expectEqualSlices(usize, &.{ 1, 0 }, capture.indices[0..capture.count]);
    try std.testing.expectEqualStrings("slow", result.attempts[0].completed.call_id);
    try std.testing.expectEqualStrings("fast", result.attempts[1].completed.call_id);
}

test "parallel read-only execution preserves exact cancelled identity and completed peers" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
        toolCall("third", "glob_files", "{\"pattern\":\"c\"}"),
    };
    const plans = [_]ParallelTestPlan{
        .{ .output = "first output" },
        .{ .err = error.Cancelled, .cancel = true },
        .{ .output = "third output" },
    };
    var fixture = ParallelTestFixture{ .plans = &plans, .synchronize_start = true };

    var run = try runParallelCallsForTest(alloc, &calls, &fixture);
    defer run.deinit(alloc);

    try std.testing.expect(fixture.cancel_flag.load(.seq_cst));
    try std.testing.expectEqual(@as(?usize, 1), run.first_cancelled_index);
    try std.testing.expectEqualStrings("first", run.attempts[0].completed.call_id);
    try std.testing.expect(run.attempts[1] == .cancelled);
    try std.testing.expectEqualStrings("third", run.attempts[2].completed.call_id);
    try std.testing.expectEqual(@as(usize, 0), fixture.in_flight.load(.seq_cst));
}

test "parallel workers start no execution when owner cancellation is already set" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
    };
    const plans = [_]ParallelTestPlan{
        .{ .output = "must not execute" },
        .{ .output = "must not execute" },
    };
    var fixture = ParallelTestFixture{ .plans = &plans };
    fixture.cancel_flag.store(true, .seq_cst);

    var run = try runParallelCallsForTest(alloc, &calls, &fixture);
    defer run.deinit(alloc);

    try std.testing.expectEqual(@as(?usize, 0), run.first_cancelled_index);
    try std.testing.expect(run.attempts[0] == .cancelled);
    try std.testing.expect(run.attempts[1] == .cancelled);
    try std.testing.expectEqual(@as(usize, 0), fixture.max_in_flight.load(.seq_cst));
}

test "parallel read-only execution does not relabel earlier ordinary cancellation" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
        toolCall("third", "glob_files", "{\"pattern\":\"c\"}"),
    };
    var ordinary_cancel_observed: std.Io.Event = .unset;
    const plans = [_]ParallelTestPlan{
        .{ .err = error.Cancelled },
        .{ .output = "second output", .gate = &ordinary_cancel_observed, .cancel = true },
        .{ .output = "third output" },
    };
    var fixture = ParallelTestFixture{
        .plans = &plans,
        .synchronize_start = true,
        .observed = &.{ &ordinary_cancel_observed, null, null },
    };

    var run = try runParallelCallsForTest(alloc, &calls, &fixture);
    defer run.deinit(alloc);

    try std.testing.expect(fixture.cancel_flag.load(.seq_cst));
    try std.testing.expect(run.first_cancelled_index == null);
    try std.testing.expectEqual(.failure, run.attempts[0].completed.execution.status);
    try std.testing.expect(std.mem.find(
        u8,
        run.attempts[0].completed.execution.model_output,
        "Cancelled",
    ) != null);
    try std.testing.expectEqualStrings(
        "second output",
        run.attempts[1].completed.execution.model_output,
    );
    try std.testing.expectEqualStrings(
        "third output",
        run.attempts[2].completed.execution.model_output,
    );
}

test "parallel read-only execution reports no active call when cancellation follows completed attempts" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
    };
    // The second attempt must be executing before the first one cancels;
    // a fixed delay loses that race on a loaded machine.
    var second_started: std.Io.Event = .unset;
    const plans = [_]ParallelTestPlan{
        .{ .output = "first output", .gate = &second_started, .cancel = true },
        .{ .output = "second output", .started = &second_started },
    };
    var fixture = ParallelTestFixture{ .plans = &plans };

    var run = try runParallelCallsForTest(alloc, &calls, &fixture);
    defer run.deinit(alloc);

    try std.testing.expect(fixture.cancel_flag.load(.seq_cst));
    try std.testing.expect(run.first_cancelled_index == null);
    try std.testing.expect(run.attempts[0] == .completed);
    try std.testing.expect(run.attempts[1] == .completed);
}

fn checkParallelRunAllocationFailures(alloc: Allocator) !void {
    const calls = [_]ToolCall{
        toolCall("first", "read_file", "{\"path\":\"a\"}"),
        toolCall("second", "grep_files", "{\"pattern\":\"b\"}"),
    };
    const plans = [_]ParallelTestPlan{
        .{ .output = "first output" },
        .{ .output = "second output" },
    };
    var fixture = ParallelTestFixture{ .plans = &plans };
    var run = try runParallelCallsForTest(alloc, &calls, &fixture);
    defer run.deinit(alloc);
}

test "parallel run and result duplication clean up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkParallelRunAllocationFailures,
        .{},
    );
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkParallelResultDuplicationAllocationFailures,
        .{},
    );
}

fn checkParallelResultDuplicationAllocationFailures(alloc: Allocator) !void {
    const call = toolCall(
        "call_read",
        "read_file",
        "{\"path\":\"notes.txt\"}",
    );
    const execution: ToolExecutionResult = .{
        .model_content_kind = .complete_skill,
        .model_output = "contents",
        .status_detail = "detail",
        .system_notice = "notice",
        .interactive_notice = .{
            .topic = "background",
            .tone = .information,
            .body = .{ .literal = "Command #7 started. Log: /tmp/run.log" },
        },
        .context_notices = &.{ "first context notice", "second context notice" },
        .skill_discovery_notices = &.{.{ .canonical_text = "canonical skill diagnostic", .diagnostics = &.{.{ .path = "/raw/skill-path", .source = .workspace_reirin, .scope = .candidate, .cause = .oversized }} }},
        .command_result_json = "{}",
        .tool_result_memory = .{
            .tool_images = &.{.{ .data = @constCast("cG5n"), .mime_type = @constCast("image/png") }},
            .tool_image_handle = "image-result-handle",
            .output_handle = "result-handle",
            .preview = "preview",
            .output_bytes = 8,
            .stored_output_bytes = 8,
            .model_view_covers_full_file = true,
        },
    };
    const duplicated = try duplicateParallelToolResult(
        alloc,
        call,
        execution,
    );
    defer freeParallelToolResult(alloc, duplicated);
    try std.testing.expectEqual(execution.model_content_kind, duplicated.execution.model_content_kind);
    const memory = duplicated.execution.tool_result_memory.?;
    try std.testing.expectEqualStrings("image-result-handle", memory.tool_image_handle.?);
    try std.testing.expectEqual(@as(usize, 1), memory.tool_images.len);
    try std.testing.expectEqualStrings("cG5n", memory.tool_images[0].data);
    try std.testing.expectEqualStrings("image/png", memory.tool_images[0].mime_type);
    try std.testing.expectEqualStrings("notice", duplicated.execution.system_notice.?);
    const interactive_notice = duplicated.execution.interactive_notice.?;
    try std.testing.expectEqualStrings("background", interactive_notice.topic);
    try std.testing.expectEqual(types.NoticeTone.information, interactive_notice.tone);
    try std.testing.expectEqualStrings("Command #7 started. Log: /tmp/run.log", interactive_notice.body.literal);
    try std.testing.expectEqual(@as(usize, 2), duplicated.execution.context_notices.len);
    try std.testing.expectEqualStrings("first context notice", duplicated.execution.context_notices[0]);
    try std.testing.expectEqualStrings("second context notice", duplicated.execution.context_notices[1]);
    const skill_notice = duplicated.execution.skill_discovery_notices[0];
    try std.testing.expectEqualStrings("canonical skill diagnostic", skill_notice.canonical_text);
    try std.testing.expect(skill_notice.canonical_text.ptr != execution.skill_discovery_notices[0].canonical_text.ptr);
    try std.testing.expectEqualStrings("/raw/skill-path", skill_notice.diagnostics[0].path);
    try std.testing.expect(skill_notice.diagnostics[0].path.ptr != execution.skill_discovery_notices[0].diagnostics[0].path.ptr);
}

test "ask_model joins read-only groups without crossing a mutation" {
    const builtins = @import("../../../builtins/tools.zig");
    const calls = [_]ToolCall{
        toolCall("ask_model-1", "ask_model", "{\"prompt\":\"first\"}"),
        toolCall("read", "read_file", "{\"path\":\"README.md\"}"),
        toolCall("ask_model-2", "ask_model", "{\"prompt\":\"second\"}"),
        toolCall("write", "write_file", "{\"path\":\"out\",\"content\":\"value\"}"),
        toolCall("ask_model-3", "ask_model", "{\"prompt\":\"third\"}"),
    };
    const leading = leadingParallelGroup(builtins.registry, &calls);
    try std.testing.expectEqual(GroupKind.read_only, leading.kind);
    try std.testing.expectEqual(@as(usize, 3), leading.len);
    try std.testing.expectEqual(@as(usize, 0), leadingParallelGroup(builtins.registry, calls[3..]).len);
    try std.testing.expectEqual(@as(usize, 1), leadingParallelGroup(builtins.registry, calls[4..]).len);
}
