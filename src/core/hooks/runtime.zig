const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const definitions = @import("definitions.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

const HookEvent = definitions.HookKind;

const RegisteredHook = struct {
    event: HookEvent,
    name: []u8,
    ctx: *anyopaque,
};

const RegisteredPreToolUseHandler = struct {
    hook: RegisteredHook,
    run: *const fn (
        ctx: *anyopaque,
        input: definitions.PreToolUseInput,
    ) definitions.HandlerError!definitions.PreToolUseAction,
};

const RegisteredStopHandler = struct {
    hook: RegisteredHook,
    run: *const fn (
        ctx: *anyopaque,
        input: definitions.StopInput,
    ) definitions.HandlerError!definitions.StopAction,
};

fn RegisteredSideEffectHandler(comptime Input: type) type {
    return struct {
        hook: RegisteredHook,
        run: *const fn (*anyopaque, Input) definitions.HandlerError!void,
    };
}

const RegisteredPostTurnEndHandler = RegisteredSideEffectHandler(definitions.PostTurnEndInput);
const RegisteredAttentionRequiredHandler = RegisteredSideEffectHandler(definitions.AttentionRequiredInput);

pub const Runtime = struct {
    alloc: Allocator,
    pre_tool_use_handlers: std.ArrayList(RegisteredPreToolUseHandler) = .empty,
    stop_handlers: std.ArrayList(RegisteredStopHandler) = .empty,
    post_turn_end_handlers: std.ArrayList(RegisteredPostTurnEndHandler) = .empty,
    attention_required_handlers: std.ArrayList(RegisteredAttentionRequiredHandler) = .empty,
    frozen: bool = false,

    pub fn init(alloc: Allocator) Runtime {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Runtime) void {
        deinitRegisteredHooks(self.alloc, self.pre_tool_use_handlers.items);
        self.pre_tool_use_handlers.deinit(self.alloc);
        deinitRegisteredHooks(self.alloc, self.stop_handlers.items);
        self.stop_handlers.deinit(self.alloc);
        deinitRegisteredHooks(self.alloc, self.post_turn_end_handlers.items);
        self.post_turn_end_handlers.deinit(self.alloc);
        deinitRegisteredHooks(self.alloc, self.attention_required_handlers.items);
        self.attention_required_handlers.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn registerPreToolUse(
        self: *Runtime,
        handler: definitions.PreToolUseHandler,
    ) (Allocator.Error || definitions.RegistrationError)!void {
        try self.validateRegistration(
            handler.name,
            self.pre_tool_use_handlers.items,
        );

        const hook = try self.copyHook(.pre_tool_use, handler.name, handler.ctx);
        errdefer mem_utils.free(self.alloc, hook.name);
        try self.pre_tool_use_handlers.append(self.alloc, .{
            .hook = hook,
            .run = handler.run,
        });
    }

    pub fn registerStop(
        self: *Runtime,
        handler: definitions.StopHandler,
    ) (Allocator.Error || definitions.RegistrationError)!void {
        try self.validateRegistration(
            handler.name,
            self.stop_handlers.items,
        );

        const hook = try self.copyHook(.stop, handler.name, handler.ctx);
        errdefer mem_utils.free(self.alloc, hook.name);
        try self.stop_handlers.append(self.alloc, .{
            .hook = hook,
            .run = handler.run,
        });
    }

    pub fn registerPostTurnEnd(
        self: *Runtime,
        handler: definitions.PostTurnEndHandler,
    ) (Allocator.Error || definitions.RegistrationError)!void {
        try self.registerSideEffect(
            .post_turn_end,
            handler,
            &self.post_turn_end_handlers,
        );
    }

    pub fn registerAttentionRequired(
        self: *Runtime,
        handler: definitions.AttentionRequiredHandler,
    ) (Allocator.Error || definitions.RegistrationError)!void {
        try self.registerSideEffect(
            .attention_required,
            handler,
            &self.attention_required_handlers,
        );
    }

    fn registerSideEffect(
        self: *Runtime,
        event: HookEvent,
        handler: anytype,
        registered_handlers: anytype,
    ) (Allocator.Error || definitions.RegistrationError)!void {
        try self.validateRegistration(handler.name, registered_handlers.items);
        const hook = try self.copyHook(event, handler.name, handler.ctx);
        errdefer mem_utils.free(self.alloc, hook.name);
        try registered_handlers.append(self.alloc, .{
            .hook = hook,
            .run = handler.run,
        });
    }

    pub fn freeze(self: *Runtime) RuntimeView {
        self.frozen = true;
        return .{
            .pre_tool_use_handlers = self.pre_tool_use_handlers.items,
            .stop_handlers = self.stop_handlers.items,
            .post_turn_end_handlers = self.post_turn_end_handlers.items,
            .attention_required_handlers = self.attention_required_handlers.items,
        };
    }

    fn validateRegistration(
        self: *const Runtime,
        name: []const u8,
        registered_handlers: anytype,
    ) definitions.RegistrationError!void {
        if (self.frozen) return error.RuntimeFrozen;
        try validateHandlerName(name);
        for (registered_handlers) |registered| {
            if (std.mem.eql(u8, registered.hook.name, name)) return error.DuplicateHandlerName;
        }
    }

    fn copyHook(
        self: *Runtime,
        event: HookEvent,
        name: []const u8,
        ctx: *anyopaque,
    ) Allocator.Error!RegisteredHook {
        return .{
            .event = event,
            .name = try mem_utils.dupe(self.alloc, name),
            .ctx = ctx,
        };
    }
};

pub const RuntimeView = struct {
    pre_tool_use_handlers: []const RegisteredPreToolUseHandler,
    stop_handlers: []const RegisteredStopHandler,
    post_turn_end_handlers: []const RegisteredPostTurnEndHandler,
    attention_required_handlers: []const RegisteredAttentionRequiredHandler,

    pub fn empty() RuntimeView {
        return .{
            .pre_tool_use_handlers = &.{},
            .stop_handlers = &.{},
            .post_turn_end_handlers = &.{},
            .attention_required_handlers = &.{},
        };
    }

    pub fn runPreToolUse(
        self: RuntimeView,
        alloc: Allocator,
        input: definitions.PreToolUseInput,
    ) definitions.MutationDispatchError!definitions.PreToolUseOutcome {
        var dispatch = PreToolUseDispatch{
            .alloc = alloc,
            .input = input,
        };
        errdefer dispatch.deinit();
        return try dispatch.run(self.pre_tool_use_handlers);
    }

    pub fn hasStop(self: RuntimeView) bool {
        return self.stop_handlers.len != 0;
    }

    pub fn runStop(
        self: RuntimeView,
        alloc: Allocator,
        input: definitions.StopInput,
    ) definitions.StopOutcome {
        const dispatch = StopDispatch{
            .alloc = alloc,
            .input = input,
        };
        return dispatch.run(self.stop_handlers);
    }

    pub fn runPostTurnEnd(
        self: RuntimeView,
        input: definitions.PostTurnEndInput,
    ) void {
        runSideEffectHandlers(input, self.post_turn_end_handlers);
    }

    pub fn runAttentionRequired(
        self: RuntimeView,
        input: definitions.AttentionRequiredInput,
    ) void {
        runSideEffectHandlers(input, self.attention_required_handlers);
    }
};

const PreToolUseDispatch = struct {
    alloc: Allocator,
    input: definitions.PreToolUseInput,
    current_arguments: ?[]u8 = null,

    fn deinit(self: *PreToolUseDispatch) void {
        if (self.current_arguments) |arguments_json| mem_utils.free(self.alloc, arguments_json);
        self.current_arguments = null;
    }

    fn run(
        self: *PreToolUseDispatch,
        handlers: []const RegisteredPreToolUseHandler,
    ) definitions.MutationDispatchError!definitions.PreToolUseOutcome {
        for (handlers) |handler| {
            switch (try self.runHandler(handler)) {
                .next => {},
                .blocked => |reason| return .{ .blocked = reason },
            }
        }

        return self.takeOutcome();
    }

    fn runHandler(
        self: *PreToolUseDispatch,
        handler: RegisteredPreToolUseHandler,
    ) definitions.MutationDispatchError!PreToolUseActionResult {
        const trace = HandlerTrace.start(
            handler.hook,
            self.input.invocation,
            self.input.call_id,
        );
        const action = handler.run(handler.hook.ctx, self.handlerInput()) catch |err| {
            trace.fail(err);
            return switch (err) {
                error.Failed => error.HandlerFailed,
                error.Cancelled => error.Cancelled,
            };
        };
        return applyPreToolUseAction(
            self.alloc,
            action,
            &self.current_arguments,
            trace,
        );
    }

    fn takeOutcome(self: *PreToolUseDispatch) definitions.PreToolUseOutcome {
        if (self.current_arguments) |arguments_json| {
            self.current_arguments = null;
            return .{ .rewritten = arguments_json };
        }
        return .unchanged;
    }

    fn handlerInput(self: PreToolUseDispatch) definitions.PreToolUseInput {
        var input = self.input;
        if (self.current_arguments) |arguments_json| input.arguments_json = arguments_json;
        return input;
    }
};

const PreToolUseActionResult = union(enum) {
    next,
    blocked: []u8,
};

fn applyPreToolUseAction(
    alloc: Allocator,
    action: definitions.PreToolUseAction,
    current_arguments: *?[]u8,
    trace: HandlerTrace,
) definitions.MutationDispatchError!PreToolUseActionResult {
    switch (action) {
        .continue_ => {
            trace.finish("continue");
            return .next;
        },
        .rewrite_arguments => |borrowed| {
            if (borrowed.len > definitions.Limits.arguments_json_bytes) {
                trace.finish("rewrite_too_large");
                return error.HandlerOutputTooLarge;
            }

            const copied = mem_utils.dupe(alloc, borrowed) catch |err| {
                telemetry.log(.err, "hooks", traceContext(trace.invocation), "handler argument copy failed err={s}", .{@errorName(err)});
                trace.finish("copy_failed");
                return error.OutOfMemory;
            };
            validateJsonObject(alloc, copied) catch |err| {
                mem_utils.free(alloc, copied);
                trace.fail(err);
                return err;
            };

            if (current_arguments.*) |previous| mem_utils.free(alloc, previous);
            current_arguments.* = copied;
            trace.finish("rewrite");
            return .next;
        },
        .block => |borrowed| {
            if (borrowed.len == 0 or !std.unicode.utf8ValidateSlice(borrowed)) {
                trace.finish("invalid_block");
                return error.InvalidHandlerOutput;
            }
            if (borrowed.len > definitions.Limits.reason_bytes) {
                trace.finish("block_too_large");
                return error.HandlerOutputTooLarge;
            }

            const reason = mem_utils.dupe(alloc, borrowed) catch |err| {
                telemetry.log(.err, "hooks", traceContext(trace.invocation), "handler block reason copy failed err={s}", .{@errorName(err)});
                trace.finish("copy_failed");
                return error.OutOfMemory;
            };
            if (current_arguments.*) |previous| {
                mem_utils.free(alloc, previous);
                current_arguments.* = null;
            }
            trace.finish("block");
            return .{ .blocked = reason };
        },
    }
}

const StopActionResult = union(enum) {
    next,
    done: definitions.StopOutcome,
};

const StopDispatch = struct {
    alloc: Allocator,
    input: definitions.StopInput,

    fn run(
        self: StopDispatch,
        handlers: []const RegisteredStopHandler,
    ) definitions.StopOutcome {
        for (handlers) |handler| {
            switch (self.runHandler(handler)) {
                .next => {},
                .done => |outcome| return outcome,
            }
        }
        return .allow;
    }

    fn runHandler(
        self: StopDispatch,
        handler: RegisteredStopHandler,
    ) StopActionResult {
        const trace = HandlerTrace.start(
            handler.hook,
            self.input.invocation,
            null,
        );
        const action = handler.run(handler.hook.ctx, self.input) catch |err| {
            trace.fail(err);
            return .{ .done = .allow };
        };
        return applyStopAction(
            self.alloc,
            action,
            self.input.can_continue,
            trace,
        );
    }
};

fn applyStopAction(
    alloc: Allocator,
    action: definitions.StopAction,
    can_continue: bool,
    trace: HandlerTrace,
) StopActionResult {
    switch (action) {
        .allow => {
            trace.finish("allow");
            return .next;
        },
        .continue_once => |borrowed| {
            if (!can_continue) {
                trace.finish("continue_not_allowed");
                return .{ .done = .allow };
            }
            if (borrowed.len > definitions.Limits.context_bytes or
                !std.unicode.utf8ValidateSlice(borrowed))
            {
                trace.finish("invalid_continue");
                return .{ .done = .allow };
            }

            const context = mem_utils.dupe(alloc, borrowed) catch |err| {
                telemetry.log(.err, "hooks", traceContext(trace.invocation), "handler continuation copy failed err={s}", .{@errorName(err)});
                trace.finish("copy_failed");
                return .{ .done = .allow };
            };
            trace.finish("continue_once");
            return .{ .done = .{ .continue_once = context } };
        },
    }
}

fn runSideEffectHandlers(input: anytype, handlers: anytype) void {
    for (handlers) |handler| {
        const trace = HandlerTrace.start(
            handler.hook,
            input.invocation,
            null,
        );
        handler.run(handler.hook.ctx, input) catch |err| {
            trace.fail(err);
            continue;
        };
        trace.finish("ok");
    }
}

fn deinitRegisteredHooks(alloc: Allocator, registered_handlers: anytype) void {
    for (registered_handlers) |handler| mem_utils.free(alloc, handler.hook.name);
}

fn validateHandlerName(name: []const u8) definitions.RegistrationError!void {
    if (name.len == 0) return error.EmptyHandlerName;
    if (name.len > definitions.Limits.handler_name_bytes) return error.HandlerNameTooLong;
    for (name) |byte| {
        const valid = std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '_' or byte == '-';
        if (!valid) return error.InvalidHandlerName;
    }
}

fn validateJsonObject(
    alloc: Allocator,
    arguments_json: []const u8,
) definitions.MutationDispatchError!void {
    if (!std.unicode.utf8ValidateSlice(arguments_json)) return error.InvalidHandlerOutput;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return error.InvalidHandlerOutput;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidHandlerOutput;
}

const HandlerTrace = struct {
    event: HookEvent,
    handler_name: []const u8,
    invocation: definitions.Invocation,
    call_id: ?[]const u8,
    started_ms: i64,

    fn start(
        hook: RegisteredHook,
        invocation: definitions.Invocation,
        call_id: ?[]const u8,
    ) HandlerTrace {
        const trace: HandlerTrace = .{
            .event = hook.event,
            .handler_name = hook.name,
            .invocation = invocation,
            .call_id = call_id,
            .started_ms = io_mod.milliTimestamp(),
        };
        trace.emitStart();
        return trace;
    }

    fn finish(self: HandlerTrace, outcome: []const u8) void {
        const duration_ms = self.durationMs();
        const trace_ctx = traceContext(self.invocation);
        if (self.call_id) |id| {
            telemetry.event(
                .info,
                "hooks",
                "handler_finish",
                trace_ctx,
                "lifecycle_event={s} handler={s} scope={s} call_id={s} duration_ms={d} outcome={s}",
                .{ self.event.definition().lifecycle_event, self.handler_name, @tagName(self.invocation.scope.kind), id, duration_ms, outcome },
            );
        } else {
            telemetry.event(
                .info,
                "hooks",
                "handler_finish",
                trace_ctx,
                "lifecycle_event={s} handler={s} scope={s} duration_ms={d} outcome={s}",
                .{ self.event.definition().lifecycle_event, self.handler_name, @tagName(self.invocation.scope.kind), duration_ms, outcome },
            );
        }
    }

    fn fail(self: HandlerTrace, err: anyerror) void {
        const duration_ms = self.durationMs();
        const trace_ctx = traceContext(self.invocation);
        if (self.call_id) |id| {
            telemetry.event(
                .err,
                "hooks",
                "handler_finish",
                trace_ctx,
                "lifecycle_event={s} handler={s} scope={s} call_id={s} duration_ms={d} outcome=error error={s}",
                .{ self.event.definition().lifecycle_event, self.handler_name, @tagName(self.invocation.scope.kind), id, duration_ms, @errorName(err) },
            );
        } else {
            telemetry.event(
                .err,
                "hooks",
                "handler_finish",
                trace_ctx,
                "lifecycle_event={s} handler={s} scope={s} duration_ms={d} outcome=error error={s}",
                .{ self.event.definition().lifecycle_event, self.handler_name, @tagName(self.invocation.scope.kind), duration_ms, @errorName(err) },
            );
        }
    }

    fn emitStart(self: HandlerTrace) void {
        const trace_ctx = traceContext(self.invocation);
        if (self.call_id) |id| {
            telemetry.event(
                .info,
                "hooks",
                "handler_start",
                trace_ctx,
                "lifecycle_event={s} handler={s} scope={s} call_id={s}",
                .{ self.event.definition().lifecycle_event, self.handler_name, @tagName(self.invocation.scope.kind), id },
            );
        } else {
            telemetry.event(
                .info,
                "hooks",
                "handler_start",
                trace_ctx,
                "lifecycle_event={s} handler={s} scope={s}",
                .{ self.event.definition().lifecycle_event, self.handler_name, @tagName(self.invocation.scope.kind) },
            );
        }
    }

    fn durationMs(self: HandlerTrace) i64 {
        return @max(io_mod.milliTimestamp() - self.started_ms, 0);
    }
};

fn traceContext(invocation: definitions.Invocation) telemetry.Context {
    var ctx = invocation.telemetry_ctx;
    if (ctx.turn_id == 0) ctx.turn_id = invocation.turn_id orelse 0;
    if (ctx.subagent_id == 0) ctx.subagent_id = invocation.scope.subagent_id orelse 0;
    return ctx;
}

fn testInvocation() definitions.Invocation {
    return .{
        .scope = .{
            .kind = .interactive,
            .workspace_root = "/tmp/workspace",
            .session_id = "session",
        },
        .turn_id = 42,
    };
}

const TestHandler = struct {
    fn continueTool(_: *anyopaque, _: definitions.PreToolUseInput) definitions.HandlerError!definitions.PreToolUseAction {
        return .continue_;
    }

    fn allowStop(_: *anyopaque, _: definitions.StopInput) definitions.HandlerError!definitions.StopAction {
        return .allow;
    }

    fn notePostTurnEnd(_: *anyopaque, _: definitions.PostTurnEndInput) definitions.HandlerError!void {}
};

test "runtime validates names, owns copies, scopes duplicates per event, and freezes" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    var long_name: [definitions.Limits.handler_name_bytes + 1]u8 = undefined;
    @memset(&long_name, 'a');
    const invalid_names = [_]struct { name: []const u8, err: anyerror }{
        .{ .name = "", .err = error.EmptyHandlerName },
        .{ .name = "bad name", .err = error.InvalidHandlerName },
        .{ .name = &long_name, .err = error.HandlerNameTooLong },
    };
    for (invalid_names) |case| {
        try std.testing.expectError(case.err, runtime.registerPreToolUse(.{
            .name = case.name,
            .ctx = undefined,
            .run = TestHandler.continueTool,
        }));
    }

    var mutable_name = [_]u8{ 'a', 'l', 'p', 'h', 'a' };
    try runtime.registerPreToolUse(.{
        .name = &mutable_name,
        .ctx = undefined,
        .run = TestHandler.continueTool,
    });
    mutable_name[0] = 'x';
    try std.testing.expectError(error.DuplicateHandlerName, runtime.registerPreToolUse(.{
        .name = "alpha",
        .ctx = undefined,
        .run = TestHandler.continueTool,
    }));
    try runtime.registerStop(.{
        .name = "alpha",
        .ctx = undefined,
        .run = TestHandler.allowStop,
    });
    try runtime.registerPostTurnEnd(.{
        .name = "alpha",
        .ctx = undefined,
        .run = TestHandler.notePostTurnEnd,
    });
    try std.testing.expectError(error.DuplicateHandlerName, runtime.registerPostTurnEnd(.{
        .name = "alpha",
        .ctx = undefined,
        .run = TestHandler.notePostTurnEnd,
    }));

    _ = runtime.freeze();
    try std.testing.expectError(error.RuntimeFrozen, runtime.registerStop(.{
        .name = "late",
        .ctx = undefined,
        .run = TestHandler.allowStop,
    }));
}

const RewriteCapture = struct {
    order: [4]u8 = undefined,
    count: usize = 0,
    second_saw_first: bool = false,
    third_called: bool = false,
    mutable_rewrite: [7]u8 = .{ '{', '"', 'a', '"', ':', '1', '}' },

    fn note(self: *RewriteCapture, value: u8) void {
        self.order[self.count] = value;
        self.count += 1;
    }

    fn first(raw: *anyopaque, _: definitions.PreToolUseInput) definitions.HandlerError!definitions.PreToolUseAction {
        const self: *RewriteCapture = @ptrCast(@alignCast(raw));
        self.note(1);
        return .{ .rewrite_arguments = &self.mutable_rewrite };
    }

    fn second(raw: *anyopaque, input: definitions.PreToolUseInput) definitions.HandlerError!definitions.PreToolUseAction {
        const self: *RewriteCapture = @ptrCast(@alignCast(raw));
        self.note(2);
        self.second_saw_first = std.mem.eql(u8, input.arguments_json, "{\"a\":1}");
        return .{ .rewrite_arguments = "{\"b\":2}" };
    }

    fn block(raw: *anyopaque, input: definitions.PreToolUseInput) definitions.HandlerError!definitions.PreToolUseAction {
        const self: *RewriteCapture = @ptrCast(@alignCast(raw));
        self.note(3);
        if (!std.mem.eql(u8, input.arguments_json, "{\"b\":2}")) return error.Failed;
        return .{ .block = "blocked by policy" };
    }

    fn third(raw: *anyopaque, _: definitions.PreToolUseInput) definitions.HandlerError!definitions.PreToolUseAction {
        const self: *RewriteCapture = @ptrCast(@alignCast(raw));
        self.third_called = true;
        return .continue_;
    }
};

test "PreToolUse chains rewrites in registration order and first block wins" {
    const alloc = std.testing.allocator;
    var capture = RewriteCapture{};
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    try runtime.registerPreToolUse(.{ .name = "first", .ctx = &capture, .run = RewriteCapture.first });
    try runtime.registerPreToolUse(.{ .name = "second", .ctx = &capture, .run = RewriteCapture.second });
    try runtime.registerPreToolUse(.{ .name = "block", .ctx = &capture, .run = RewriteCapture.block });
    try runtime.registerPreToolUse(.{ .name = "never", .ctx = &capture, .run = RewriteCapture.third });
    var outcome = try runtime.freeze().runPreToolUse(alloc, .{
        .invocation = testInvocation(),
        .step_index = 2,
        .call_id = "call-1",
        .tool_name = "read_file",
        .arguments_json = "{\"original\":true}",
    });
    defer outcome.deinit(alloc);

    try std.testing.expect(outcome == .blocked);
    try std.testing.expectEqualStrings("blocked by policy", outcome.blocked);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, capture.order[0..capture.count]);
    try std.testing.expect(capture.second_saw_first);
    try std.testing.expect(!capture.third_called);
}

const OutputHandler = struct {
    output: []const u8,
    action: enum { rewrite, block, stop } = .rewrite,

    fn runTool(raw: *anyopaque, _: definitions.PreToolUseInput) definitions.HandlerError!definitions.PreToolUseAction {
        const self: *OutputHandler = @ptrCast(@alignCast(raw));
        return switch (self.action) {
            .rewrite => .{ .rewrite_arguments = self.output },
            .block => .{ .block = self.output },
            .stop => .continue_,
        };
    }

    fn runStop(raw: *anyopaque, _: definitions.StopInput) definitions.HandlerError!definitions.StopAction {
        const self: *OutputHandler = @ptrCast(@alignCast(raw));
        return .{ .continue_once = self.output };
    }
};

test "PreToolUse returns an owned final rewrite" {
    const alloc = std.testing.allocator;
    var source = [_]u8{ '{', '"', 'x', '"', ':', '1', '}' };
    var handler = OutputHandler{ .output = &source };
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    try runtime.registerPreToolUse(.{ .name = "rewrite", .ctx = &handler, .run = OutputHandler.runTool });
    var outcome = try runtime.freeze().runPreToolUse(alloc, .{
        .invocation = testInvocation(),
        .step_index = 1,
        .call_id = "call",
        .tool_name = "tool",
        .arguments_json = "{}",
    });
    defer outcome.deinit(alloc);
    source[5] = '9';

    try std.testing.expect(outcome == .rewritten);
    try std.testing.expectEqualStrings("{\"x\":1}", outcome.rewritten);
}

test "PreToolUse rejects non-object malformed trailing and oversized rewrites" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "[]",
        "1",
        "null",
        "{",
        "{} trailing",
    };

    for (cases) |output| {
        var handler = OutputHandler{ .output = output };
        var runtime = Runtime.init(alloc);
        defer runtime.deinit();
        try runtime.registerPreToolUse(.{ .name = "invalid", .ctx = &handler, .run = OutputHandler.runTool });
        try std.testing.expectError(error.InvalidHandlerOutput, runtime.freeze().runPreToolUse(alloc, .{
            .invocation = testInvocation(),
            .step_index = 1,
            .call_id = "call",
            .tool_name = "tool",
            .arguments_json = "{}",
        }));
    }

    const oversized = try alloc.alloc(u8, definitions.Limits.arguments_json_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, ' ');
    var handler = OutputHandler{ .output = oversized };
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    try runtime.registerPreToolUse(.{ .name = "oversized", .ctx = &handler, .run = OutputHandler.runTool });
    try std.testing.expectError(error.HandlerOutputTooLarge, runtime.freeze().runPreToolUse(alloc, .{
        .invocation = testInvocation(),
        .step_index = 1,
        .call_id = "call",
        .tool_name = "tool",
        .arguments_json = "{}",
    }));
}

const ErrorHandler = struct {
    cancelled: bool,

    fn runTool(raw: *anyopaque, _: definitions.PreToolUseInput) definitions.HandlerError!definitions.PreToolUseAction {
        const self: *ErrorHandler = @ptrCast(@alignCast(raw));
        if (self.cancelled) return error.Cancelled;
        return error.Failed;
    }

    fn runStop(raw: *anyopaque, _: definitions.StopInput) definitions.HandlerError!definitions.StopAction {
        const self: *ErrorHandler = @ptrCast(@alignCast(raw));
        if (self.cancelled) return error.Cancelled;
        return error.Failed;
    }
};

test "PreToolUse maps handler errors and allocation failure without leaking prior rewrites" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |cancelled| {
        var handler = ErrorHandler{ .cancelled = cancelled };
        var runtime = Runtime.init(alloc);
        defer runtime.deinit();
        try runtime.registerPreToolUse(.{ .name = "error", .ctx = &handler, .run = ErrorHandler.runTool });
        const result = runtime.freeze().runPreToolUse(alloc, .{
            .invocation = testInvocation(),
            .step_index = 1,
            .call_id = "call",
            .tool_name = "tool",
            .arguments_json = "{}",
        });
        if (cancelled) {
            try std.testing.expectError(error.Cancelled, result);
        } else {
            try std.testing.expectError(error.HandlerFailed, result);
        }
    }

    var rewrite_handler = OutputHandler{ .output = "{\"ok\":true}" };
    var error_handler = ErrorHandler{ .cancelled = false };
    var chained_runtime = Runtime.init(alloc);
    defer chained_runtime.deinit();
    try chained_runtime.registerPreToolUse(.{ .name = "rewrite", .ctx = &rewrite_handler, .run = OutputHandler.runTool });
    try chained_runtime.registerPreToolUse(.{ .name = "error", .ctx = &error_handler, .run = ErrorHandler.runTool });
    try std.testing.expectError(error.HandlerFailed, chained_runtime.freeze().runPreToolUse(alloc, .{
        .invocation = testInvocation(),
        .step_index = 1,
        .call_id = "call",
        .tool_name = "tool",
        .arguments_json = "{}",
    }));

    var handler = OutputHandler{ .output = "{\"ok\":true}" };
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    try runtime.registerPreToolUse(.{ .name = "rewrite", .ctx = &handler, .run = OutputHandler.runTool });
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, runtime.freeze().runPreToolUse(failing.allocator(), .{
        .invocation = testInvocation(),
        .step_index = 1,
        .call_id = "call",
        .tool_name = "tool",
        .arguments_json = "{}",
    }));
}

const StopCapture = struct {
    calls: usize = 0,
    third_called: bool = false,
    mutable_context: [8]u8 = .{ 'c', 'o', 'n', 't', 'i', 'n', 'u', 'e' },

    fn allow(raw: *anyopaque, _: definitions.StopInput) definitions.HandlerError!definitions.StopAction {
        const self: *StopCapture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return .allow;
    }

    fn continueOnce(raw: *anyopaque, _: definitions.StopInput) definitions.HandlerError!definitions.StopAction {
        const self: *StopCapture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return .{ .continue_once = &self.mutable_context };
    }

    fn third(raw: *anyopaque, _: definitions.StopInput) definitions.HandlerError!definitions.StopAction {
        const self: *StopCapture = @ptrCast(@alignCast(raw));
        self.third_called = true;
        return .allow;
    }
};

test "Stop returns the first owned continuation and honors can_continue" {
    const alloc = std.testing.allocator;
    var capture = StopCapture{};
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    try runtime.registerStop(.{ .name = "allow", .ctx = &capture, .run = StopCapture.allow });
    try runtime.registerStop(.{ .name = "continue", .ctx = &capture, .run = StopCapture.continueOnce });
    try runtime.registerStop(.{ .name = "never", .ctx = &capture, .run = StopCapture.third });
    const view = runtime.freeze();

    var outcome = view.runStop(alloc, .{
        .invocation = testInvocation(),
        .step_index = 3,
        .assistant_text = "candidate",
        .provider_disposition = .completed,
        .can_continue = true,
    });
    defer outcome.deinit(alloc);
    capture.mutable_context[0] = 'X';
    try std.testing.expect(outcome == .continue_once);
    try std.testing.expectEqualStrings("continue", outcome.continue_once);
    try std.testing.expectEqual(@as(usize, 2), capture.calls);
    try std.testing.expect(!capture.third_called);

    var normalized = view.runStop(alloc, .{
        .invocation = testInvocation(),
        .step_index = 3,
        .assistant_text = "candidate",
        .provider_disposition = .length_limited,
        .can_continue = false,
    });
    defer normalized.deinit(alloc);
    try std.testing.expect(normalized == .allow);
}

test "Stop fails open on handler errors, output limits, and copy failures" {
    const alloc = std.testing.allocator;

    for ([_]bool{ false, true }) |cancelled| {
        var error_handler = ErrorHandler{ .cancelled = cancelled };
        var error_runtime = Runtime.init(alloc);
        defer error_runtime.deinit();
        try error_runtime.registerStop(.{ .name = "error", .ctx = &error_handler, .run = ErrorHandler.runStop });
        var handler_failed = error_runtime.freeze().runStop(alloc, .{
            .invocation = testInvocation(),
            .step_index = 1,
            .assistant_text = "done",
            .provider_disposition = .completed,
            .can_continue = true,
        });
        defer handler_failed.deinit(alloc);
        try std.testing.expect(handler_failed == .allow);
    }

    const oversized = try alloc.alloc(u8, definitions.Limits.context_bytes + 1);
    defer alloc.free(oversized);
    var output_handler = OutputHandler{ .output = oversized };
    var output_runtime = Runtime.init(alloc);
    defer output_runtime.deinit();
    try output_runtime.registerStop(.{ .name = "oversized", .ctx = &output_handler, .run = OutputHandler.runStop });
    const view = output_runtime.freeze();
    var oversized_outcome = view.runStop(alloc, .{
        .invocation = testInvocation(),
        .step_index = 1,
        .assistant_text = "done",
        .provider_disposition = .completed,
        .can_continue = true,
    });
    defer oversized_outcome.deinit(alloc);
    try std.testing.expect(oversized_outcome == .allow);

    output_handler.output = "continue";
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var allocation_failed = view.runStop(failing.allocator(), .{
        .invocation = testInvocation(),
        .step_index = 1,
        .assistant_text = "done",
        .provider_disposition = .completed,
        .can_continue = true,
    });
    defer allocation_failed.deinit(failing.allocator());
    try std.testing.expect(allocation_failed == .allow);
}

test "hook telemetry retains invocation trace context" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const log_path = try std.fs.path.join(alloc, &.{ root, "telemetry.jsonl" });
    defer alloc.free(log_path);
    telemetry.configure(.{ .enabled = false });
    defer telemetry.configure(.{});
    telemetry.setLogPath(log_path);
    defer telemetry.setLogPath("");

    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    try runtime.registerPostTurnEnd(.{ .name = "test.context", .ctx = &runtime, .run = TestHandler.notePostTurnEnd });
    var invocation = testInvocation();
    invocation.telemetry_ctx = .{ .trace_id = @splat(1), .span_id = @splat(2), .turn_id = 8, .step_id = 9, .subagent_id = 10 };
    runtime.freeze().runPostTurnEnd(.{ .invocation = invocation, .outcome = .completed });

    telemetry.flush();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), log_path, .{});
    defer file.close(io_mod.getIo());
    const records = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(records);
    var lines = std.mem.tokenizeScalar(u8, records, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const record = parsed.value.object;
        try std.testing.expectEqualStrings("log", record.get("type").?.string);
        try std.testing.expectEqualStrings("hooks", record.get("scope").?.string);
        try std.testing.expectEqualStrings(if (count == 0) "handler_start" else "handler_finish", record.get("event").?.string);
        try std.testing.expectEqualStrings("01010101010101010101010101010101", record.get("trace_id").?.string);
        try std.testing.expectEqualStrings("0202020202020202", record.get("span_id").?.string);
        const attrs = record.get("attrs").?.object;
        try std.testing.expectEqual(@as(i64, 8), attrs.get("reirin.turn_id").?.integer);
        try std.testing.expectEqual(@as(i64, 9), attrs.get("reirin.step_id").?.integer);
        try std.testing.expectEqual(@as(i64, 10), attrs.get("reirin.subagent_id").?.integer);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}
