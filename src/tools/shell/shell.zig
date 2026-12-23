const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const command_admission = @import("../../core/permissions/command_admission.zig");
const command_contract = @import("../../core/execution/command_contract.zig");
const command_replay_store = @import("../../core/session/command_replay_store.zig");
const command_environment = @import("../../core/execution/command_environment.zig");
const telemetry = @import("../../core/telemetry/telemetry.zig");
const managed_execution = @import("../../core/execution/managed_execution.zig");
const detached_process = @import("../../core/execution/detached_process.zig");
const managed_contract = @import("../../core/execution/managed_execution_contract.zig");
const io_mod = @import("../../core/shared/io.zig");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const pathing = @import("../../core/workspace/pathing.zig");
const terminal_identity = @import("../../core/terminal/identity.zig");
const terminal_action_executor = @import("../../core/terminal/action_executor.zig");
const terminal_managed_observer = @import("../../core/terminal/managed_observer.zig");
const terminal_operation = @import("../../core/terminal/operation.zig");
const terminal_store = @import("../../core/terminal/store.zig");
const shell_resolver = @import("../../core/terminal/shell_resolver.zig");
const test_env = @import("../../core/shared/test_env.zig");
const sort_utils = @import("../../core/shared/sort_utils.zig");
const terminal_contracts = @import("../../core/terminal/contracts.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_result_limits = @import("../../core/tooling/tool_result_limits.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const result_commit = @import("../../core/tooling/result_commit.zig");
const types = @import("../../core/shared/types.zig");
const workspace_access = @import("../../core/workspace/workspace_access.zig");
const code_result_schema = @import("../../core/tooling/code_result_schema.zig");

const Allocator = std.mem.Allocator;

pub const max_inline_shell_bytes: usize = 8 * 1024;
pub const max_inline_failed_shell_bytes: usize = 16 * 1024;
const default_shell_wait_ms: u32 = 30_000;

pub const Action = enum {
    run,
    interact,
    stop,
};

const ShellKind = enum { executable };

pub const ShellInput = struct {
    kind: ShellKind,
    path: []const u8,
    clean_start: bool = false,
};

pub const Input = struct {
    action: Action,
    command: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    profile: ?command_environment.Profile = null,
    shell: ?ShellInput = null,
    tty: bool = false,
    detach: bool = false,
    yield_time_ms: u32 = managed_contract.default_yield_time_ms,
    timeout_ms: ?u64 = null,
    session_id: ?[]const u8 = null,
    chars: ?[]const u8 = null,
    force: bool = false,
    wait_for_text: ?[]const u8 = null,
    wait_for_quiet_ms: ?u32 = null,
};

pub const public_field_names = blk: {
    const fields = @typeInfo(Input).@"struct".fields;
    var names: [fields.len][]const u8 = undefined;
    for (fields, 0..) |field, index| names[index] = field.name;
    break :blk names;
};

pub const ActionFieldContract = struct {
    allowed: []const []const u8,
    required: []const []const u8,
    conflicts: []const tool_result_errors.TerminalActionFieldConflict = &.{},
};

pub fn actionFieldContract(action: Action) ActionFieldContract {
    return switch (action) {
        .run => .{
            .allowed = &.{ "action", "command", "cwd", "profile", "shell", "tty", "detach", "yield_time_ms", "timeout_ms" },
            .required = &.{ "action", "command" },
            .conflicts = &.{.{ "profile", "shell" }},
        },
        .interact => .{
            .allowed = &.{ "action", "session_id", "chars", "yield_time_ms", "wait_for_text", "wait_for_quiet_ms" },
            .required = &.{ "action", "session_id" },
        },
        .stop => .{
            .allowed = &.{ "action", "session_id", "force" },
            .required = &.{ "action", "session_id" },
        },
    };
}

const OwnedInput = struct {
    arena_state: std.heap.ArenaAllocator.State,
    value: Input,

    pub fn deinit(self: *OwnedInput, alloc: Allocator) void {
        self.arena_state.promote(alloc).deinit();
        self.* = undefined;
    }
};

pub fn decode(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    if (try decode_input(ctx, args_json)) |input| return .{ .input = input };
    return .{ .failure = try request_correction(ctx.allocator, args_json) };
}

pub fn decodeWait(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    const max_validation_bytes = 16 * 1024;
    const max_validation_fields = 16;
    if (args_json.len > max_validation_bytes) {
        return .{ .failure = try wait_correction_xml(ctx.allocator, &.{"shell_wait arguments exceed the validation size limit."}) };
    }
    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();
    var raw = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        args_json,
        .{ .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try wait_correction_xml(ctx.allocator, &.{"shell_wait arguments must be a valid JSON object."}) },
    };
    if (raw != .object) {
        return .{ .failure = try wait_correction_xml(ctx.allocator, &.{"shell_wait arguments must be an object."}) };
    }
    if (raw.object.count() > max_validation_fields) {
        return .{ .failure = try wait_correction_xml(ctx.allocator, &.{"shell_wait arguments exceed the field limit."}) };
    }

    var problems: std.ArrayList([]const u8) = .empty;
    if (raw.object.get("request")) |request| {
        if (request != .object) {
            return .{ .failure = try wait_correction_xml(ctx.allocator, &.{"request must be an object."}) };
        }
        if (raw.object.count() > 1) {
            try problems.append(arena, "request cannot be combined with other top-level fields.");
        }
        if (request.object.count() > max_validation_fields) {
            return .{ .failure = try wait_correction_xml(ctx.allocator, &.{"request exceeds the field limit."}) };
        }
        raw = request;
    }

    inline for (.{ "session_id", "timeout_ms", "yield_time_ms", "stop", "force" }) |field_name| {
        if (raw.object.get(field_name)) |value| {
            if (value == .null or (value == .string and tool_args.isNullPlaceholderText(value.string))) {
                _ = raw.object.orderedRemove(field_name);
            }
        }
    }

    var session_id: ?[]const u8 = null;
    var timeout_ms: ?u64 = null;
    var yield_time_ms: ?u64 = null;
    var stop_flag: bool = false;
    var force_flag: bool = false;

    var it = raw.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "session_id")) {
            if (value == .string and value.string.len > 0) {
                session_id = value.string;
            } else {
                try problems.append(arena, "session_id must be a non-empty string.");
            }
        } else if (std.mem.eql(u8, key, "timeout_ms")) {
            switch (value) {
                .integer => |n| {
                    if (n < 1) {
                        try problems.append(arena, "timeout_ms must be an integer >= 1.");
                    } else {
                        timeout_ms = @intCast(n);
                    }
                },
                .number_string => |s| {
                    if (std.fmt.parseInt(u64, s, 10)) |n| {
                        if (n < 1) {
                            try problems.append(arena, "timeout_ms must be an integer >= 1.");
                        } else {
                            timeout_ms = n;
                        }
                    } else |_| {
                        try problems.append(arena, "timeout_ms must be an integer >= 1.");
                    }
                },
                else => try problems.append(arena, "timeout_ms must be an integer >= 1."),
            }
        } else if (std.mem.eql(u8, key, "yield_time_ms")) {
            switch (value) {
                .integer => |n| {
                    if (n < 0) {
                        try problems.append(arena, "yield_time_ms must be an integer >= 0.");
                    } else {
                        yield_time_ms = @intCast(n);
                    }
                },
                .number_string => |s| {
                    if (std.fmt.parseInt(u64, s, 10)) |n| {
                        yield_time_ms = n;
                    } else |_| {
                        try problems.append(arena, "yield_time_ms must be an integer >= 0.");
                    }
                },
                else => try problems.append(arena, "yield_time_ms must be an integer >= 0."),
            }
        } else if (std.mem.eql(u8, key, "stop")) {
            if (value == .bool) {
                stop_flag = value.bool;
            } else {
                try problems.append(arena, "stop must be a boolean.");
            }
        } else if (std.mem.eql(u8, key, "force")) {
            if (value == .bool) {
                force_flag = value.bool;
            } else {
                try problems.append(arena, "force must be a boolean.");
            }
        } else {
            try problems.append(arena, try std.fmt.allocPrint(
                arena,
                "Field '{s}' is not supported by shell_wait. Use session_id, optional timeout_ms, and optional stop.",
                .{text_utils.utf8PrefixByBytes(key, 64)},
            ));
        }
    }

    if (session_id == null and raw.object.get("session_id") == null) {
        try problems.append(arena, "session_id is required.");
    }
    if (timeout_ms != null and yield_time_ms != null) {
        try problems.append(arena, "Fields 'timeout_ms' and 'yield_time_ms' cannot be used together.");
    }
    if (problems.items.len != 0) {
        return .{ .failure = try wait_correction_xml(ctx.allocator, problems.items) };
    }

    const input: Input = if (stop_flag) .{
        .action = .stop,
        .session_id = session_id.?,
        .force = force_flag,
        .yield_time_ms = 0,
    } else .{
        .action = .interact,
        .session_id = session_id.?,
        .yield_time_ms = if (timeout_ms) |t|
            @intCast(@min(t, @as(u64, managed_contract.max_wait_ceiling_ms)))
        else if (yield_time_ms) |y|
            @intCast(@min(y, @as(u64, managed_contract.max_wait_ceiling_ms)))
        else
            @min(default_shell_wait_ms, managed_contract.max_wait_ceiling_ms),
    };

    const owned = try ctx.allocator.create(OwnedInput);
    owned.* = .{
        .arena_state = arena_state.state,
        .value = input,
    };
    arena_state.state = .init;
    return .{ .input = .{
        .ptr = owned,
        .deinit_fn = tool_dispatch.deinitInput(OwnedInput),
    } };
}

fn wait_correction_xml(alloc: Allocator, problems: []const []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    out.writer.print("<tool_error type=\"invalid_shell_wait_request\" executed=\"false\" count=\"{d}\">\n", .{problems.len}) catch return error.OutOfMemory;
    for (problems) |problem| {
        out.writer.print("- {s}\n", .{problem}) catch return error.OutOfMemory;
    }
    out.writer.writeAll("</tool_error>") catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn decode_input(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!?tool_dispatch.ToolInput {
    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();
    var raw = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        args_json,
        .{ .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (raw != .object) return null;
    if (raw.object.get("request")) |request| {
        if (raw.object.count() != 1 or request != .object) return null;
        raw = request;
    }
    // Silently normalize common pretrained alias `workdir` -> `cwd`.
    if (raw.object.get("cwd") == null) {
        if (raw.object.fetchOrderedRemove("workdir")) |entry| {
            try raw.object.put(arena, "cwd", entry.value);
        }
    }
    const stop_requested = if (raw.object.fetchOrderedRemove("stop")) |entry|
        (entry.value == .bool and entry.value.bool)
    else
        false;
    const action: Action = if (raw.object.get("action")) |raw_action| blk: {
        if (raw_action != .string) return null;
        break :blk std.meta.stringToEnum(Action, raw_action.string) orelse return null;
    } else if (raw.object.get("command") != null)
        .run
    else if (raw.object.get("session_id") != null)
        (if (stop_requested or (raw.object.get("force") != null and raw.object.get("force").? == .bool and raw.object.get("force").?.bool))
            Action.stop
        else
            Action.interact)
    else
        return null;
    if (raw.object.get("action") == null) {
        try raw.object.put(arena, "action", .{ .string = @tagName(action) });
    }
    elideKnownNullFields(&raw.object);

    var correction_scratch: ActionFieldCorrectionScratch = .{};
    defer correction_scratch.deinit(ctx.allocator);
    if (try actionFieldCorrection(
        ctx.allocator,
        action,
        raw.object,
        &correction_scratch,
    ) != null) return null;
    normalizeCompositeArgument(arena, &raw, "shell") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var input = std.json.parseFromValueLeaky(Input, arena, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (raw.object.get("yield_time_ms") == null) {
        input.yield_time_ms = if (action == .run and input.timeout_ms != null)
            @max(
                defaultYieldTime(.run),
                @as(u32, @intCast(@min(input.timeout_ms.?, @as(u64, managed_contract.max_yield_time_ms)))),
            )
        else
            defaultYieldTime(action);
    } else {
        // The wait only decides when a still-running command hands back its session,
        // so clamp oversized requests rather than refusing to run the command.
        input.yield_time_ms = @min(input.yield_time_ms, maxYieldTime(action));
    }
    if (argument_problem(input) != null) return null;
    const owned = try ctx.allocator.create(OwnedInput);
    owned.* = .{
        .arena_state = arena_state.state,
        .value = input,
    };
    arena_state.state = .init;
    return .{
        .ptr = owned,
        .deinit_fn = tool_dispatch.deinitInput(OwnedInput),
    };
}

fn defaultYieldTime(action: Action) u32 {
    return switch (action) {
        .run => @min(@as(u32, 120_000), managed_contract.max_yield_time_ms),
        .interact => managed_contract.default_wait_ceiling_ms,
        .stop => 0,
    };
}

fn maxYieldTime(action: Action) u32 {
    return switch (action) {
        .run => managed_contract.max_yield_time_ms,
        .interact => managed_contract.max_wait_ceiling_ms,
        .stop => 0,
    };
}

fn effective_interact_yield_time(has_input: bool, requested_ms: u32) u32 {
    if (!has_input) {
        return @min(requested_ms, managed_contract.max_wait_ceiling_ms);
    }
    return @min(requested_ms, 30_000);
}

fn request_correction(alloc: Allocator, args_json: []const u8) Allocator.Error![]u8 {
    const max_validation_bytes = 16 * 1024;
    const max_validation_fields = 32;
    if (args_json.len > max_validation_bytes) {
        return correction_json(alloc, &.{"Shell arguments exceed the detailed validation size limit."});
    }
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();
    var raw = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return correction_json(alloc, &.{"Shell arguments must be a valid JSON object."}),
    };
    if (raw != .object) return correction_json(alloc, &.{"Shell arguments must be an object."});
    if (raw.object.count() > max_validation_fields) {
        return correction_json(alloc, &.{"Shell arguments exceed the detailed validation field limit."});
    }

    var problems: std.ArrayList([]const u8) = .empty;
    if (raw.object.get("request")) |request| {
        if (request != .object) return correction_json(alloc, &.{"request must be an object."});
        if (request.object.count() > max_validation_fields) {
            return correction_json(alloc, &.{"request exceeds the detailed validation field limit."});
        }
        if (raw.object.count() > 1) {
            try problems.append(arena, "request cannot be combined with other top-level fields.");
        }
        raw = request;
    }
    if (raw.object.get("cwd") == null) {
        if (raw.object.fetchOrderedRemove("workdir")) |entry| {
            try raw.object.put(arena, "cwd", entry.value);
        }
    }
    const stop_requested = if (raw.object.fetchOrderedRemove("stop")) |entry|
        (entry.value == .bool and entry.value.bool)
    else
        false;
    const action_value = raw.object.get("action");
    const action: ?Action = if (action_value) |av|
        (if (av == .string) std.meta.stringToEnum(Action, av.string) else null)
    else if (raw.object.get("command") != null)
        .run
    else if (raw.object.get("session_id") != null)
        (if (stop_requested or (raw.object.get("force") != null and raw.object.get("force").? == .bool and raw.object.get("force").?.bool))
            Action.stop
        else
            Action.interact)
    else
        null;
    if (action == null) {
        try problems.append(arena, "Pass command (to run a command) or session_id (to interact with/stop a running session).");
        return correction_json(alloc, problems.items);
    }
    if (raw.object.get("action") == null) {
        try raw.object.put(arena, "action", .{ .string = @tagName(action.?) });
    }
    elideKnownNullFields(&raw.object);

    var scratch: ActionFieldCorrectionScratch = .{};
    if (try actionFieldCorrection(arena, action.?, raw.object, &scratch)) |correction| {
        for (correction.invalid_fields) |name| {
            try problems.append(arena, try std.fmt.allocPrint(
                arena,
                "Field '{s}' is not supported.",
                .{text_utils.utf8PrefixByBytes(name, 64)},
            ));
        }
        if (correction.invalid_fields.len > 0) {
            try problems.append(arena, "Use flat fields: command, cwd, timeout_ms, detach (or use shell_wait with session_id for running sessions).");
        }
        for (correction.missing_fields) |name| {
            try problems.append(arena, try std.fmt.allocPrint(arena, "Field '{s}' is required.", .{name}));
        }
        for (correction.conflicts) |conflict| {
            try problems.append(arena, try std.fmt.allocPrint(arena, "Fields '{s}' and '{s}' cannot be used together.", .{ conflict[0], conflict[1] }));
        }
    }
    if (problems.items.len != 0) return correction_json(alloc, problems.items);

    normalizeCompositeArgument(arena, &raw, "shell") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return correction_json(alloc, &.{"shell must be an object matching its schema."}),
    };
    if (std.json.parseFromValueLeaky(Input, arena, raw, .{})) |value| {
        var input = value;
        input.yield_time_ms = @min(input.yield_time_ms, maxYieldTime(input.action));
        if (argument_problem(input)) |problem| return correction_json(alloc, &.{problem});
    } else |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        inline for (@typeInfo(Input).@"struct".fields) |field| {
            if (raw.object.get(field.name)) |value| {
                if (std.json.parseFromValueLeaky(field.type, arena, value, .{})) |_| {} else |field_err| {
                    if (field_err == error.OutOfMemory) return error.OutOfMemory;
                    const T = if (@typeInfo(field.type) == .optional) @typeInfo(field.type).optional.child else field.type;
                    const expected = comptime switch (@typeInfo(T)) {
                        .int => std.fmt.comptimePrint("an integer from {d} through {d}", .{ std.math.minInt(T), std.math.maxInt(T) }),
                        .bool => "a boolean",
                        .pointer => "a string",
                        .@"enum" => "an advertised value",
                        else => "an object matching its schema",
                    };
                    try problems.append(arena, field.name ++ " must be " ++ expected ++ ".");
                }
            }
        }
    }
    return correction_json(alloc, if (problems.items.len > 0) problems.items else &.{"Shell arguments do not match the action schema."});
}

fn correction_json(alloc: Allocator, problems: []const []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    out.writer.print("<tool_error type=\"invalid_shell_request\" executed=\"false\" count=\"{d}\">\n", .{problems.len}) catch return error.OutOfMemory;
    for (problems) |problem| {
        out.writer.print("- {s}\n", .{problem}) catch return error.OutOfMemory;
    }
    out.writer.writeAll("</tool_error>") catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn argument_problem(input: Input) ?[]const u8 {
    switch (input.action) {
        .run => {
            const command = input.command orelse return "command is required.";
            if (command.len == 0 or command.len > terminal_contracts.max_command_bytes) return "command must contain 1-65536 bytes.";
            if (input.timeout_ms == 0) return "timeout_ms must be at least 1.";
            if (input.profile != null and input.shell != null) return "profile and shell are mutually exclusive.";
            if (!input.tty and input.shell != null) return "shell requires tty=true.";
            if (input.yield_time_ms > managed_contract.max_yield_time_ms) return std.fmt.comptimePrint("yield_time_ms must be between 0 and {d}.", .{managed_contract.max_yield_time_ms});
            if (input.detach and input.tty) return "detach and tty cannot both be true.";
            if (input.detach and input.timeout_ms != null) return "timeout_ms is unavailable when detach is true.";
        },
        .interact => {
            if (input.yield_time_ms > managed_contract.max_wait_ceiling_ms) return std.fmt.comptimePrint("yield_time_ms must be between 0 and {d}.", .{managed_contract.max_wait_ceiling_ms});
            if (input.chars) |chars| {
                if (chars.len > terminal_contracts.max_write_bytes) return "chars exceed 65536 bytes.";
            }
            if (input.wait_for_text) |needle| {
                if (needle.len == 0 or needle.len > managed_contract.max_wait_for_text_bytes) {
                    return std.fmt.comptimePrint("wait_for_text must contain 1-{d} bytes.", .{managed_contract.max_wait_for_text_bytes});
                }
            }
            if (input.wait_for_quiet_ms) |quiet_ms| {
                if (quiet_ms == 0 or quiet_ms > managed_contract.max_wait_for_quiet_ms) {
                    return std.fmt.comptimePrint("wait_for_quiet_ms must be between 1 and {d}.", .{managed_contract.max_wait_for_quiet_ms});
                }
            }
        },
        .stop => {},
    }
    return null;
}

fn normalizeCompositeArgument(
    alloc: Allocator,
    root: *std.json.Value,
    field_name: []const u8,
) !void {
    const value = root.object.getPtr(field_name) orelse return;
    try tool_args.normalizeCompositeObjectValue(alloc, value);
}

fn elideKnownNullFields(object: *std.json.ObjectMap) void {
    for (public_field_names[1..]) |field_name| {
        const value = object.get(field_name) orelse continue;
        if (value == .null or
            (value == .string and tool_args.isNullPlaceholderText(value.string)))
        {
            _ = object.orderedRemove(field_name);
        }
    }
}

const ActionFieldCorrectionScratch = struct {
    invalid_fields: std.ArrayList([]const u8) = .empty,
    missing_fields: [public_field_names.len][]const u8 = undefined,
    conflicts: [public_field_names.len]tool_result_errors.TerminalActionFieldConflict = undefined,

    fn deinit(self: *ActionFieldCorrectionScratch, alloc: Allocator) void {
        self.invalid_fields.deinit(alloc);
        self.* = undefined;
    }
};

fn actionFieldCorrection(
    alloc: Allocator,
    action: Action,
    object: std.json.ObjectMap,
    scratch: *ActionFieldCorrectionScratch,
) Allocator.Error!?tool_result_errors.TerminalActionFieldCorrection {
    const field_contract = actionFieldContract(action);
    try scratch.invalid_fields.ensureTotalCapacity(alloc, object.count());
    var fields = object.iterator();
    while (fields.next()) |entry| {
        var allowed = false;
        for (field_contract.allowed) |name| {
            if (std.mem.eql(u8, entry.key_ptr.*, name)) {
                allowed = true;
                break;
            }
        }
        if (!allowed) scratch.invalid_fields.appendAssumeCapacity(entry.key_ptr.*);
    }
    sort_utils.sort(
        []const u8,
        scratch.invalid_fields.items,
        {},
        struct {
            fn lessThan(_: void, left: []const u8, right: []const u8) bool {
                return std.mem.order(u8, left, right) == .lt;
            }
        }.lessThan,
    );
    var missing_count: usize = 0;
    for (field_contract.required) |name| {
        if (object.get(name) != null) continue;
        scratch.missing_fields[missing_count] = name;
        missing_count += 1;
    }
    var conflict_count: usize = 0;
    for (field_contract.conflicts) |conflict| {
        if (object.get(conflict[0]) == null or object.get(conflict[1]) == null) continue;
        scratch.conflicts[conflict_count] = conflict;
        conflict_count += 1;
    }
    if (scratch.invalid_fields.items.len == 0 and
        missing_count == 0 and
        conflict_count == 0)
    {
        return null;
    }
    return .{
        .action = @tagName(action),
        .invalid_fields = scratch.invalid_fields.items,
        .missing_fields = scratch.missing_fields[0..missing_count],
        .allowed_fields = field_contract.allowed,
        .conflicts = scratch.conflicts[0..conflict_count],
    };
}

pub fn validate(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!?[]u8 {
    const input = erased.as(OwnedInput).value;
    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();
    return switch (input.action) {
        .run => validateRun(ctx, arena, input),
        .interact => validateInteract(ctx, input),
        .stop => null,
    };
}

fn validateInteract(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
) tool_dispatch.DispatchError!?[]u8 {
    if (argument_problem(input)) |problem| return try mem_utils.dupe(ctx.allocator, problem);
    return null;
}

fn validateRun(
    ctx: tool_dispatch.DispatchContext,
    arena: Allocator,
    input: Input,
) tool_dispatch.DispatchError!?[]u8 {
    if (argument_problem(input)) |problem| return try mem_utils.dupe(ctx.allocator, problem);
    _ = resolveCwd(arena, ctx, input.cwd) catch |err| {
        return try std.fmt.allocPrint(
            ctx.allocator,
            "shell run cwd is invalid: {s}",
            .{@errorName(err)},
        );
    };
    if (!input.tty) {
        _ = commandEnvironment(arena, ctx, input.profile) catch |err| {
            return try std.fmt.allocPrint(
                ctx.allocator,
                "shell run profile is invalid: {s}",
                .{@errorName(err)},
            );
        };
    }
    return null;
}

pub fn validateWait(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!?[]u8 {
    return validate(ctx, erased);
}

pub fn call(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(OwnedInput).value;
    return switch (input.action) {
        .run => callRun(ctx, input),
        .interact => callInteract(ctx, input),
        .stop => callStop(ctx, input),
    };
}

pub fn callWait(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(OwnedInput).value;
    return switch (input.action) {
        .interact => callInteract(ctx, input),
        .stop => callStop(ctx, input),
        .run => unreachable,
    };
}

fn callRun(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (input.tty) {
        return callTtyRun(ctx, input);
    }
    if (input.detach) {
        return callDetachedRun(ctx, input);
    }
    const runtime = ctx.managed_executions orelse return unavailable(ctx);
    const execution_authority = ctx.execution_authority orelse return unavailable(ctx);
    const authority = switch (execution_authority) {
        .run_command => |value| value,
        else => return unavailable(ctx),
    };
    const command = input.command.?;
    var request_arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer mem_utils.deinit_arena(request_arena_state);
    const request_arena = request_arena_state.allocator();
    const cwd = resolveCwd(request_arena, ctx, input.cwd) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = try std.fmt.allocPrint(
            ctx.allocator,
            "shell run cwd is invalid: {s}",
            .{@errorName(err)},
        ) };
    };
    const environment = commandEnvironment(
        request_arena,
        ctx,
        input.profile,
    ) catch |err| {
        return .{ .failure = try std.fmt.allocPrint(
            ctx.allocator,
            "shell run profile is invalid: {s}",
            .{@errorName(err)},
        ) };
    };
    var execution_id_buffer: [64]u8 = undefined;
    const execution_id = runtime.generatedId(&execution_id_buffer) catch |err|
        return runtimeFailure(ctx, err);
    var prepared = runtime.startCaptured(ctx.allocator, .{
        .telemetry_ctx = ctx.telemetry_ctx,
        .execution_id = execution_id,
        .command = command,
        .cwd = cwd,
        .workspace_root = ctx.workspace_root,
        .environment = environment,
        .authority = authority,
        .max_output_bytes = ctx.max_command_output_bytes,
        .timeout_ms = if (input.timeout_ms) |value|
            std.math.cast(usize, value) orelse return unavailable(ctx)
        else
            ctx.command_timeout_ms,
        .command_artifact_dir = ctx.command_artifact_dir,
        .replay_capability = ctx.session_child_capability,
        .output_chunk_lifecycle_id = ctx.output_chunk_lifecycle_id,
        .output_chunk_ctx = ctx.output_chunk_ctx,
        .on_output_chunk = ctx.on_output_chunk,
        .yield_time_ms = input.yield_time_ms,
        .cancel_flag = ctx.cancel_flag,
    }) catch |err| {
        if (err == error.Cancelled and
            ctx.cancel_flag != null and
            ctx.cancel_flag.?.load(.seq_cst))
        {
            return error.Cancelled;
        }
        return runtimeFailure(ctx, err);
    };
    defer prepared.deinit(ctx.allocator);
    return finishPrepared(ctx, runtime, &prepared, .command);
}

/// Starts a command that is not owned by this session: no session_id, no
/// output capture, and no cleanup when the turn, session or process ends.
fn callDetachedRun(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (comptime !detached_process.supported) return runtimeFailure(ctx, error.DetachUnsupported);
    if (ctx.captured_command_host == .workspace_clean) return runtimeFailure(ctx, error.DetachUnsupported);
    const command = input.command.?;
    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();
    const cwd = resolveCwd(arena, ctx, input.cwd) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return runtimeFailure(ctx, err);
    };
    const environment = commandEnvironment(arena, ctx, input.profile) catch |err|
        return runtimeFailure(ctx, err);
    requireShellAuthority(ctx, .{
        .command = command,
        .resolved_cwd = cwd,
        .target_os = builtin.os.tag,
        .environment = environment,
        .execution_mode = .detached,
    }) catch |err| return runtimeFailure(ctx, err);
    const invocation = shell_resolver.capturedInvocation(arena, environment, command) catch |err|
        return runtimeFailure(ctx, err);
    var started = detached_process.start(arena, .{
        .argv = invocation.argv(),
        .cwd = cwd,
    }) catch |err| return runtimeFailure(ctx, err);
    defer started.deinit(arena);
    telemetry.log(.info, "shell", ctx.telemetry_ctx, "shell detached run started pid={d}", .{started.pid});
    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer mem_utils.deinitWriter(&out);
    out.writer.print("<shell state=\"detached\" pid=\"{d}\" log=\"", .{started.pid}) catch return error.OutOfMemory;
    writeXmlAttrValue(&out.writer, started.log_path) catch return error.OutOfMemory;
    out.writer.writeAll("\">\nNot owned by this session; it keeps running after reirin exits. Read the log or probe it to check readiness; stop it with kill.\n</shell>") catch return error.OutOfMemory;
    return .{ .success = try out.toOwnedSlice() };
}

fn writeXmlAttrValue(writer: *std.Io.Writer, value: []const u8) !void {
    for (value) |byte| {
        switch (byte) {
            '&' => try writer.writeAll("&amp;"),
            '"' => try writer.writeAll("&quot;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            else => try writer.writeByte(byte),
        }
    }
}

fn callInteract(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runtime = ctx.managed_executions orelse return unavailable(ctx);
    const session_id = input.session_id.?;
    ensureOwnedTtyIndexed(ctx, runtime, session_id) catch |err|
        return runtimeFailure(ctx, err);
    const chars = input.chars orelse "";
    const yield_time_ms = effective_interact_yield_time(chars.len != 0, input.yield_time_ms);
    if (runtime.isTombstone(session_id)) {
        if (chars.len != 0) return runtimeFailure(ctx, error.ExecutionTerminal);
        if (runtime.retainedTerminalSnapshot(ctx.allocator, session_id) catch |err|
            return runtimeFailure(ctx, err)) |retained|
        {
            var prepared = retained;
            defer prepared.deinit(ctx.allocator);
            return finishPrepared(ctx, runtime, &prepared, .command);
        }
    }
    const condition: managed_contract.WaitCondition = .{
        .wait_for_text = input.wait_for_text,
        .wait_for_quiet_ms = input.wait_for_quiet_ms,
    };
    if (runtime.backendFor(session_id) == .tty) {
        return callTtyInteract(ctx, input, yield_time_ms, condition);
    }
    if (chars.len != 0) return runtimeFailure(ctx, error.InvalidBackend);
    var prepared = runtime.waitWithCondition(
        ctx.allocator,
        session_id,
        yield_time_ms,
        condition,
        ctx.cancel_flag,
    ) catch |err| return runtimeFailure(ctx, err);
    defer prepared.deinit(ctx.allocator);
    return finishPrepared(ctx, runtime, &prepared, .command);
}

fn callStop(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runtime = ctx.managed_executions orelse return unavailable(ctx);
    const session_id = input.session_id.?;
    ensureOwnedTtyIndexed(ctx, runtime, session_id) catch |err|
        return runtimeFailure(ctx, err);
    if (runtime.isTombstone(session_id)) {
        if (runtime.retainedTerminalSnapshot(ctx.allocator, session_id) catch |err|
            return runtimeFailure(ctx, err)) |retained|
        {
            var prepared = retained;
            defer prepared.deinit(ctx.allocator);
            return finishPrepared(ctx, runtime, &prepared, .stop);
        }
    }
    if (runtime.backendFor(session_id) == .tty) {
        if (runtime.stateFor(session_id)) |state| {
            if (state != .running) {
                return finishTerminalTtyStop(ctx, runtime, session_id, state);
            }
        }
        refreshTtyExecution(ctx, runtime, session_id, "") catch |err|
            return runtimeFailure(ctx, err);
        if (runtime.stateFor(session_id)) |state| {
            if (state != .running) {
                return finishTerminalTtyStop(ctx, runtime, session_id, state);
            }
        }
        return callTtyStop(ctx, input);
    }
    var prepared = runtime.stop(
        ctx.allocator,
        session_id,
        input.force,
    ) catch |err| return runtimeFailure(ctx, err);
    defer prepared.deinit(ctx.allocator);
    return finishPrepared(ctx, runtime, &prepared, .stop);
}

const ParsedTerminalExecution = struct {
    result: terminal_contracts.OwnedResult,

    fn deinit(self: *ParsedTerminalExecution, alloc: Allocator) void {
        self.result.deinit(alloc);
        self.* = undefined;
    }
};

fn callTtyRun(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runtime = ctx.managed_executions orelse return unavailable(ctx);
    const owner = ctx.session_child_capability orelse return unavailable(ctx);
    const durable_session_id = ctx.terminal_owner_session_id orelse return unavailable(ctx);
    const command = input.command.?;
    const cwd = resolveCwd(ctx.allocator, ctx, input.cwd) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return runtimeFailure(ctx, err);
    };
    defer mem_utils.free(ctx.allocator, @constCast(cwd));
    var shell_arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer mem_utils.deinit_arena(shell_arena_state);
    var login_shell_buffer: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&login_shell_buffer);
    const shell = ttyShell(shell_arena_state.allocator(), input, configured) catch |err|
        return runtimeFailure(ctx, err);
    const environment = shell_resolver.environmentForShellSpec(
        shell_arena_state.allocator(),
        configured,
        shell,
    ) catch |err| return runtimeFailure(ctx, err);
    requireShellAuthority(ctx, .{
        .command = command,
        .resolved_cwd = cwd,
        .target_os = builtin.os.tag,
        .environment = environment,
        .execution_mode = .tty,
    }) catch |err| return runtimeFailure(ctx, err);
    runtime.reserveTtyCapacity() catch |err| return runtimeFailure(ctx, err);
    var capacity_reserved = true;
    defer if (capacity_reserved) runtime.releaseTtyCapacity();
    var profile_user_buffer: [64]u8 = undefined;
    const profile_user = terminal_identity.profileUser(&profile_user_buffer) orelse
        return unavailable(ctx);
    var persistence = terminal_operation.prepareStartPersistence(ctx.allocator, .{
        .profile_user = profile_user,
        .durable_session_id = durable_session_id,
        .workspace_root = ctx.workspace_root,
        .cwd = cwd,
        .transport_role = ctx.terminal_transport_role,
        .backend = .native,
        .actor = .agent,
        .controls = .full(),
        .lifetime = .session,
    }) catch |err| return runtimeFailure(ctx, err);
    defer persistence.deinit();
    const request = terminal_contracts.ActionRequest{ .start = .{
        .cwd = cwd,
        .command = command,
        .shell = shell,
        .backend = .native,
        .return_when = if (input.yield_time_ms == 0) .started else .exit,
        .wait_ceiling_ms = @max(@as(u64, 1), input.yield_time_ms),
        .timeout_ms = input.timeout_ms,
        .persistence = persistence.view(),
    } };
    var executed = executeTerminal(ctx, request) catch |err|
        return runtimeFailure(ctx, err);
    defer executed.deinit(ctx.allocator);
    const started = switch (executed.result.view()) {
        .failure => return cloneTerminalFailure(ctx, executed.result.view()),
        .success => |success| switch (success) {
            .start => |value| value,
            else => return runtimeFailure(ctx, error.InvalidTerminalResult),
        },
    };
    var session_owned = true;
    defer if (session_owned) closeTtyBestEffort(ctx, started.session.session_id);
    const initial_state = terminal_managed_observer.snapshotState(started.session, started.outcome);
    var observed = terminal_managed_observer.observe(
        ttyObserverContext(ctx, runtime) orelse return unavailable(ctx),
        started.session.session_id,
        initial_state,
        null,
    ) catch |err| return runtimeFailure(ctx, err);
    defer observed.deinit(ctx.allocator);
    finalizeCompletedTty(ctx, started.session.session_id, observed.state) catch |err|
        return runtimeFailure(ctx, err);
    var prepared = runtime.registerTty(ctx.allocator, .{
        .execution_id = started.session.session_id,
        .command = command,
        .cwd = cwd,
        .state = observed.state,
        .output = observed.output,
        .replay_output = observed.replay_output,
        .next_cursor = observed.next_cursor,
        .output_incomplete = observed.output_incomplete,
        .error_name = if (observed.timed_out) "TimeoutExpired" else null,
        .max_output_bytes = ctx.max_command_output_bytes,
        .published_running = observed.state == .running,
        .capacity_reserved = true,
        .replay_capability = ctx.session_child_capability,
    }) catch |err| return runtimeFailure(ctx, err);
    capacity_reserved = false;
    session_owned = false;
    defer prepared.deinit(ctx.allocator);
    _ = owner;
    return finishPrepared(ctx, runtime, &prepared, .command);
}

fn callTtyInteract(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
    yield_time_ms: u32,
    condition: managed_contract.WaitCondition,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runtime = ctx.managed_executions orelse return unavailable(ctx);
    const session_id = input.session_id.?;
    if (runtime.isTombstone(session_id)) {
        return runtimeFailure(ctx, error.ExecutionTerminal);
    }
    var state: managed_execution.SnapshotState = .running;
    var accepted_bytes: ?u32 = null;
    const chars = input.chars orelse "";
    if (chars.len != 0) {
        if (runtime.backendFor(session_id) != .tty) {
            return runtimeFailure(ctx, error.InvalidBackend);
        }
        var ready = executeAuthorizedTerminal(ctx, session_id, .{ .wait = .{
            .session_id = session_id,
            .return_when = .started,
            .safety_ceiling_ms = 20_000,
            .authority = null,
        } }) catch |err| return runtimeFailure(ctx, err);
        defer ready.deinit(ctx.allocator);
        const ready_result = switch (ready.result.view()) {
            .failure => return cloneTerminalFailure(ctx, ready.result.view()),
            .success => |success| switch (success) {
                .wait => |value| value,
                else => return runtimeFailure(ctx, error.InvalidTerminalResult),
            },
        };
        if (ready_result.session.lifecycle != .running) {
            return runtimeFailure(ctx, error.TerminalNotReady);
        }

        var acquired = executeAuthorizedTerminal(ctx, session_id, .{ .write = .{
            .session_id = session_id,
            .lease = .acquire,
            .authority = null,
        } }) catch |err| return runtimeFailure(ctx, err);
        defer acquired.deinit(ctx.allocator);
        switch (acquired.result.view()) {
            .failure => return cloneTerminalFailure(ctx, acquired.result.view()),
            .success => |success| switch (success) {
                .write => {},
                else => return runtimeFailure(ctx, error.InvalidTerminalResult),
            },
        }
        var release_needed = true;
        defer if (release_needed) releaseTtyLease(ctx, session_id);

        var used = executeAuthorizedTerminal(ctx, session_id, .{ .write = .{
            .session_id = session_id,
            .payload = .{ .text = chars },
            .lease = .use,
            .authority = null,
        } }) catch |err| return runtimeFailure(ctx, err);
        defer used.deinit(ctx.allocator);
        accepted_bytes = switch (used.result.view()) {
            .failure => return cloneTerminalFailure(ctx, used.result.view()),
            .success => |success| switch (success) {
                .write => |value| value.accepted_bytes,
                else => return runtimeFailure(ctx, error.InvalidTerminalResult),
            },
        };

        var released = executeAuthorizedTerminal(ctx, session_id, .{ .write = .{
            .session_id = session_id,
            .lease = .release,
            .authority = null,
        } }) catch |err| return runtimeFailure(ctx, err);
        defer released.deinit(ctx.allocator);
        const facts = switch (released.result.view()) {
            .failure => return cloneTerminalFailure(ctx, released.result.view()),
            .success => |success| switch (success) {
                .write => |value| value.session,
                else => return runtimeFailure(ctx, error.InvalidTerminalResult),
            },
        };
        release_needed = false;
        state = terminal_managed_observer.snapshotState(facts, null);
    }
    const waiter_id = runtime.reserveExternalWait(session_id) catch |err|
        return runtimeFailure(ctx, err);
    defer runtime.releaseExternalWait(session_id, waiter_id);
    const observer_ctx = ttyObserverContext(ctx, runtime) orelse return unavailable(ctx);
    const start_cursor = runtime.ttyCursorFor(session_id);
    if (state == .running and yield_time_ms != 0) {
        if (condition.isEmpty()) {
            var waited = executeAuthorizedTerminal(ctx, session_id, .{ .wait = .{
                .session_id = session_id,
                .return_when = .exit,
                .safety_ceiling_ms = yield_time_ms,
                .authority = null,
            } }) catch |err| return runtimeFailure(ctx, err);
            defer waited.deinit(ctx.allocator);
            const result = switch (waited.result.view()) {
                .failure => return cloneTerminalFailure(ctx, waited.result.view()),
                .success => |success| switch (success) {
                    .wait => |value| value,
                    else => return runtimeFailure(ctx, error.InvalidTerminalResult),
                },
            };
            state = terminal_managed_observer.snapshotState(result.session, result.outcome);
        } else {
            state = waitTtyCondition(
                ctx,
                runtime,
                observer_ctx,
                session_id,
                waiter_id,
                state,
                start_cursor,
                yield_time_ms,
                condition,
            ) catch |err| return runtimeFailure(ctx, err);
        }
    }
    var observed = terminal_managed_observer.observe(
        observer_ctx,
        session_id,
        state,
        start_cursor,
    ) catch |err|
        return runtimeFailure(ctx, err);
    defer observed.deinit(ctx.allocator);
    if (runtime.externalWaitPreempted(session_id, waiter_id)) {
        return runtimeFailure(ctx, error.WaitPreempted);
    }
    finalizeCompletedTty(ctx, session_id, observed.state) catch |err|
        return runtimeFailure(ctx, err);
    var prepared = runtime.updateTty(ctx.allocator, .{
        .execution_id = session_id,
        .command = "",
        .state = observed.state,
        .output = observed.output,
        .replay_output = observed.replay_output,
        .next_cursor = observed.next_cursor,
        .output_incomplete = observed.output_incomplete,
        .error_name = if (observed.timed_out) "TimeoutExpired" else null,
        .max_output_bytes = ctx.max_command_output_bytes,
        .published_running = true,
    }) catch |err| return runtimeFailure(ctx, err);
    defer prepared.deinit(ctx.allocator);
    return if (accepted_bytes) |count|
        finishPreparedWithAccepted(ctx, runtime, &prepared, count)
    else
        finishPrepared(ctx, runtime, &prepared, .command);
}

fn waitTtyCondition(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    observer_ctx: terminal_managed_observer.Context,
    session_id: []const u8,
    waiter_id: u64,
    initial_state: managed_execution.SnapshotState,
    start_cursor: ?managed_execution.TtyCursor,
    yield_time_ms: u32,
    condition: managed_contract.WaitCondition,
) !managed_execution.SnapshotState {
    try condition.validate();
    var state = initial_state;
    var probe_cursor = start_cursor;
    const started_ms = io_mod.awakeMillis();
    const deadline_ms = started_ms + @as(i64, yield_time_ms);
    var last_output_ms = started_ms;
    var needle_tail: [managed_contract.max_wait_for_text_bytes]u8 = undefined;
    var needle_tail_len: usize = 0;

    while (true) {
        if (runtime.externalWaitPreempted(session_id, waiter_id)) {
            return error.WaitPreempted;
        }
        if (ctx.cancel_flag) |flag| {
            if (flag.load(.seq_cst)) return error.Cancelled;
        }
        var probe = try terminal_managed_observer.observe(
            observer_ctx,
            session_id,
            state,
            probe_cursor,
        );
        defer probe.deinit(ctx.allocator);

        state = probe.state;
        const now_ms = io_mod.awakeMillis();
        const cursor_advanced = if (probe_cursor) |prev|
            probe.next_cursor.segment > prev.segment or
                (probe.next_cursor.segment == prev.segment and probe.next_cursor.offset > prev.offset)
        else
            probe.replay_output.len != 0;
        if (cursor_advanced or probe.replay_output.len != 0 or probe.output.len != 0) {
            last_output_ms = now_ms;
        }
        probe_cursor = probe.next_cursor;

        if (state != .running) return state;

        if (condition.wait_for_text) |needle| {
            if (matchTtyChunk(needle, probe.output, probe.replay_output, &needle_tail, &needle_tail_len)) {
                return state;
            }
        }

        if (now_ms >= deadline_ms) return state;
        var remaining_ms: i64 = deadline_ms - now_ms;

        if (condition.wait_for_quiet_ms) |quiet_ms| {
            const quiet_deadline_ms = last_output_ms + @as(i64, quiet_ms);
            if (now_ms >= quiet_deadline_ms) return state;
            remaining_ms = @min(remaining_ms, quiet_deadline_ms - now_ms);
        }

        const poll_ms: i64 = @min(remaining_ms, 10);
        try io_mod.sleep(@as(u64, @intCast(poll_ms)) * std.time.ns_per_ms);
    }
}

fn matchTtyChunk(
    needle: []const u8,
    output: []const u8,
    replay_output: []const u8,
    tail_buf: *[managed_contract.max_wait_for_text_bytes]u8,
    tail_len: *usize,
) bool {
    if (needle.len == 0) return false;
    if (output.len != 0 and std.mem.find(u8, output, needle) != null) return true;
    if (replay_output.len == 0) return false;
    if (std.mem.find(u8, replay_output, needle) != null) return true;
    if (needle.len > 1) {
        const max_tail = needle.len - 1;
        if (tail_len.* != 0) {
            var bridge: [managed_contract.max_wait_for_text_bytes * 2]u8 = undefined;
            const head_len = @min(replay_output.len, max_tail);
            @memcpy(bridge[0..tail_len.*], tail_buf[0..tail_len.*]);
            @memcpy(bridge[tail_len.* .. tail_len.* + head_len], replay_output[0..head_len]);
            if (std.mem.find(u8, bridge[0 .. tail_len.* + head_len], needle) != null) return true;
        }
        if (replay_output.len >= max_tail) {
            @memcpy(tail_buf[0..max_tail], replay_output[replay_output.len - max_tail ..]);
            tail_len.* = max_tail;
        } else {
            const old_keep = @min(tail_len.*, max_tail - replay_output.len);
            const old_start = tail_len.* - old_keep;
            std.mem.copyForwards(u8, tail_buf[0..old_keep], tail_buf[old_start..tail_len.*]);
            @memcpy(tail_buf[old_keep .. old_keep + replay_output.len], replay_output);
            tail_len.* = old_keep + replay_output.len;
        }
    }
    return false;
}

fn callTtyStop(
    ctx: tool_dispatch.DispatchContext,
    input: Input,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runtime = ctx.managed_executions orelse return unavailable(ctx);
    const session_id = input.session_id.?;
    runtime.preemptWait(session_id);
    var signaled = executeAuthorizedTerminal(ctx, session_id, .{ .signal = .{
        .session_id = session_id,
        .signal = if (input.force) .kill else .terminate,
        .authority = null,
    } }) catch |err| return runtimeFailure(ctx, err);
    defer signaled.deinit(ctx.allocator);
    switch (signaled.result.view()) {
        .failure => return cloneTerminalFailure(ctx, signaled.result.view()),
        .success => |success| switch (success) {
            .signal => {},
            else => return runtimeFailure(ctx, error.InvalidTerminalResult),
        },
    }

    var stopped_status: ?command_contract.CommandStatus = null;
    var waited = executeAuthorizedTerminal(ctx, session_id, .{ .wait = .{
        .session_id = session_id,
        .return_when = .exit,
        .safety_ceiling_ms = 2_000,
        .authority = null,
    } }) catch |err| return runtimeFailure(ctx, err);
    defer waited.deinit(ctx.allocator);
    const wait_result = switch (waited.result.view()) {
        .failure => return cloneTerminalFailure(ctx, waited.result.view()),
        .success => |success| switch (success) {
            .wait => |value| value,
            else => return runtimeFailure(ctx, error.InvalidTerminalResult),
        },
    };
    stopped_status = statusFromOutcome(wait_result.outcome);
    var observed = terminal_managed_observer.observe(
        ttyObserverContext(ctx, runtime) orelse return unavailable(ctx),
        session_id,
        terminal_managed_observer.snapshotState(wait_result.session, wait_result.outcome),
        runtime.ttyCursorFor(session_id),
    ) catch |err| return runtimeFailure(ctx, err);
    defer observed.deinit(ctx.allocator);

    var closed = executeAuthorizedTerminal(ctx, session_id, .{ .close = .{
        .session_id = session_id,
        .policy = if (input.force) .force else .graceful,
        .authority = null,
    } }) catch |err| return runtimeFailure(ctx, err);
    defer closed.deinit(ctx.allocator);
    switch (closed.result.view()) {
        .failure => return cloneTerminalFailure(ctx, closed.result.view()),
        .success => |success| switch (success) {
            .close => {},
            else => return runtimeFailure(ctx, error.InvalidTerminalResult),
        },
    }
    var prepared = runtime.updateTty(ctx.allocator, .{
        .execution_id = session_id,
        .command = "",
        .state = .{ .stopped = stopped_status },
        .output = observed.output,
        .replay_output = observed.replay_output,
        .next_cursor = observed.next_cursor,
        .output_incomplete = observed.output_incomplete,
        .error_name = if (observed.timed_out) "TimeoutExpired" else null,
        .max_output_bytes = ctx.max_command_output_bytes,
        .published_running = true,
    }) catch |err| return runtimeFailure(ctx, err);
    defer prepared.deinit(ctx.allocator);
    return finishPrepared(ctx, runtime, &prepared, .stop);
}

fn ttyShell(
    alloc: Allocator,
    input: Input,
    configured_login_shell: ?[]const u8,
) !terminal_contracts.ShellSpec {
    if (input.shell) |shell| return .{ .executable = .{
        .path = shell.path,
        .clean_start = shell.clean_start,
    } };
    return shell_resolver.profileShell(
        alloc,
        configured_login_shell,
        input.profile orelse .user,
    );
}

fn requireShellAuthority(
    ctx: tool_dispatch.DispatchContext,
    command_ctx: command_admission.CommandContext,
) !void {
    const execution_authority = ctx.execution_authority orelse
        return error.CommandAuthorityContextMismatch;
    const command_authority = switch (execution_authority) {
        .run_command => |value| value,
        .ordinary, .file_mutation, .look_paths => return error.CommandAuthorityContextMismatch,
    };
    const shell_allowed = switch (command_authority) {
        .shell_allowed => |value| value,
        .direct_only => return error.CommandAdmissionChanged,
    };
    if (!shell_allowed.fingerprint.matches(command_ctx)) {
        return error.CommandAuthorityContextMismatch;
    }
}

fn executeTerminal(
    ctx: tool_dispatch.DispatchContext,
    request: terminal_contracts.ActionRequest,
) !ParsedTerminalExecution {
    return .{ .result = try terminal_action_executor.execute(.{
        .alloc = ctx.allocator,
        .lifecycle_allocator = ctx.lifecycle_allocator,
        .runtime = ctx.terminal_client orelse return error.TerminalUnavailable,
        .cancel_flag = ctx.cancel_flag,
    }, request) };
}

fn executeAuthorizedTerminal(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
    request: terminal_contracts.ActionRequest,
) !ParsedTerminalExecution {
    var authority = try reloadTerminalAuthority(ctx, session_id);
    defer authority.deinit();
    const authorized: terminal_contracts.ActionRequest = switch (request) {
        .read => |value| .{ .read = blk: {
            var owned = value;
            owned.authority = authority.view();
            break :blk owned;
        } },
        .write => |value| .{ .write = blk: {
            var owned = value;
            owned.authority = authority.view();
            break :blk owned;
        } },
        .wait => |value| .{ .wait = blk: {
            var owned = value;
            owned.authority = authority.view();
            break :blk owned;
        } },
        .signal => |value| .{ .signal = blk: {
            var owned = value;
            owned.authority = authority.view();
            break :blk owned;
        } },
        .close => |value| .{ .close = blk: {
            var owned = value;
            owned.authority = authority.view();
            break :blk owned;
        } },
        .screen => |value| .{ .screen = blk: {
            var owned = value;
            owned.authority = authority.view();
            break :blk owned;
        } },
        .start, .inspect, .list, .resize => return error.InvalidTerminalRequest,
    };
    return executeTerminal(ctx, authorized);
}

fn reloadTerminalAuthority(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
) !terminal_operation.OwnedAuthorityClaim {
    const owner = ctx.session_child_capability orelse return error.TerminalAuthorityUnavailable;
    const durable_session_id = ctx.terminal_owner_session_id orelse
        return error.TerminalAuthorityUnavailable;
    var profile_user_buffer: [64]u8 = undefined;
    const profile_user = terminal_identity.profileUser(&profile_user_buffer) orelse
        return error.TerminalAuthorityUnavailable;
    return terminal_store.reloadOwnerAuthorityClaim(ctx.allocator, owner, .{
        .terminal_session_id = session_id,
        .profile_user = profile_user,
        .durable_session_id = durable_session_id,
        .workspace_root = ctx.workspace_root,
        .transport_role = ctx.terminal_transport_role,
        .actor = .agent,
    });
}

fn cloneTerminalFailure(
    ctx: tool_dispatch.DispatchContext,
    result: terminal_contracts.Result,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const failure = switch (result) {
        .success => return runtimeFailure(ctx, error.InvalidTerminalResult),
        .failure => |value| value,
    };
    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer mem_utils.deinitWriter(&out);
    out.writer.print(
        "<tool_error tool=\"shell\" action=\"{s}\" code=\"{s}\"",
        .{ @tagName(failure.action), @tagName(failure.code) },
    ) catch return error.OutOfMemory;
    if (failure.session_id) |sid| {
        out.writer.writeAll(" session_id=\"") catch return error.OutOfMemory;
        writeXmlAttrValue(&out.writer, sid) catch return error.OutOfMemory;
        out.writer.writeByte('"') catch return error.OutOfMemory;
    }
    out.writer.print(" retryable=\"{s}\"/>", .{if (failure.retryable) "true" else "false"}) catch
        return error.OutOfMemory;
    return .{ .failure = try out.toOwnedSlice() };
}

fn statusFromOutcome(
    outcome: terminal_contracts.ReturnOutcome,
) ?command_contract.CommandStatus {
    return switch (outcome) {
        .exited => |code| .{ .exit_code = code },
        .signal => |signal| .{ .signal = signal },
        .started, .condition_met, .safety_ceiling, .cancelled => null,
    };
}

fn releaseTtyLease(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
) void {
    var released = executeAuthorizedTerminal(ctx, session_id, .{ .write = .{
        .session_id = session_id,
        .lease = .release,
        .authority = null,
    } }) catch |err| {
        telemetry.log(
            .warn,
            "shell",
            ctx.telemetry_ctx,
            "TTY write lease release failed session_id={s} err={s}",
            .{ session_id, @errorName(err) },
        );
        return;
    };
    released.deinit(ctx.allocator);
}

pub fn releaseAgentWriteLease(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
) !void {
    var released = try executeAuthorizedTerminal(ctx, session_id, .{ .write = .{
        .session_id = session_id,
        .lease = .release,
        .authority = null,
    } });
    defer released.deinit(ctx.allocator);
    switch (released.result.view()) {
        .success => |success| switch (success) {
            .write => {},
            else => return error.InvalidTerminalLeaseCleanupResult,
        },
        .failure => |failure| switch (failure.code) {
            .session_not_found, .lease_conflict => {},
            else => return error.TerminalLeaseCleanupFailed,
        },
    }
}

fn finalizeCompletedTty(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
    state: managed_execution.SnapshotState,
) !void {
    switch (state) {
        .completed => {},
        .running, .stopped, .lost => return,
    }
    var closed = try executeAuthorizedTerminal(ctx, session_id, .{ .close = .{
        .session_id = session_id,
        .policy = .graceful,
        .authority = null,
    } });
    defer closed.deinit(ctx.allocator);
    switch (closed.result.view()) {
        .failure => return error.TerminalCloseFailed,
        .success => |success| switch (success) {
            .close => {},
            else => return error.InvalidTerminalResult,
        },
    }
}

fn closeTtyBestEffort(
    ctx: tool_dispatch.DispatchContext,
    session_id: []const u8,
) void {
    var closed = executeAuthorizedTerminal(ctx, session_id, .{ .close = .{
        .session_id = session_id,
        .policy = .force,
        .authority = null,
    } }) catch |err| {
        telemetry.log(
            .warn,
            "shell",
            ctx.telemetry_ctx,
            "unpublished TTY cleanup failed session_id={s} err={s}",
            .{ session_id, @errorName(err) },
        );
        return;
    };
    closed.deinit(ctx.allocator);
}

fn formatSnapshotWithPromotion(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    prepared: *managed_execution.PreparedSnapshot,
    accepted_bytes: ?u32,
    chosen: ?*ChosenOutput,
    inline_truncated: *bool,
) ![]u8 {
    var body = try formatSnapshotBounded(
        ctx.allocator,
        prepared.snapshot,
        accepted_bytes,
        ctx.max_tool_result_bytes,
        chosen,
        inline_truncated,
        null,
    );
    if ((inline_truncated.* or prepared.snapshot.output_truncated) and
        prepared.snapshot.output_file != null and
        command_replay_store.extractShortOrdinal(prepared.snapshot.output_file.?) == null)
    {
        runtime.promoteShortHandle(
            ctx.allocator,
            ctx.session_child_capability,
            &prepared.snapshot,
        ) catch {};
        if (prepared.snapshot.output_file) |promoted| {
            if (command_replay_store.extractShortOrdinal(promoted) != null) {
                mem_utils.free(ctx.allocator, body);
                body = try formatSnapshotBounded(
                    ctx.allocator,
                    prepared.snapshot,
                    accepted_bytes,
                    ctx.max_tool_result_bytes,
                    chosen,
                    inline_truncated,
                    command_replay_store.displayReplayHandle(promoted),
                );
            }
        }
    }
    return body;
}

fn finishPreparedWithAccepted(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    prepared: *managed_execution.PreparedSnapshot,
    accepted_bytes: u32,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    var chosen: ChosenOutput = .{};
    defer chosen.deinit(ctx.allocator);
    var inline_truncated: bool = false;
    const body = formatSnapshotWithPromotion(
        ctx,
        runtime,
        prepared,
        accepted_bytes,
        if (ctx.structured_result) &chosen else null,
        &inline_truncated,
    ) catch |err| {
        runtime.cancelDelivery(
            prepared.snapshot.execution_id,
            prepared.reservation_id,
        ) catch {};
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return runtimeFailure(ctx, err);
    };
    errdefer mem_utils.free(ctx.allocator, body);
    publishSnapshotMetadata(ctx, prepared.snapshot, chosen, inline_truncated) catch |err| {
        runtime.cancelDelivery(
            prepared.snapshot.execution_id,
            prepared.reservation_id,
        ) catch {};
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return runtimeFailure(ctx, err);
    };
    handoffPreparedDelivery(ctx, runtime, prepared.reservation_id) catch
        return runtimeFailure(ctx, error.ResultCommitFailed);
    return .{ .success = body };
}

fn ensureOwnedTtyIndexed(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    session_id: []const u8,
) !void {
    if (runtime.stateFor(session_id) != null) return;
    const observer = ttyObserverContext(ctx, runtime) orelse return;
    try terminal_managed_observer.syncOwned(observer);
}

fn refreshTtyExecution(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    session_id: []const u8,
    command: []const u8,
) !void {
    return terminal_managed_observer.refresh(
        ttyObserverContext(ctx, runtime) orelse
            return error.TerminalAuthorityUnavailable,
        session_id,
        command,
    );
}

fn ttyObserverContext(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
) ?terminal_managed_observer.Context {
    return .{
        .alloc = ctx.allocator,
        .lifecycle_allocator = ctx.lifecycle_allocator,
        .terminal_client = ctx.terminal_client orelse return null,
        .managed_runtime = runtime,
        .owner = ctx.session_child_capability orelse return null,
        .durable_session_id = ctx.terminal_owner_session_id orelse return null,
        .workspace_root = ctx.workspace_root,
        .transport_role = ctx.terminal_transport_role,
        .max_output_bytes = ctx.max_command_output_bytes,
        .cancel_flag = ctx.cancel_flag,
    };
}

fn finishTerminalTtyStop(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    session_id: []const u8,
    state: managed_execution.SnapshotState,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    finalizeCompletedTty(ctx, session_id, state) catch |err|
        return runtimeFailure(ctx, err);
    var prepared = runtime.updateTty(ctx.allocator, .{
        .execution_id = session_id,
        .command = "",
        .state = state,
        .max_output_bytes = ctx.max_command_output_bytes,
        .published_running = true,
    }) catch |err| return runtimeFailure(ctx, err);
    defer prepared.deinit(ctx.allocator);
    return finishPrepared(ctx, runtime, &prepared, .stop);
}

fn finishPrepared(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    prepared: *managed_execution.PreparedSnapshot,
    action: enum { command, stop },
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    var chosen: ChosenOutput = .{};
    defer chosen.deinit(ctx.allocator);
    var inline_truncated: bool = false;
    const body = formatSnapshotWithPromotion(
        ctx,
        runtime,
        prepared,
        null,
        if (ctx.structured_result) &chosen else null,
        &inline_truncated,
    ) catch |err| {
        runtime.cancelDelivery(
            prepared.snapshot.execution_id,
            prepared.reservation_id,
        ) catch {};
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "shell result is unavailable") };
    };
    errdefer mem_utils.free(ctx.allocator, body);
    publishSnapshotMetadata(ctx, prepared.snapshot, chosen, inline_truncated) catch |err| {
        runtime.cancelDelivery(
            prepared.snapshot.execution_id,
            prepared.reservation_id,
        ) catch {};
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return runtimeFailure(ctx, err);
    };
    handoffPreparedDelivery(ctx, runtime, prepared.reservation_id) catch |err| {
        telemetry.log(.err, "shell", ctx.telemetry_ctx, "shell result commit failed err={s}", .{@errorName(err)});
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "shell result commit failed") };
    };
    const failed = switch (action) {
        .command => snapshotFailed(prepared.snapshot),
        .stop => stop_result_failed(prepared.snapshot.state),
    };
    return if (failed)
        .{ .failure = body }
    else
        .{ .success = body };
}

fn publishSnapshotMetadata(
    ctx: tool_dispatch.DispatchContext,
    snapshot: managed_execution.Snapshot,
    chosen: ChosenOutput,
    inline_truncated: bool,
) !void {
    if (ctx.command_result_json_sink == null and
        ctx.tool_result_memory_sink == null) return;
    const code_result = if (ctx.structured_result and ctx.tool_result_memory_sink != null)
        try shellCodeResult(ctx.allocator, snapshot, chosen)
    else
        null;
    errdefer if (code_result) |value| mem_utils.free(ctx.allocator, value);
    const status: ?command_contract.CommandStatus = switch (snapshot.state) {
        .completed => |value| value,
        .stopped => |value| value,
        .lost => .indeterminate,
        .running => {
            if (code_result) |value| {
                tool_dispatch.reportToolResultMemory(ctx, .{ .code_result = value });
            }
            return;
        },
    };
    const projection: command_contract.StatusProjection = if (status) |value|
        command_contract.projectStatus(value)
    else
        .{
            .exit_code = null,
            .signal = null,
            .termination_indeterminate = false,
        };
    const timed_out = if (snapshot.error_name) |name|
        std.mem.eql(u8, name, "TimeoutExpired")
    else
        false;
    const effective_truncated = snapshot.output_truncated or inline_truncated;
    var memory = types.ToolResultMemory{
        .output_bytes = snapshot.stdout_bytes +| snapshot.stderr_bytes,
        .stored_output_bytes = snapshot.stdout_bytes +| snapshot.stderr_bytes,
        .truncated = effective_truncated,
        .terminal_action_presentation = if (snapshot.cancelled and snapshot.state == .completed) .{ .returned = .cancelled } else null,
        .code_result = code_result,
    };
    if (ctx.tool_result_memory_sink != null) {
        if (snapshot.output_file) |handle| {
            memory.command_output_replay = .{ .available = .{
                .handle = try mem_utils.dupe(ctx.allocator, handle),
                .framed_bytes = snapshot.output_framed_bytes,
            } };
        }
    }
    errdefer if (memory.command_output_replay) |replay| switch (replay) {
        .available => |descriptor| mem_utils.free(ctx.allocator, @constCast(descriptor.handle)),
        .unavailable => {},
    };
    const completed = switch (snapshot.state) {
        .completed => true,
        .running, .stopped, .lost => false,
    };
    if (timed_out) {
        memory.command_process_presentation = .timed_out;
    } else if (completed) {
        if (projection.signal) |signal| {
            memory.command_process_presentation = .{ .signal = signal };
        } else if (projection.exit_code) |exit_code| {
            memory.command_process_presentation = .{ .exit_code = exit_code };
        }
    }
    if (ctx.command_result_json_sink != null) {
        const command_result = command_contract.CommandResult{
            .command = snapshot.command,
            .cwd = snapshot.cwd,
            .exit_code = projection.exit_code,
            .signal = projection.signal,
            .timed_out = timed_out,
            .termination_indeterminate = projection.termination_indeterminate,
            .output_incomplete = snapshot.output_incomplete,
            .duration_ms = snapshot.duration_ms,
            .stdout_bytes = snapshot.stdout_bytes,
            .stderr_bytes = snapshot.stderr_bytes,
            .truncated = effective_truncated,
            .output_file = snapshot.output_file,
        };
        const command_result_json = try command_result.toJson(ctx.allocator);
        tool_dispatch.reportCommandResultJson(ctx, command_result_json);
    }
    if (ctx.tool_result_memory_sink != null) {
        tool_dispatch.reportToolResultMemory(ctx, memory);
    }
}

const CodeResult = struct {
    state: []const u8,
    exit_code: ?i64,
    signal: ?u32,
    stdout: []const u8,
    stderr: []const u8,
    duration_ms: ?u64,
    truncated: bool,
    timed_out: bool,
    handle: ?[]const u8,
    session_id: ?[]const u8,
};

pub const code_result_shape = code_result_schema.describe(CodeResult, .{}) ++
    " (combined output in stdout; check state, exit_code and timed_out)";

/// Code-mode result from the typed snapshot. The managed runtime retains one
/// merged, chronologically interleaved output buffer (stdout and stderr are
/// only counted separately), so the bounded merged text goes in "stdout" and
/// "stderr" is always "". The text is the same bounded output_delta the model
/// body carries.
fn shellCodeResult(
    alloc: Allocator,
    snapshot: managed_execution.Snapshot,
    chosen: ChosenOutput,
) ![]u8 {
    const status: ?command_contract.CommandStatus = switch (snapshot.state) {
        .completed => |value| value,
        .stopped => |value| value,
        .lost => .indeterminate,
        .running => null,
    };
    const projection: command_contract.StatusProjection = if (status) |value|
        command_contract.projectStatus(value)
    else
        .{ .exit_code = null, .signal = null, .termination_indeterminate = false };
    const timed_out = if (snapshot.error_name) |name|
        std.mem.eql(u8, name, "TimeoutExpired")
    else
        false;
    return std.json.Stringify.valueAlloc(alloc, CodeResult{
        .state = snapshotStateName(snapshot.state),
        .exit_code = projection.exit_code,
        .signal = projection.signal,
        .stdout = chosen.text orelse "",
        .stderr = "",
        .duration_ms = snapshot.duration_ms,
        .truncated = chosen.truncated,
        .timed_out = timed_out,
        .handle = snapshot.output_file,
        .session_id = if (snapshot.retained) snapshot.execution_id else null,
    }, .{});
}

fn handoffPreparedDelivery(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
    reservation_id: u64,
) !void {
    if (ctx.result_commit_sink == null) {
        return runtime.commitReservation(reservation_id);
    }
    tool_dispatch.reportResultCommit(ctx, result_commit.Token{
        .context = runtime,
        .identity = reservation_id,
        .commit_fn = commitManagedDelivery,
        .cancel_fn = cancelManagedDelivery,
    });
}

fn commitManagedDelivery(raw: *anyopaque, reservation_id: u64) !void {
    const runtime: *managed_execution.Runtime = @ptrCast(@alignCast(raw));
    return runtime.commitReservation(reservation_id);
}

fn cancelManagedDelivery(raw: *anyopaque, reservation_id: u64) void {
    const runtime: *managed_execution.Runtime = @ptrCast(@alignCast(raw));
    runtime.cancelReservation(reservation_id) catch |err| {
        telemetry.log(
            .err,
            "shell",
            .{},
            "managed delivery cancellation failed reservation={d} err={s}",
            .{ reservation_id, @errorName(err) },
        );
    };
}

/// Bounded output_delta the formatter placed in the model-visible body,
/// captured only for code-mode callers so code_result mirrors the model view.
const ChosenOutput = struct {
    text: ?[]u8 = null,
    truncated: bool = false,

    fn set(self: *ChosenOutput, alloc: Allocator, text: []const u8, truncated: bool) !void {
        const owned = try mem_utils.dupe(alloc, text);
        if (self.text) |old| mem_utils.free(alloc, old);
        self.text = owned;
        self.truncated = truncated;
    }

    fn deinit(self: *ChosenOutput, alloc: Allocator) void {
        if (self.text) |value| mem_utils.free(alloc, value);
        self.* = .{};
    }
};

fn stripAnsiAndCrLine(out: *std.ArrayList(u8), alloc: Allocator, raw_line: []const u8) !void {
    // If line has carriage-return progress overwrites, keep the final non-empty segment.
    var seg: []const u8 = raw_line;
    if (std.mem.indexOfScalar(u8, raw_line, '\r') != null) {
        var chosen: []const u8 = "";
        var it = std.mem.splitScalar(u8, raw_line, '\r');
        while (it.next()) |part| {
            if (std.mem.trim(u8, part, " \t").len > 0) chosen = part;
        }
        seg = chosen;
    }
    var i: usize = 0;
    while (i < seg.len) {
        if (seg[i] == 0x1b and i + 1 < seg.len and seg[i + 1] == '[') {
            i += 2;
            while (i < seg.len and !(seg[i] >= 0x40 and seg[i] <= 0x7e)) : (i += 1) {}
            if (i < seg.len) i += 1;
            continue;
        }
        try out.append(alloc, seg[i]);
        i += 1;
    }
}

fn cleanShellOutput(alloc: Allocator, raw: []const u8) ![]u8 {
    if (raw.len == 0) return try mem_utils.dupe(alloc, "");
    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |l| mem_utils.free(alloc, l);
        lines.deinit(alloc);
    }
    var line_it = std.mem.splitScalar(u8, raw, '\n');
    while (line_it.next()) |raw_line| {
        var cleaned: std.ArrayList(u8) = .empty;
        errdefer cleaned.deinit(alloc);
        try stripAnsiAndCrLine(&cleaned, alloc, raw_line);
        try lines.append(alloc, try cleaned.toOwnedSlice(alloc));
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    var i: usize = 0;
    var blank_run: usize = 0;
    var wrote_any = false;
    while (i < lines.items.len) {
        const cur = lines.items[i];
        if (std.mem.trim(u8, cur, " \t").len == 0) {
            blank_run += 1;
            if (blank_run <= 1 and wrote_any) {
                try out.writer.writeByte('\n');
            }
            i += 1;
            continue;
        }
        blank_run = 0;

        // Lossless run-length compression: collapse ONLY exact byte-identical consecutive lines.
        var j: usize = i + 1;
        while (j < lines.items.len and std.mem.eql(u8, cur, lines.items[j])) : (j += 1) {}
        const run_len = j - i;
        if (run_len >= 5) {
            if (wrote_any) try out.writer.writeByte('\n');
            try out.writer.writeAll(cur);
            try out.writer.print("\n... ({d} identical lines omitted) ...", .{run_len - 1});
            wrote_any = true;
        } else {
            for (lines.items[i..j]) |l| {
                if (wrote_any) try out.writer.writeByte('\n');
                try out.writer.writeAll(l);
                wrote_any = true;
            }
        }
        i = j;
    }
    return try out.toOwnedSlice();
}

fn writeHeadTailLineBounded(
    writer: *std.Io.Writer,
    text: []const u8,
    budget: usize,
    failed: bool,
) !void {
    if (text.len <= budget) {
        try writer.writeAll(text);
        return;
    }
    var marker_buf: [128]u8 = undefined;
    const max_marker = std.fmt.bufPrint(
        &marker_buf,
        "\n<truncated omitted_bytes=\"{d}\"/>\n",
        .{text.len},
    ) catch unreachable;

    if (budget <= max_marker.len + 16) {
        try text_utils.writeHeadTailBounded(writer, text, budget, max_marker, .up);
        return;
    }
    const avail = budget - max_marker.len;
    // Non-zero/failed commands use 25% head / 75% tail to preserve tracebacks
    // and assertions in the recency window (40L ablation G3 winner).
    const head_target = if (failed) avail / 4 else avail / 2;
    const tail_target = avail - head_target;

    var head_end = text_utils.utf8BackwardBoundary(text, @min(head_target, text.len));
    if (std.mem.lastIndexOfScalar(u8, text[0..head_end], '\n')) |nl| {
        if (nl > head_end / 2) head_end = nl;
    }
    var tail_start = if (text.len > tail_target) text.len - tail_target else head_end;
    if (tail_start < head_end) tail_start = head_end;
    tail_start = text_utils.utf8ForwardBoundary(text, tail_start);
    if (std.mem.indexOfScalarPos(u8, text, tail_start, '\n')) |nl| {
        if (nl + 1 < text.len and (nl - tail_start) < (text.len - tail_start) / 2) {
            tail_start = nl + 1;
        }
    }
    if (tail_start < head_end) tail_start = head_end;
    const omitted = tail_start - head_end;
    try writer.writeAll(text[0..head_end]);
    try writer.print("\n<truncated omitted_bytes=\"{d}\"/>\n", .{omitted});
    try writer.writeAll(text[tail_start..]);
}

fn formatSnapshotBounded(
    alloc: Allocator,
    snapshot: managed_execution.Snapshot,
    accepted_bytes: ?u32,
    max_bytes: usize,
    chosen: ?*ChosenOutput,
    inline_truncated: ?*bool,
    display_handle: ?[]const u8,
) ![]u8 {
    const failed = snapshotFailed(snapshot);
    const inline_cap = if (failed) max_inline_failed_shell_bytes else max_inline_shell_bytes;
    const inline_max_bytes = @min(max_bytes, inline_cap);
    const cleaned_delta = try cleanShellOutput(alloc, snapshot.output_delta);
    defer mem_utils.free(alloc, cleaned_delta);

    if (try formatModelSafeSnapshotRaw(
        alloc,
        snapshot,
        accepted_bytes,
        cleaned_delta,
        snapshot.output_truncated,
        inline_max_bytes,
        chosen,
        display_handle,
    )) |full| {
        if (full.len <= inline_max_bytes) {
            if (inline_truncated) |flag| flag.* = false;
            return full;
        }
        mem_utils.free(alloc, full);
    }
    if (inline_truncated) |flag| flag.* = true;

    var minimum: usize = 0;
    var maximum: usize = @min(cleaned_delta.len, inline_max_bytes);
    var best: ?[]u8 = null;
    errdefer if (best) |value| mem_utils.free(alloc, value);
    var candidate_chosen: ChosenOutput = .{};
    defer candidate_chosen.deinit(alloc);
    while (minimum <= maximum) {
        const content_budget = minimum + (maximum - minimum) / 2;
        var projected_writer: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&projected_writer);
        try writeHeadTailLineBounded(
            &projected_writer.writer,
            cleaned_delta,
            content_budget,
            failed,
        );
        const projected = try projected_writer.toOwnedSlice();
        defer mem_utils.free(alloc, projected);
        const candidate = (try formatModelSafeSnapshotRaw(
            alloc,
            snapshot,
            accepted_bytes,
            projected,
            true,
            inline_max_bytes,
            if (chosen != null) &candidate_chosen else null,
            display_handle,
        )) orelse {
            if (content_budget == 0) break;
            maximum = content_budget - 1;
            continue;
        };
        if (candidate.len <= inline_max_bytes) {
            if (best) |value| mem_utils.free(alloc, value);
            best = candidate;
            if (chosen) |out| {
                out.deinit(alloc);
                out.* = candidate_chosen;
                candidate_chosen = .{};
            }
            minimum = content_budget + 1;
        } else {
            mem_utils.free(alloc, candidate);
            if (content_budget == 0) break;
            maximum = content_budget - 1;
        }
    }
    if (best) |value| return value;
    if (chosen) |out| try out.set(alloc, "", true);
    return formatSnapshotRaw(
        alloc,
        snapshot,
        accepted_bytes,
        "",
        true,
        display_handle,
    );
}

fn formatModelSafeSnapshotRaw(
    alloc: Allocator,
    snapshot: managed_execution.Snapshot,
    accepted_bytes: ?u32,
    output_delta: []const u8,
    output_truncated: bool,
    max_encoded_bytes: usize,
    chosen: ?*ChosenOutput,
    display_handle: ?[]const u8,
) !?[]u8 {
    if (text_utils.isModelSafeText(output_delta)) {
        if (chosen) |out| try out.set(alloc, output_delta, output_truncated);
        return try formatSnapshotRaw(
            alloc,
            snapshot,
            accepted_bytes,
            output_delta,
            output_truncated,
            display_handle,
        );
    }
    var encoded = try text_utils.encodeTerminalSafe(
        alloc,
        output_delta,
        max_encoded_bytes,
    );
    defer encoded.deinit(alloc);
    if (encoded.truncated) return null;
    if (chosen) |out| try out.set(alloc, encoded.bytes, output_truncated);
    return try formatSnapshotRaw(
        alloc,
        snapshot,
        accepted_bytes,
        encoded.bytes,
        output_truncated,
        display_handle,
    );
}

fn writeXmlAttrEscapedPreview(writer: *std.Io.Writer, raw: []const u8, max_bytes: usize) !void {
    const first_nl = std.mem.indexOfScalar(u8, raw, '\n') orelse raw.len;
    const trimmed = std.mem.trim(u8, raw[0..first_nl], " \t\r");
    const clipped = text_utils.utf8PrefixByBytes(trimmed, max_bytes);
    try writeXmlAttrValue(writer, clipped);
    if (clipped.len < trimmed.len or first_nl < raw.len) {
        try writer.writeAll("...");
    }
}

/// Folds C0/DEL and multiline whitespace into single ASCII spaces, caps at 96
/// UTF-8 bytes on a whole-codepoint boundary + plain `"..."` (ZERO brackets!),
/// and XML-escapes for `cmd="..."`.
fn writeSanitizedCmdAttr(alloc: Allocator, writer: *std.Io.Writer, raw_cmd: []const u8) !void {
    const normalized = if (std.unicode.utf8ValidateSlice(raw_cmd))
        null
    else
        try text_utils.replaceInvalidUtf8(alloc, raw_cmd);
    defer if (normalized) |buf| alloc.free(buf);
    const src = normalized orelse raw_cmd;

    const max_cmd_bytes: usize = 96;
    var collapsed: [max_cmd_bytes]u8 = undefined;
    var out_len: usize = 0;
    var in_space = true;
    var was_truncated = false;
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        const is_ws = ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
        if (is_ws) {
            if (!in_space) {
                if (out_len < max_cmd_bytes) {
                    collapsed[out_len] = ' ';
                    out_len += 1;
                }
                in_space = true;
            }
            i += 1;
            continue;
        }
        if (ch < 0x20 or ch == 0x7f) {
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(ch) catch 1;
        const actual_len = @min(seq_len, src.len - i);
        in_space = false;
        if (out_len + actual_len <= max_cmd_bytes) {
            @memcpy(collapsed[out_len .. out_len + actual_len], src[i .. i + actual_len]);
            out_len += actual_len;
            i += actual_len;
        } else {
            was_truncated = true;
            break;
        }
    }
    while (out_len > 0 and collapsed[out_len - 1] == ' ') : (out_len -= 1) {}
    if (out_len == 0) return;
    try writer.writeAll(" cmd=\"");
    try writeXmlAttrValue(writer, collapsed[0..out_len]);
    if (was_truncated) try writer.writeAll("...");
    try writer.writeByte('"');
}

fn formatSnapshotRaw(
    alloc: Allocator,
    snapshot: managed_execution.Snapshot,
    accepted_bytes: ?u32,
    output_delta: []const u8,
    output_truncated: bool,
    display_handle: ?[]const u8,
) ![]u8 {
    const status = switch (snapshot.state) {
        .completed => |value| value,
        .stopped => |value| value,
        .lost => .indeterminate,
        .running => null,
    };
    const projection: command_contract.StatusProjection = if (status) |value|
        command_contract.projectStatus(value)
    else
        .{
            .exit_code = null,
            .signal = null,
            .termination_indeterminate = false,
        };
    const failed = snapshotFailed(snapshot);
    const timed_out = if (snapshot.error_name) |name|
        std.mem.eql(u8, name, "TimeoutExpired")
    else
        false;
    const retry_guidance: ?[]const u8 = if (snapshot.output_incomplete)
        "Command output is incomplete. Inspect external state and available output before retrying; do not blindly rerun a command that may have changed state."
    else switch (snapshot.state) {
        .lost => "Execution status is indeterminate. Inspect external state before retrying; do not blindly rerun a command that may have changed state.",
        .completed, .running, .stopped => null,
    };
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("<shell");
    if (failed) {
        try out.writer.writeAll(" status=\"failed\"");
    }
    if (snapshot.state != .completed) {
        try out.writer.print(" state=\"{s}\"", .{snapshotStateName(snapshot.state)});
    }
    if (projection.exit_code) |code| {
        try out.writer.print(" exit_code=\"{d}\"", .{code});
    }
    if (projection.signal) |sig| {
        try out.writer.print(" signal=\"{d}\"", .{sig});
    }
    if (snapshot.retained) {
        try out.writer.writeAll(" session_id=\"");
        try writeXmlAttrValue(&out.writer, snapshot.execution_id);
        try out.writer.writeByte('"');
    }
    if (accepted_bytes) |ab| {
        try out.writer.print(" accepted_bytes=\"{d}\"", .{ab});
    }
    if (projection.termination_indeterminate) {
        try out.writer.writeAll(" termination_indeterminate=\"true\"");
    }
    if (snapshot.output_incomplete) {
        try out.writer.writeAll(" output_incomplete=\"true\"");
    }
    if (snapshot.duration_ms) |dur_ms| {
        if (snapshot.state == .running) {
            try out.writer.print(" elapsed_ms=\"{d}\"", .{dur_ms});
            if (snapshot.timeout_ms) |t_ms| {
                const rem = t_ms -| dur_ms;
                try out.writer.print(" remaining_timeout_ms=\"{d}\"", .{rem});
            }
        } else if (dur_ms >= 30_000 or timed_out) {
            try out.writer.print(" duration_ms=\"{d}\"", .{dur_ms});
        }
    }
    if (!failed and snapshot.state == .completed and snapshot.stderr_bytes > 0) {
        try out.writer.print(" stderr_bytes=\"{d}\"", .{snapshot.stderr_bytes});
    }
    if (output_truncated) {
        try out.writer.writeAll(" truncated=\"true\"");
        const projected_handle = display_handle orelse if (snapshot.output_file) |h|
            command_replay_store.displayReplayHandle(h)
        else
            null;
        if (projected_handle) |handle| {
            try out.writer.writeAll(" id=\"");
            try writeXmlAttrValue(&out.writer, handle);
            try out.writer.writeByte('"');
        }
    }
    if (snapshot.error_name) |err_name| {
        try out.writer.writeAll(" error=\"");
        try writeXmlAttrValue(&out.writer, err_name);
        try out.writer.writeByte('"');
    }
    if (!output_truncated and retry_guidance == null and output_delta.len == 0) {
        try writeSanitizedCmdAttr(alloc, &out.writer, snapshot.command);
        if (snapshot.stdout_bytes > 0) {
            try out.writer.print(" stdout_bytes=\"{d}\"", .{snapshot.stdout_bytes});
        }
        try out.writer.writeAll(">\n");
        const total_bytes = snapshot.stdout_bytes +| snapshot.stderr_bytes;
        const empty_body = if (total_bytes == 0)
            (if (snapshot.state == .running) "(running, no output yet)" else "(no output)")
        else
            (if (snapshot.retained) "(no new output)" else "(no printable output)");
        try out.writer.print("{s}\n</shell>", .{empty_body});
        return try out.toOwnedSlice();
    }
    try out.writer.writeAll(">\n");
    if (retry_guidance) |guide| {
        try out.writer.print("[note] {s}\n", .{guide});
    }
    if (output_delta.len > 0) {
        try out.writer.writeAll(output_delta);
        if (output_delta[output_delta.len - 1] != '\n') {
            try out.writer.writeByte('\n');
        }
    } else if (output_truncated) {
        try out.writer.writeAll("(output truncated; inspect with read_tool_result)\n");
    }
    try out.writer.writeAll("</shell>");
    return try out.toOwnedSlice();
}

fn snapshotStateName(state: managed_execution.SnapshotState) []const u8 {
    return switch (state) {
        .running => "running",
        .completed => "completed",
        .stopped => "stopped",
        .lost => "lost",
    };
}

fn snapshotFailed(snapshot: managed_execution.Snapshot) bool {
    if (snapshot.cancelled or snapshot.output_incomplete) return true;
    return switch (snapshot.state) {
        .running => false,
        .completed => |status| switch (status) {
            .exit_code => |code| code != 0,
            .signal, .indeterminate => true,
            .finished => false,
        },
        .stopped, .lost => true,
    };
}

fn stop_result_failed(state: managed_execution.SnapshotState) bool {
    return switch (state) {
        .lost => true,
        .stopped => |status| if (status) |value| switch (value) {
            .indeterminate => true,
            .exit_code, .signal, .finished => false,
        } else false,
        .running, .completed => false,
    };
}

fn runtimeFailure(
    ctx: tool_dispatch.DispatchContext,
    err: anyerror,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.ExecutionCapacityExceeded) {
        if (ctx.managed_executions) |runtime| return capacityFailure(ctx, runtime);
    }
    if (err == error.ExecutionOutputExpired) {
        return .{ .failure = try ctx.allocator.dupe(u8, output_expired_failure) };
    }
    return .{ .failure = try std.fmt.allocPrint(
        ctx.allocator,
        "<tool_error tool=\"shell\" code=\"{s}\" retryable=\"false\"/>",
        .{@errorName(err)},
    ) };
}

const max_listed_running_executions: usize = 10;

const output_expired_failure = std.fmt.comptimePrint(
    "<tool_error tool=\"shell\" code=\"ExecutionOutputExpired\" retryable=\"false\">\n" ++
        "This command finished, but its output was never read and was discarded " ++
        "because more than {d} finished results were left unread. Its output is no longer available. " ++
        "Run the command again only if its output is still needed and rerunning it is safe.\n" ++
        "</tool_error>",
    .{managed_contract.max_unread_results},
);

/// Names what holds the live capacity so the model can free a slot instead
/// of retrying the same call. Finished commands never hold a slot, so every
/// listed execution is still running.
fn capacityFailure(
    ctx: tool_dispatch.DispatchContext,
    runtime: *managed_execution.Runtime,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    var summary = try runtime.runningSummary(ctx.allocator, max_listed_running_executions);
    defer summary.deinit(ctx.allocator);
    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer mem_utils.deinitWriter(&out);
    out.writer.print(
        "<tool_error tool=\"shell\" code=\"ExecutionCapacityExceeded\" retryable=\"false\" running_count=\"{d}\" capacity=\"{d}\" running_not_listed=\"{d}\">\n" ++
            "All {d} shell execution slots are held by commands that are still running, so no new command can start. " ++
            "Retrying unchanged fails again. Free a slot first: wait on a running command with " ++
            "shell_wait {{\"session_id\":\"<id>\"}} until it finishes, or end one that is no longer " ++
            "needed with shell_wait {{\"session_id\":\"<id>\",\"stop\":true}}. Finished commands never hold a slot.\n",
        .{
            summary.running_count,
            managed_contract.max_live_entries,
            summary.running_count - summary.items.len,
            managed_contract.max_live_entries,
        },
    ) catch return error.OutOfMemory;
    for (summary.items) |item| {
        out.writer.print("running session_id=\"{s}\" cmd=\"", .{item.execution_id}) catch return error.OutOfMemory;
        writeXmlAttrEscapedPreview(&out.writer, item.command, managed_execution.Runtime.max_running_command_bytes) catch return error.OutOfMemory;
        out.writer.writeAll("\"\n") catch return error.OutOfMemory;
    }
    out.writer.writeAll("</tool_error>") catch return error.OutOfMemory;
    return .{ .failure = try out.toOwnedSlice() };
}

fn unavailable(
    ctx: tool_dispatch.DispatchContext,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return .{ .failure = try ctx.allocator.dupe(
        u8,
        if (ctx.structured_result)
            "{\"error\":{\"tool\":\"shell\",\"code\":\"unavailable\",\"retryable\":false}}"
        else
            "<tool_error tool=\"shell\" code=\"unavailable\" retryable=\"false\"/>",
    ) };
}

fn resolveCwd(
    arena: Allocator,
    ctx: tool_dispatch.DispatchContext,
    requested: ?[]const u8,
) ![]const u8 {
    const scope = ctx.access_scope orelse
        workspace_access.AccessScope.primaryOnly(ctx.workspace_root);
    const value = requested orelse return mem_utils.dupe(arena, scope.primary_directory);
    if (std.mem.eql(u8, value, ".")) {
        return mem_utils.dupe(arena, scope.primary_directory);
    }
    return pathing.resolveWorkspaceOrExternalPath(
        arena,
        scope.primary_directory,
        value,
    );
}

fn commandEnvironment(
    alloc: Allocator,
    ctx: tool_dispatch.DispatchContext,
    profile: ?command_environment.Profile,
) !command_environment.Environment {
    if (ctx.captured_command_host == .workspace_clean) {
        if (profile != null) return error.InvalidWorkspaceInput;
        return .workspace_clean;
    }
    var login_shell_buffer: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&login_shell_buffer);
    return shell_resolver.environment(alloc, configured, profile);
}

pub fn isCapturedCommand(erased: tool_dispatch.ToolInput) bool {
    const input = erased.as(OwnedInput).value;
    return input.action == .run and !input.tty;
}

pub fn isProcessLocal(erased: tool_dispatch.ToolInput) bool {
    const input = erased.as(OwnedInput).value;
    return switch (input.action) {
        .run => !input.tty,
        .interact => input.chars == null or input.chars.?.len == 0,
        .stop => true,
    };
}

pub fn readsOnly(erased: tool_dispatch.ToolInput) bool {
    const input = erased.as(OwnedInput).value;
    return switch (input.action) {
        .interact => input.chars == null or input.chars.?.len == 0,
        .run, .stop => false,
    };
}

pub fn waitReadsOnly(erased: tool_dispatch.ToolInput) bool {
    const input = erased.as(OwnedInput).value;
    return input.action == .interact and (input.chars == null or input.chars.?.len == 0);
}

pub fn presentation(args: std.json.ObjectMap) ?tool_dispatch.CallPresentation {
    const action: Action = if (tool_args.optionalStringArg(args, "action")) |raw_action|
        std.meta.stringToEnum(Action, raw_action) orelse return null
    else if (args.get("command") != null)
        .run
    else if (args.get("session_id") != null) blk: {
        const stop_flag = if (args.get("stop")) |v| (v == .bool and v.bool) else false;
        const force_flag = if (args.get("force")) |v| (v == .bool and v.bool) else false;
        break :blk if (stop_flag or force_flag) Action.stop else Action.interact;
    } else return null;
    return switch (action) {
        .run => .{
            .activity_kind = .command,
            .action_label = "Running",
            .completed_action_label = "Ran",
            .label_arg_kind = .command,
            .label_arg_default = "command",
        },
        .interact => if (tool_args.optionalStringArg(args, "chars")) |chars|
            if (chars.len == 0)
                sessionPresentation("Waiting for", "Observed")
            else
                sessionPresentation("Sending input to", "Sent input to")
        else
            sessionPresentation("Waiting for", "Observed"),
        .stop => sessionPresentation("Stopping", "Stopped"),
    };
}

pub fn waitPresentation(args: std.json.ObjectMap) ?tool_dispatch.CallPresentation {
    const stop_flag = if (args.get("stop")) |v| (v == .bool and v.bool) else false;
    return if (stop_flag)
        sessionPresentation("Stopping", "Stopped")
    else
        sessionPresentation("Waiting for", "Observed");
}

fn sessionPresentation(
    action_label: []const u8,
    completed_action_label: []const u8,
) tool_dispatch.CallPresentation {
    return .{
        .activity_kind = .command,
        .action_label = action_label,
        .completed_action_label = completed_action_label,
        .label_arg_kind = .session_id,
        .label_arg_default = "shell execution",
    };
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

pub fn waitIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

test "shell decodes flat and wrapped run arguments identically" {
    const alloc = std.testing.allocator;
    const body = "{\"action\":\"run\",\"command\":\"printf ok\",\"cwd\":null,\"timeout_ms\":5000}";
    const flat = "{\"command\":\"printf ok\",\"cwd\":null,\"timeout_ms\":5000}";
    for ([_][]const u8{ flat, body, "{\"request\":" ++ body ++ "}" }) |args| {
        switch (try decode(.{ .allocator = alloc }, args)) {
            .input => |input| {
                defer input.deinit(alloc);
                try std.testing.expectEqualDeep(Input{
                    .action = .run,
                    .command = "printf ok",
                    .timeout_ms = 5000,
                    .yield_time_ms = 120_000,
                }, input.as(OwnedInput).value);
            },
            .failure => |failure| {
                alloc.free(failure);
                return error.TestUnexpectedResult;
            },
        }
    }
}

test "shell decoder enforces timeout minimum, omits null fields, and rejects cross-action fields" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };
    const zero = try decode(ctx, "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":0}");
    switch (zero) {
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
        .failure => |failure| {
            defer alloc.free(failure);
            try std.testing.expectEqualStrings(
                "<tool_error type=\"invalid_shell_request\" executed=\"false\" count=\"1\">\n- timeout_ms must be at least 1.\n</tool_error>",
                failure,
            );
            try std.testing.expectEqualStrings("invalid_shell_request", testXmlAttr(failure, "type").?);
            try std.testing.expectEqualStrings("false", testXmlAttr(failure, "executed").?);
            try std.testing.expectEqualStrings("1", testXmlAttr(failure, "count").?);
            try std.testing.expect(std.mem.find(u8, failure, "request.") == null);
        },
    }
    for ([_][]const u8{
        "{\"command\":\"true\"}",
        "{\"action\":\"run\",\"command\":\"true\"}",
        "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":1}",
        "{\"action\":\"run\",\"command\":\"true\",\"cwd\":null,\"profile\":null,\"tty\":false,\"yield_time_ms\":0,\"timeout_ms\":null}",
    }) |args| {
        const decoded = try decode(ctx, args);
        switch (decoded) {
            .input => |input| {
                defer input.deinit(alloc);
                try std.testing.expect(isCapturedCommand(input));
            },
            .failure => |failure| {
                alloc.free(failure);
                return error.TestUnexpectedResult;
            },
        }
    }
    for ([_][]const u8{
        "{\"action\":\"interact\",\"session_id\":\"shell-session\",\"command\":\"true\"}",
        "{\"action\":\"run\",\"command\":\"sleep 30\",\"yield_time_ms\":0,\"handoff\":\"next_turn\"}",
        "{\"action\":\"wait\",\"session_id\":\"shell-session\"}",
    }) |args| {
        const invalid = try decode(ctx, args);
        switch (invalid) {
            .input => |input| {
                defer input.deinit(alloc);
                return error.TestUnexpectedResult;
            },
            .failure => |failure| {
                defer alloc.free(failure);
                try std.testing.expect(std.mem.startsWith(u8, failure, "<tool_error "));
                try std.testing.expect(std.mem.endsWith(u8, failure, "</tool_error>"));
                try std.testing.expectEqualStrings("invalid_shell_request", testXmlAttr(failure, "type").?);
                try std.testing.expectEqualStrings("false", testXmlAttr(failure, "executed").?);
            },
        }
    }
}

test "shell decoder keeps defaults and valid waits and clamps requests above the ceiling" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };
    const cases = [_]struct { args: []const u8, expected: u32 }{
        .{ .args = "{\"command\":\"true\"}", .expected = 120_000 },
        .{ .args = "{\"action\":\"run\",\"command\":\"true\"}", .expected = 120_000 },
        .{ .args = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":60000}", .expected = 60_000 },
        .{ .args = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":300000}", .expected = 300_000 },
        .{ .args = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":300001}", .expected = 300_000 },
        .{ .args = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":600000}", .expected = 300_000 },
        .{ .args = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":1000}", .expected = 1000 },
        .{ .args = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}", .expected = 5_000 },
        .{ .args = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":0}", .expected = 0 },
        .{ .args = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":250}", .expected = 250 },
        .{ .args = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"yield_time_ms\":900000}", .expected = managed_contract.max_wait_ceiling_ms },
    };
    for (cases) |case| {
        const decoded = try decode(ctx, case.args);
        switch (decoded) {
            .input => |input| {
                defer input.deinit(alloc);
                const value = input.as(OwnedInput).value;
                try std.testing.expectEqual(case.expected, value.yield_time_ms);
                try std.testing.expect(argument_problem(value) == null);
            },
            .failure => |failure| {
                alloc.free(failure);
                return error.TestUnexpectedResult;
            },
        }
    }
}

test "shell request correction reports schema errors without proposing an action" {
    const alloc = std.testing.allocator;
    // Flat shell infers action when omitted for valid command/session_id inputs.
    const flat_valid = [_]struct { input: []const u8, action: Action }{
        .{ .input = "{\"command\":\"true\",\"tty\":true}", .action = .run },
        .{ .input = "{\"session_id\":\"shell-3\"}", .action = .interact },
        .{ .input = "{\"session_id\":\"shell-3\",\"stop\":true}", .action = .stop },
    };
    for (flat_valid) |case| {
        switch (try decode(.{ .allocator = alloc }, case.input)) {
            .input => |input| {
                defer input.deinit(alloc);
                try std.testing.expectEqual(case.action, input.as(OwnedInput).value.action);
            },
            .failure => |failure| {
                alloc.free(failure);
                return error.TestUnexpectedResult;
            },
        }
    }

    const cases = [_]struct { input: []const u8, problem: []const u8 }{
        .{ .input = "{\"command\":\"true\",\"timeout_ms\":\"not-an-int\"}", .problem = "timeout_ms must be an integer from 0 through 18446744073709551615." },
        .{ .input = "{\"request\":{\"command\":\"true\"},\"yield_time_ms\":\"30000\"}", .problem = "request cannot be combined with other top-level fields." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"background\":null}", .problem = "Field 'background' is not supported." },
        .{ .input = "{\"request\":\"{\\\"action\\\":\\\"run\\\",\\\"command\\\":\\\"true\\\"}\"}", .problem = "request must be an object." },
        .{ .input = "{\"action\":\"interact\",\"session_id\":\"shell-3\",\"unused\":null}", .problem = "Field 'unused' is not supported." },
        .{ .input = "{}", .problem = "Pass command (to run a command) or session_id (to interact with/stop a running session)." },
        .{ .input = "{\"action\":null,\"command\":\"true\"}", .problem = "Pass command (to run a command) or session_id (to interact with/stop a running session)." },
        .{ .input = "{\"action\":\"stop\"}", .problem = "Field 'session_id' is required." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"background\":true}", .problem = "Field 'background' is not supported." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"profile\":\"clean\",\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/bash\"}}", .problem = "Fields 'profile' and 'shell' cannot be used together." },
        .{ .input = "{\"request\":{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":0}}", .problem = "timeout_ms must be at least 1." },
        .{ .input = "{\"action\":\"run\",\"command\":\"true\",\"yield_time_ms\":4294967296}", .problem = "yield_time_ms must be an integer from 0 through 4294967295." },
        .{ .input = "{\"action\":\"stop\",\"session_id\":\"shell-3\",\"force\":\"true\"}", .problem = "force must be a boolean." },
        .{ .input = "{\"request\":{\"action\":\"run\",\"command\":\"true\"},\"command\":\"false\"}", .problem = "request cannot be combined with other top-level fields." },
        .{ .input = "{", .problem = "Shell arguments must be a valid JSON object." },
        .{ .input = "[]", .problem = "Shell arguments must be an object." },
    };
    for (cases) |case| {
        const result = try decode(.{ .allocator = alloc }, case.input);
        const failure = switch (result) {
            .failure => |failure| failure,
            .input => |input| {
                input.deinit(alloc);
                return error.TestUnexpectedResult;
            },
        };
        defer alloc.free(failure);
        try std.testing.expect(std.mem.startsWith(u8, failure, "<tool_error "));
        try std.testing.expect(std.mem.endsWith(u8, failure, "</tool_error>"));
        try std.testing.expectEqualStrings("invalid_shell_request", testXmlAttr(failure, "type").?);
        try std.testing.expectEqualStrings("false", testXmlAttr(failure, "executed").?);
        const count = try std.fmt.parseInt(usize, testXmlAttr(failure, "count").?, 10);
        try std.testing.expect(count >= 1);
        const expected_line = try std.fmt.allocPrint(alloc, "\n- {s}\n", .{case.problem});
        defer alloc.free(expected_line);
        try std.testing.expect(std.mem.find(u8, failure, expected_line) != null);
        const inspected = (try tool_result_errors.inspectTerminalActionFieldCorrection(alloc, failure)) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqual(count, inspected.invalid_field_count);
        try std.testing.expect(std.mem.find(u8, failure, "request.") == null);
        try std.testing.expect(std.mem.find(u8, failure, "retry_with") == null);
    }
}

fn check_request_correction_allocations(alloc: Allocator, args_json: []const u8) !void {
    const result = try decode(.{ .allocator = alloc }, args_json);
    switch (result) {
        .failure => |failure| mem_utils.free(alloc, failure),
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
    }
}

test "shell request correction releases partial allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, check_request_correction_allocations, .{
        "{\"request\":{\"command\":\"true\"},\"yield_time_ms\":\"30000\"}",
    });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, check_request_correction_allocations, .{
        "{\"action\":\"run\",\"command\":\"true\",\"tty\":true,\"shell\":{\"path\":5,\"kind\":\"executable\"}}",
    });
}

test "shell request correction bounds feedback without echoing command text" {
    const alloc = std.testing.allocator;
    const command = "printf '\u{1f308}\\n'; echo \"$VALUE\"";
    const key = "x" ** 63 ++ "\u{1f308}";
    const source = try std.fmt.allocPrint(alloc, "{{\"action\":\"run\",\"command\":{f},\"{s}\":null}}", .{ std.json.fmt(command, .{}), key });
    defer alloc.free(source);
    const bounded = try request_correction(alloc, source);
    defer alloc.free(bounded);
    try std.testing.expect(std.unicode.utf8ValidateSlice(bounded));
    try std.testing.expectEqualStrings("invalid_shell_request", testXmlAttr(bounded, "type").?);
    try std.testing.expectEqualStrings("false", testXmlAttr(bounded, "executed").?);
    try std.testing.expect(std.mem.find(u8, bounded, "- Field '" ++ ("x" ** 63) ++ "' is not supported.") != null);
    try std.testing.expect(std.mem.find(u8, bounded, "request.") == null);
    try std.testing.expect(std.mem.find(u8, bounded, "$VALUE") == null);

    const too_large = try alloc.alloc(u8, 16 * 1024 + 1);
    defer alloc.free(too_large);
    @memset(too_large, ' ');
    const failure = try request_correction(alloc, too_large);
    defer alloc.free(failure);
    try std.testing.expect(failure.len < 512);
    try std.testing.expectEqualStrings("invalid_shell_request", testXmlAttr(failure, "type").?);
    try std.testing.expectEqualStrings("false", testXmlAttr(failure, "executed").?);
    try std.testing.expect(std.mem.find(u8, failure, "detailed validation size limit") != null);
}

test "shell interact classification, wait bounds, and write limits follow optional input" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };
    const cases = [_]struct {
        json: []const u8,
        reads_only: bool,
        process_local: bool,
    }{
        .{
            .json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}",
            .reads_only = true,
            .process_local = true,
        },
        .{
            .json = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"\"}",
            .reads_only = true,
            .process_local = true,
        },
        .{
            .json = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"chars\":\"hello\\n\"}",
            .reads_only = false,
            .process_local = false,
        },
    };
    for (cases) |case| {
        const decoded = try decode(ctx, case.json);
        switch (decoded) {
            .failure => |failure| {
                defer alloc.free(failure);
                return error.TestUnexpectedResult;
            },
            .input => |input| {
                defer input.deinit(alloc);
                try std.testing.expectEqual(case.reads_only, readsOnly(input));
                try std.testing.expectEqual(case.process_local, isProcessLocal(input));
            },
        }
    }

    const waits = [_]struct {
        has_input: bool,
        requested_ms: u32,
        expected_ms: u32,
    }{
        .{ .has_input = false, .requested_ms = 0, .expected_ms = 0 },
        .{ .has_input = false, .requested_ms = 250, .expected_ms = 250 },
        .{ .has_input = false, .requested_ms = 5_000, .expected_ms = 5_000 },
        .{ .has_input = false, .requested_ms = 45_000, .expected_ms = 45_000 },
        .{ .has_input = false, .requested_ms = 300_000, .expected_ms = 300_000 },
        .{ .has_input = true, .requested_ms = 0, .expected_ms = 0 },
        .{ .has_input = true, .requested_ms = 30_000, .expected_ms = 30_000 },
        .{ .has_input = true, .requested_ms = 300_000, .expected_ms = 30_000 },
    };
    for (waits) |wait| {
        try std.testing.expectEqual(
            wait.expected_ms,
            effective_interact_yield_time(wait.has_input, wait.requested_ms),
        );
    }

    const oversized = try alloc.alloc(u8, terminal_contracts.max_write_bytes + 1);
    defer alloc.free(oversized);
    const too_much_input = try validateInteract(ctx, .{
        .action = .interact,
        .session_id = "shell-1",
        .chars = oversized,
    }) orelse return error.TestUnexpectedResult;
    defer alloc.free(too_much_input);

    const too_long_wait = try validateInteract(ctx, .{
        .action = .interact,
        .session_id = "shell-1",
        .yield_time_ms = managed_contract.max_wait_ceiling_ms + 1,
    }) orelse return error.TestUnexpectedResult;
    defer alloc.free(too_long_wait);
}

test "TTY execution requires matching shell authority" {
    const command_ctx = command_admission.CommandContext{
        .command = "pwd",
        .resolved_cwd = "/workspace",
        .target_os = builtin.os.tag,
        .environment = .{ .clean = "/bin/bash" },
        .execution_mode = .tty,
    };
    try std.testing.expectError(
        error.CommandAdmissionChanged,
        requireShellAuthority(.{
            .allocator = std.testing.allocator,
            .execution_authority = .{ .run_command = .{
                .direct_only = .init(command_ctx),
            } },
        }, command_ctx),
    );

    try requireShellAuthority(.{
        .allocator = std.testing.allocator,
        .execution_authority = .{ .run_command = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .auto_classifier,
        } } },
    }, command_ctx);

    var changed = command_ctx;
    changed.environment = .{ .user = "/bin/bash" };
    try std.testing.expectError(
        error.CommandAuthorityContextMismatch,
        requireShellAuthority(.{
            .allocator = std.testing.allocator,
            .execution_authority = .{ .run_command = .{ .shell_allowed = .{
                .fingerprint = .init(command_ctx),
                .source = .auto_classifier,
            } } },
        }, changed),
    );
}

test "evidence shell snapshot metadata distinguishes observed zero from unknown termination" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        state: managed_execution.SnapshotState,
        cancelled: bool = false,
        terminal: ?types.TerminalActionPresentation = null,
        process: ?types.CommandProcessPresentation = null,
        exit_code: ?i64 = null,
        signal: ?u32 = null,
        indeterminate: bool = false,
        timed_out: bool = false,
    }{
        .{ .state = .{ .completed = .{ .exit_code = 0 } }, .process = .{ .exit_code = 0 }, .exit_code = 0 },
        .{ .state = .{ .completed = .finished } },
        .{ .state = .{ .completed = .indeterminate }, .indeterminate = true },
        .{ .state = .lost, .indeterminate = true },
        .{ .state = .running },
        .{ .state = .{ .stopped = null } },
        .{ .state = .{ .stopped = .{ .exit_code = 0 } }, .exit_code = 0 },
        .{ .state = .{ .completed = .{ .exit_code = 7 } }, .process = .{ .exit_code = 7 }, .exit_code = 7 },
        .{ .state = .{ .completed = .{ .signal = 9 } }, .process = .{ .signal = 9 }, .signal = 9 },
        .{ .state = .{ .completed = .{ .exit_code = 0 } }, .process = .timed_out, .exit_code = 0, .timed_out = true },
        .{ .state = .{ .completed = .{ .exit_code = 130 } }, .cancelled = true, .terminal = .{ .returned = .cancelled }, .process = .{ .exit_code = 130 }, .exit_code = 130 },
        .{ .state = .{ .completed = .{ .exit_code = 0 } }, .cancelled = true, .terminal = .{ .returned = .cancelled }, .process = .{ .exit_code = 0 }, .exit_code = 0 },
        .{ .state = .{ .completed = .{ .signal = 15 } }, .cancelled = true, .terminal = .{ .returned = .cancelled }, .process = .{ .signal = 15 }, .signal = 15 },
        .{ .state = .{ .stopped = .{ .exit_code = 130 } }, .cancelled = true, .exit_code = 130 },
    };
    for (cases) |case| {
        var command_result_json: ?[]const u8 = null;
        defer if (command_result_json) |json| alloc.free(@constCast(json));
        var memory: ?types.ToolResultMemory = null;
        try publishSnapshotMetadata(.{
            .allocator = alloc,
            .command_result_json_sink = &command_result_json,
            .tool_result_memory_sink = &memory,
        }, .{
            .execution_id = @constCast("shell-metadata"),
            .command = @constCast("printf 'exit_code=0\\n'"),
            .cwd = @constCast("/tmp"),
            .retained = false,
            .state = case.state,
            .cancelled = case.cancelled,
            .output_delta = @constCast("exit_code=0\n"),
            .output_truncated = false,
            .error_name = if (case.timed_out) @constCast("TimeoutExpired") else null,
        }, .{}, false);
        if (case.state == .running) {
            try std.testing.expect(memory == null);
            try std.testing.expect(command_result_json == null);
            continue;
        }
        try std.testing.expectEqualDeep(case.process, memory.?.command_process_presentation);
        try std.testing.expectEqualDeep(case.terminal, memory.?.terminal_action_presentation);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, command_result_json.?, .{});
        defer parsed.deinit();
        const object = parsed.value.object;
        if (case.exit_code) |code| {
            try std.testing.expectEqual(code, object.get("exit_code").?.integer);
        } else {
            try std.testing.expect(object.get("exit_code").? == .null);
        }
        if (case.signal) |signal| {
            try std.testing.expectEqual(@as(i64, signal), object.get("signal").?.integer);
        } else {
            try std.testing.expect(object.get("signal").? == .null);
        }
        if (case.indeterminate) {
            try std.testing.expect(object.get("termination_indeterminate").?.bool);
        } else {
            try std.testing.expect(!object.contains("termination_indeterminate"));
        }
        try std.testing.expectEqual(case.timed_out, object.get("timed_out").?.bool);
    }
}

fn formatSnapshot(
    alloc: Allocator,
    snapshot: managed_execution.Snapshot,
    accepted_bytes: ?u32,
) ![]u8 {
    return formatSnapshotBounded(
        alloc,
        snapshot,
        accepted_bytes,
        tool_result_limits.default_max_tool_result_bytes,
        null,
        null,
        null,
    );
}

test "shell snapshot retry guidance covers only lost and incomplete output" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        state: managed_execution.SnapshotState,
        state_attr: ?[]const u8 = null,
        exit_code: ?[]const u8 = null,
        output: []const u8,
        incomplete: bool = false,
        indeterminate: bool = false,
        guided: bool,
    }{
        .{ .state = .lost, .state_attr = "lost", .output = "", .indeterminate = true, .guided = true },
        .{ .state = .{ .completed = .{ .exit_code = 0 } }, .exit_code = "0", .output = "partial output", .incomplete = true, .guided = true },
        .{ .state = .{ .completed = .{ .exit_code = 2 } }, .exit_code = "2", .output = "usage: grep [-abcdDEFGHhIiJLlMmnOopqRSsUVvwXxZz]\n", .incomplete = true, .guided = true },
        // Completed commands report objective facts only; output text never adds guidance.
        .{ .state = .{ .completed = .{ .exit_code = 2 } }, .exit_code = "2", .output = "usage: grep [-abcdDEFGHhIiJLlMmnOopqRSsUVvwXxZz]\n", .guided = false },
        .{ .state = .{ .completed = .{ .exit_code = 2 } }, .exit_code = "2", .output = "/bin/bash: -c: line 1: syntax error: unexpected end of file\n", .guided = false },
        .{ .state = .{ .completed = .{ .exit_code = 1 } }, .exit_code = "1", .output = "zsh:1: unmatched '\n", .guided = false },
    };
    for (cases) |case| {
        const body = try formatSnapshot(alloc, .{
            .execution_id = @constCast("shell-guidance"),
            .command = @constCast("mutating-command"),
            .cwd = @constCast("/tmp"),
            .retained = true,
            .state = case.state,
            .output_delta = @constCast(case.output),
            .output_truncated = false,
            .output_incomplete = case.incomplete,
        }, null);
        defer alloc.free(body);

        try std.testing.expect(std.mem.startsWith(u8, body, "<shell "));
        try std.testing.expect(std.mem.endsWith(u8, body, "</shell>"));
        try std.testing.expectEqualStrings("failed", testXmlAttr(body, "status").?);
        try std.testing.expectEqualStrings("shell-guidance", testXmlAttr(body, "session_id").?);
        if (case.state_attr) |expected_state| {
            try std.testing.expectEqualStrings(expected_state, testXmlAttr(body, "state").?);
        } else {
            try std.testing.expect(testXmlAttr(body, "state") == null);
        }
        if (case.exit_code) |code| {
            try std.testing.expectEqualStrings(code, testXmlAttr(body, "exit_code").?);
        } else {
            try std.testing.expect(testXmlAttr(body, "exit_code") == null);
        }
        if (case.incomplete) {
            try std.testing.expectEqualStrings("true", testXmlAttr(body, "output_incomplete").?);
        } else {
            try std.testing.expect(testXmlAttr(body, "output_incomplete") == null);
        }
        if (case.indeterminate) {
            try std.testing.expectEqualStrings("true", testXmlAttr(body, "termination_indeterminate").?);
        } else {
            try std.testing.expect(testXmlAttr(body, "termination_indeterminate") == null);
        }
        if (case.guided) {
            const expected_note = if (case.incomplete)
                "[note] Command output is incomplete. Inspect external state and available output before retrying; do not blindly rerun a command that may have changed state.\n"
            else
                "[note] Execution status is indeterminate. Inspect external state before retrying; do not blindly rerun a command that may have changed state.\n";
            try std.testing.expect(std.mem.find(u8, body, expected_note) != null);
        } else {
            try std.testing.expect(std.mem.find(u8, body, "[note]") == null);
            try std.testing.expect(std.mem.find(u8, body, "do not blindly rerun") == null);
        }
        if (case.output.len > 0) {
            try std.testing.expect(std.mem.find(u8, body, case.output) != null);
        }
    }
}

test "shell snapshot omits null optional fields to keep model context compact" {
    const alloc = std.testing.allocator;
    const body = try formatSnapshot(alloc, .{
        .execution_id = @constCast("shell-compact"),
        .command = @constCast("echo ok"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output_delta = @constCast("ok\n"),
        .output_truncated = false,
    }, null);
    defer alloc.free(body);

    try std.testing.expectEqualStrings("<shell exit_code=\"0\">\nok\n</shell>", body);
    inline for (.{ "status", "state", "session_id", "id", "truncated", "signal", "accepted_bytes", "error", "duration_ms", "stderr_bytes" }) |attr| {
        try std.testing.expect(testXmlAttr(body, attr) == null);
    }
}

test "shell snapshot bounds output to the result limit while keeping head, tail, and handle" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        output: []const u8,
        output_file: []const u8,
        expected_id: []const u8,
        head: ?[]const u8,
        tail: []const u8,
        escaped: ?[]const u8,
    }{
        .{
            .output = "HEAD_SENTINEL\n" ++ ("x" ** (70 * 1024)) ++ "\nTAIL_SENTINEL",
            .output_file = "cmd-c1-0123456789abcdef.bin",
            .expected_id = "c1",
            .head = "HEAD_SENTINEL",
            .tail = "TAIL_SENTINEL",
            .escaped = null,
        },
        .{
            .output = ("\xff" ** (70 * 1024)) ++ "\nCONTROL_TAIL",
            .output_file = "reirin-command-replay-large.bin",
            .expected_id = "reirin-command-replay-large.bin",
            .head = null,
            .tail = "CONTROL_TAIL",
            .escaped = "\\xff",
        },
    };
    for (cases) |case| {
        const body = try formatSnapshot(alloc, .{
            .execution_id = @constCast("shell-large"),
            .command = @constCast("large-output"),
            .cwd = @constCast("/tmp"),
            .retained = true,
            .state = .{ .completed = .{ .exit_code = 0 } },
            .output_delta = @constCast(case.output),
            .output_truncated = false,
            .output_file = @constCast(case.output_file),
        }, null);
        defer alloc.free(body);

        try std.testing.expect(std.unicode.utf8ValidateSlice(body));
        try std.testing.expect(body.len <= max_inline_shell_bytes);
        try std.testing.expect(std.mem.startsWith(u8, body, "<shell "));
        try std.testing.expect(std.mem.endsWith(u8, body, "</shell>"));
        try std.testing.expectEqualStrings("0", testXmlAttr(body, "exit_code").?);
        try std.testing.expectEqualStrings("shell-large", testXmlAttr(body, "session_id").?);
        try std.testing.expectEqualStrings("true", testXmlAttr(body, "truncated").?);
        try std.testing.expectEqualStrings(case.expected_id, testXmlAttr(body, "id").?);
        if (case.head) |head| try std.testing.expect(std.mem.find(u8, body, head) != null);
        if (case.escaped) |escaped| try std.testing.expect(std.mem.find(u8, body, escaped) != null);
        try std.testing.expect(std.mem.find(u8, body, case.tail) != null);
        try std.testing.expect(std.mem.find(u8, body, "<truncated omitted_bytes=\"") != null);
        try std.testing.expect(std.mem.find(u8, body, "\"/>") != null);
    }
}

test "shell snapshot projects hostile bytes as readable terminal-safe text" {
    const alloc = std.testing.allocator;
    // CSI color + CR progress overwrite are cleaned first; remaining non-CSI ESC,
    // NUL, and invalid UTF-8 bytes are escaped via terminal-safe encoding.
    const raw = "\x1b[31mRED\x1b[0m\rREWRITE\t\x1b]0;OSC\x07\x00\xff\nCONTROL_TAIL\n";
    const body = try formatSnapshot(alloc, .{
        .execution_id = @constCast("shell-hostile"),
        .command = @constCast("hostile-output"),
        .cwd = @constCast("/tmp"),
        .retained = true,
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output_delta = @constCast(raw),
        .output_truncated = true,
        .output_file = @constCast("cmd-c1-0123456789abcdef.bin"),
    }, null);
    defer alloc.free(body);

    try std.testing.expect(std.unicode.utf8ValidateSlice(body));
    try std.testing.expect(std.mem.startsWith(u8, body, "<shell "));
    try std.testing.expect(std.mem.endsWith(u8, body, "</shell>"));
    try std.testing.expectEqualStrings("0", testXmlAttr(body, "exit_code").?);
    try std.testing.expectEqualStrings("shell-hostile", testXmlAttr(body, "session_id").?);
    try std.testing.expectEqualStrings("true", testXmlAttr(body, "truncated").?);
    try std.testing.expectEqualStrings("c1", testXmlAttr(body, "id").?);
    // Raw hostile bytes must never leak into model-visible XML output.
    try std.testing.expect(std.mem.indexOfScalar(u8, body, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, body, 0x00) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, body, 0x07) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, body, '\r') == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, body, 0xff) == null);
    // Progress overwrite dropped "RED" in favor of "REWRITE".
    try std.testing.expect(std.mem.find(u8, body, "RED") == null);
    try std.testing.expect(std.mem.find(u8, body, "REWRITE") != null);
    try std.testing.expect(std.mem.find(u8, body, "\\x1b") != null);
    try std.testing.expect(std.mem.find(u8, body, "\\x00") != null);
    try std.testing.expect(std.mem.find(u8, body, "\\xff") != null);
    try std.testing.expect(std.mem.find(u8, body, "CONTROL_TAIL") != null);
}

// Hold real output delivery until the test observes it, rather than guessing
// how long a shell needs to start or finish on a busy integration host.
const TestOutputGate = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    bytes: std.atomic.Value(usize) = .init(0),

    fn append(
        raw: *anyopaque,
        _: ?types.ToolLifecycleId,
        _: command_contract.CommandOutputStream,
        chunk: []const u8,
    ) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        _ = self.bytes.fetchAdd(chunk.len, .seq_cst);
        self.entered.set(io_mod.getIo());
        self.release.waitUncancelable(io_mod.getIo());
    }

    fn waitEntered(self: *@This()) !void {
        try self.entered.waitTimeout(io_mod.getIo(), .{ .duration = .{
            .clock = .awake,
            .raw = .fromSeconds(5),
        } });
    }
};

test "registered shell code interact and stop share the lean result after one managed run" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "requires a POSIX shell");
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(std.testing.allocator);
    defer lease_home.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    var capture: TestOutputGate = .{};
    defer capture.release.set(io_mod.getIo());
    const spec = tool_dispatch.Tool{
        .name = "shell",
        .description = "shell",
        .model_schema = .{ .name = "shell", .description = "shell" },
        .executor_kind = .terminal,
        .activity_kind = .command,
        .requires_approval = true,
        .decode = decode,
        .validate = validate,
        .call = call,
        .captured_command_action = "run",
        .captured_command_fn = isCapturedCommand,
        .process_local_fn = isProcessLocal,
        .reads_only_fn = readsOnly,
        .irreversible_fn = isIrreversible,
    };
    const registry = tool_dispatch.Registry{ .tools = &.{spec} };
    var environment_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer environment_arena_state.deinit();
    const environment = try commandEnvironment(
        environment_arena_state.allocator(),
        .{ .allocator = alloc, .workspace_root = lease_home.root },
        .clean,
    );
    const command_ctx = command_admission.CommandContext{
        .command = "printf done",
        .resolved_cwd = lease_home.root,
        .target_os = @import("builtin").os.tag,
        .environment = environment,
    };
    const authority = command_admission.CommandExecutionAuthority{
        .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .yolo,
        },
    };
    var start_status_detail: ?[]u8 = null;
    defer if (start_status_detail) |detail| alloc.free(detail);
    const started = try tool_dispatch.dispatchAuthorizedToolCall(
        .{
            .allocator = alloc,
            .workspace_root = lease_home.root,
            .tool_call_id = "shell-integration",
            .managed_executions = &runtime,
            .execution_authority = .{ .run_command = authority },
            .max_command_output_bytes = 4096,
            .output_chunk_lifecycle_id = .{
                .turn_id = 1,
                .call_id = "shell-integration",
            },
            .output_chunk_ctx = &capture,
            .on_output_chunk = TestOutputGate.append,
        },
        registry,
        .{
            .id = "shell-integration",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"printf done\",\"profile\":\"clean\",\"yield_time_ms\":0}",
        },
        &start_status_detail,
    );
    defer started.deinit(alloc);
    try std.testing.expectEqual(tool_dispatch.DispatchResult.Status.success, started.status);
    try std.testing.expect(std.mem.startsWith(u8, started.body, "<shell "));
    try std.testing.expectEqualStrings("running", testXmlAttr(started.body, "state").?);
    const execution_id = testXmlAttr(started.body, "session_id") orelse
        return error.TestExpectedEqual;
    const interact_arguments = try std.fmt.allocPrint(
        alloc,
        "{{\"action\":\"interact\",\"session_id\":\"{s}\",\"yield_time_ms\":1000}}",
        .{execution_id},
    );
    defer alloc.free(interact_arguments);
    try capture.waitEntered();
    capture.release.set(io_mod.getIo());

    var wait_status_detail: ?[]u8 = null;
    defer if (wait_status_detail) |detail| alloc.free(detail);
    var command_result_json: ?[]const u8 = null;
    defer if (command_result_json) |json| alloc.free(@constCast(json));
    var tool_result_memory: ?types.ToolResultMemory = null;
    defer if (tool_result_memory) |memory| types.freeToolResultMemory(alloc, memory);
    const waited = try tool_dispatch.dispatchAuthorizedToolCall(
        .{
            .allocator = alloc,
            .workspace_root = lease_home.root,
            .tool_call_id = "shell-wait",
            .managed_executions = &runtime,
            .max_command_output_bytes = 4096,
            .command_result_json_sink = &command_result_json,
            .tool_result_memory_sink = &tool_result_memory,
            .structured_result = true,
        },
        registry,
        .{
            .id = "shell-wait",
            .name = "shell",
            .arguments_json = interact_arguments,
            .code_origin = .{ .action_id = 1, .ordinal = 1 },
        },
        &wait_status_detail,
    );
    defer waited.deinit(alloc);
    try std.testing.expectEqual(tool_dispatch.DispatchResult.Status.success, waited.status);
    try std.testing.expect(std.mem.startsWith(u8, waited.body, "<shell "));
    try std.testing.expect(testXmlAttr(waited.body, "state") == null);
    try std.testing.expectEqualStrings("0", testXmlAttr(waited.body, "exit_code").?);
    try std.testing.expect(std.mem.find(u8, waited.body, "done") != null);
    try std.testing.expectEqual(@as(usize, "done".len), capture.bytes.load(.seq_cst));
    try std.testing.expect(std.mem.find(
        u8,
        command_result_json orelse return error.TestExpectedEqual,
        "\"kind\":\"command\"",
    ) != null);
    const replay = tool_result_memory.?.command_output_replay orelse
        return error.TestExpectedEqual;
    try std.testing.expect(replay == .available);
    try std.testing.expectEqual(
        types.CommandProcessPresentation{ .exit_code = 0 },
        tool_result_memory.?.command_process_presentation.?,
    );
    try expectLeanCodeResult(alloc, tool_result_memory.?, "done");

    const stop_arguments = try std.fmt.allocPrint(alloc, "{{\"action\":\"stop\",\"session_id\":\"{s}\"}}", .{execution_id});
    defer alloc.free(stop_arguments);
    var stop_memory: ?types.ToolResultMemory = null;
    defer if (stop_memory) |memory| types.freeToolResultMemory(alloc, memory);
    var stop_status_detail: ?[]u8 = null;
    defer if (stop_status_detail) |detail| alloc.free(detail);
    const stopped = try tool_dispatch.dispatchAuthorizedToolCall(
        .{
            .allocator = alloc,
            .workspace_root = lease_home.root,
            .tool_call_id = "shell-stop",
            .managed_executions = &runtime,
            .tool_result_memory_sink = &stop_memory,
            .structured_result = true,
        },
        registry,
        .{
            .id = "shell-stop",
            .name = "shell",
            .arguments_json = stop_arguments,
            .code_origin = .{ .action_id = 1, .ordinal = 2 },
        },
        &stop_status_detail,
    );
    defer stopped.deinit(alloc);
    try std.testing.expectEqual(tool_dispatch.DispatchResult.Status.success, stopped.status);
    try expectLeanCodeResult(alloc, stop_memory.?, "");
}

fn expectLeanCodeResult(alloc: Allocator, memory: types.ToolResultMemory, stdout: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, memory.code_result.?, .{});
    defer parsed.deinit();
    const fields = @typeInfo(CodeResult).@"struct".fields;
    const object = parsed.value.object;
    try std.testing.expectEqual(fields.len, object.count());
    inline for (fields) |field| try std.testing.expect(object.contains(field.name));
    try std.testing.expectEqualStrings(stdout, object.get("stdout").?.string);
    try std.testing.expectEqualStrings("", object.get("stderr").?.string);
    try std.testing.expectEqualStrings("completed", object.get("state").?.string);
    try std.testing.expectEqual(@as(i64, 0), object.get("exit_code").?.integer);
}

test "shell delivery advances only after result commit" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "requires a POSIX shell");
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(std.testing.allocator);
    defer lease_home.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    const command_ctx = command_admission.CommandContext{
        .command = "printf commit-token",
        .resolved_cwd = lease_home.root,
        .target_os = @import("builtin").os.tag,
        .environment = .legacy,
    };
    var prepared = try runtime.startCaptured(alloc, .{
        .execution_id = "delivery-commit",
        .command = command_ctx.command,
        .cwd = command_ctx.resolved_cwd,
        .environment = command_ctx.environment,
        .authority = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .yolo,
        } },
        .max_output_bytes = 4096,
        .timeout_ms = 2000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    });
    defer prepared.deinit(alloc);
    var commit_token: ?result_commit.Token = null;
    var result = try finishPrepared(
        .{
            .allocator = alloc,
            .result_commit_sink = &commit_token,
        },
        &runtime,
        &prepared,
        .command,
    );
    defer result.deinit(alloc);
    try std.testing.expect(commit_token != null);
    try std.testing.expectError(
        error.ExecutionBusy,
        runtime.wait(alloc, "delivery-commit", 0, null),
    );
    commit_token.?.cancel();
    var replayed = try runtime.wait(alloc, "delivery-commit", 2000, null);
    defer replayed.deinit(alloc);
    try std.testing.expect(std.mem.find(
        u8,
        replayed.snapshot.output_delta,
        "commit-token",
    ) != null);
    try runtime.commitDelivery(
        replayed.snapshot.execution_id,
        replayed.reservation_id,
    );
}

test "shell capacity failure lists running sessions and how to free them" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "requires a POSIX shell");
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(std.testing.allocator);
    defer lease_home.deinit(std.testing.allocator);
    const alloc = std.testing.allocator;
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    var gates: [managed_contract.max_live_entries]TestOutputGate = @splat(.{});
    defer for (&gates) |*gate| gate.release.set(io_mod.getIo());
    // A captured execution remains live until its output delivery drains.
    const long_command = "printf capacity-ready; #" ++ ("x" ** 120);
    for (0..managed_contract.max_live_entries) |index| {
        var id_buffer: [32]u8 = undefined;
        const execution_id = try std.fmt.bufPrint(&id_buffer, "shell-{d}", .{index + 1});
        const command_ctx = command_admission.CommandContext{
            .command = long_command,
            .resolved_cwd = lease_home.root,
            .target_os = @import("builtin").os.tag,
            .environment = .legacy,
        };
        var started = try runtime.startCaptured(alloc, .{
            .execution_id = execution_id,
            .command = command_ctx.command,
            .cwd = command_ctx.resolved_cwd,
            .environment = command_ctx.environment,
            .authority = .{ .shell_allowed = .{
                .fingerprint = .init(command_ctx),
                .source = .yolo,
            } },
            .max_output_bytes = 1024,
            .timeout_ms = null,
            .command_artifact_dir = null,
            .output_chunk_ctx = &gates[index],
            .on_output_chunk = TestOutputGate.append,
            .yield_time_ms = 0,
        });
        defer started.deinit(alloc);
        try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);
        try gates[index].waitEntered();
    }

    var result = try runtimeFailure(
        .{ .allocator = alloc, .managed_executions = &runtime },
        error.ExecutionCapacityExceeded,
    );
    defer result.deinit(alloc);
    const body = switch (result) {
        .failure => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(std.mem.find(u8, body, "<tool_error tool=\"shell\" code=\"ExecutionCapacityExceeded\" retryable=\"false\" running_count=\"64\" capacity=\"64\" running_not_listed=\"54\">") != null);
    try std.testing.expect(std.mem.find(u8, body, "shell_wait") != null);
    try std.testing.expect(std.mem.find(u8, body, "running session_id=\"shell-") != null);
    try std.testing.expect(std.mem.find(u8, body, "printf capacity-ready; #x") != null);

    var expired = try runtimeFailure(.{ .allocator = alloc }, error.ExecutionOutputExpired);
    defer expired.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, expired.failure, "<tool_error tool=\"shell\" code=\"ExecutionOutputExpired\" retryable=\"false\">") != null);
}

test "shell decoder accepts detach only on run without tty or timeout_ms" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };

    const ok_cases = [_]struct { args: []const u8, detach: bool, cwd: ?[]const u8 = null, timeout_ms: ?u64 = null }{
        .{ .args = "{\"action\":\"run\",\"command\":\"sleep 5\",\"detach\":true}", .detach = true },
        .{ .args = "{\"command\":\"sleep 5\",\"detach\":true}", .detach = true },
        .{ .args = "{\"command\":\"sleep 5\",\"cwd\":\"/tmp\",\"detach\":true}", .detach = true, .cwd = "/tmp" },
        .{ .args = "{\"command\":\"sleep 5\",\"detach\":false,\"timeout_ms\":1000}", .detach = false, .timeout_ms = 1000 },
    };
    for (ok_cases) |case| {
        const ok = try decode(ctx, case.args);
        switch (ok) {
            .input => |input| {
                defer input.deinit(alloc);
                const val = input.as(OwnedInput).value;
                try std.testing.expectEqual(Action.run, val.action);
                try std.testing.expectEqual(case.detach, val.detach);
                if (case.cwd) |expected_cwd| try std.testing.expectEqualStrings(expected_cwd, val.cwd.?);
                try std.testing.expectEqual(case.timeout_ms, val.timeout_ms);
            },
            .failure => |failure| {
                defer alloc.free(failure);
                return error.TestUnexpectedResult;
            },
        }
    }

    const bad_cases = [_][]const u8{
        "{\"action\":\"run\",\"command\":\"sleep 5\",\"detach\":true,\"tty\":true}",
        "{\"action\":\"run\",\"command\":\"sleep 5\",\"detach\":true,\"timeout_ms\":1000}",
        "{\"command\":\"sleep 5\",\"detach\":true,\"timeout_ms\":1000}",
        "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"detach\":true}",
        "{\"action\":\"stop\",\"session_id\":\"shell-1\",\"detach\":true}",
    };
    for (bad_cases) |args| {
        const res = try decode(ctx, args);
        switch (res) {
            .input => |input| {
                input.deinit(alloc);
                return error.TestUnexpectedResult;
            },
            .failure => |failure| alloc.free(failure),
        }
    }
}

fn testXmlAttr(xml: []const u8, name: []const u8) ?[]const u8 {
    const gt = std.mem.indexOfScalar(u8, xml, '>') orelse return null;
    const header = xml[0..gt];
    var i: usize = 0;
    while (i + name.len + 3 < header.len) : (i += 1) {
        if (header[i] != ' ') continue;
        if (std.mem.startsWith(u8, header[i + 1 ..], name)) {
            const after = i + 1 + name.len;
            if (after + 1 < header.len and header[after] == '=' and header[after + 1] == '"') {
                const start = after + 2;
                const close = std.mem.indexOfScalarPos(u8, header, start, '"') orelse return null;
                return header[start..close];
            }
        }
    }
    return null;
}

test "shell detached run survives managed runtime shutdown and logs output" {
    try test_tier.requireSlow();
    if (comptime !detached_process.supported) return test_tier.skip(.platform_unsupported, "detached processes need POSIX spawn");
    if (std.c.getenv("REIRIN_TEST_PRODUCT_EXE") == null) {
        return test_tier.skip(.missing_fixture, "REIRIN_TEST_PRODUCT_EXE is unset");
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.fs.path.joinZ(alloc, &.{ root, "ready" });
    defer alloc.free(fifo);
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(fifo, 0o600));
    const command = try std.fmt.allocPrint(alloc, "printf 'service-up\\n'; printf x > '{s}'; exec sleep 30", .{fifo});
    defer alloc.free(command);

    var runtime = managed_execution.Runtime.init(alloc);
    var runtime_deinited = false;
    defer if (!runtime_deinited) runtime.deinit();

    var login_shell_buffer: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&login_shell_buffer);
    const environment = try shell_resolver.environment(alloc, configured, .clean);
    defer switch (environment) {
        .clean, .user => |path| alloc.free(path),
        .legacy, .workspace_clean => {},
    };
    const command_ctx = command_admission.CommandContext{
        .command = command,
        .resolved_cwd = root,
        .target_os = builtin.os.tag,
        .environment = environment,
        .execution_mode = .detached,
    };
    const ctx = tool_dispatch.DispatchContext{
        .allocator = alloc,
        .workspace_root = root,
        .managed_executions = &runtime,
        .execution_authority = .{ .run_command = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .interactive_once,
        } } },
    };
    const args = try std.json.Stringify.valueAlloc(alloc, .{
        .command = command,
        .profile = "clean",
        .detach = true,
    }, .{});
    defer alloc.free(args);
    const decoded = try decode(ctx, args);
    const input = switch (decoded) {
        .input => |value| value,
        .failure => |failure| {
            defer alloc.free(failure);
            return error.TestUnexpectedResult;
        },
    };
    defer input.deinit(alloc);

    var result = try call(ctx, input);
    defer result.deinit(alloc);
    const body = switch (result) {
        .success => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.startsWith(u8, body, "<shell "));
    try std.testing.expectEqualStrings("detached", testXmlAttr(body, "state").?);
    try std.testing.expect(testXmlAttr(body, "session_id") == null);
    const pid = try std.fmt.parseInt(std.posix.pid_t, testXmlAttr(body, "pid").?, 10);
    defer _ = std.c.kill(pid, std.posix.SIG.KILL);
    const log_path = testXmlAttr(body, "log").?;
    defer std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), log_path) catch {};

    // Shut down the managed runtime as `reirin ask` does at exit.
    runtime.deinit();
    runtime_deinited = true;

    const ready = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), fifo, .{});
    defer ready.close(io_mod.getIo());
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try ready.readStreaming(io_mod.getIo(), &.{&byte}));
    try std.testing.expectEqual(@as(c_int, 0), std.c.kill(pid, @enumFromInt(0)));
    var output: [64]u8 = undefined;
    const written = try std.Io.Dir.cwd().readFile(io_mod.getIo(), log_path, &output);
    try std.testing.expectEqualStrings("service-up\n", written);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "shell decoder validates interact wait conditions and rejects them on run and stop" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };

    const ok_cases = [_]struct {
        args: []const u8,
        text: ?[]const u8,
        quiet_ms: ?u32,
    }{
        .{
            .args = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"wait_for_text\":\"READY\"}",
            .text = "READY",
            .quiet_ms = null,
        },
        .{
            .args = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"wait_for_quiet_ms\":200}",
            .text = null,
            .quiet_ms = 200,
        },
        .{
            .args = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"wait_for_text\":\"PROMPT>\",\"wait_for_quiet_ms\":1500}",
            .text = "PROMPT>",
            .quiet_ms = 1500,
        },
    };
    for (ok_cases) |case| {
        const decoded = try decode(ctx, case.args);
        switch (decoded) {
            .input => |input| {
                defer input.deinit(alloc);
                const value = input.as(OwnedInput).value;
                if (case.text) |expected_text| {
                    try std.testing.expectEqualStrings(expected_text, value.wait_for_text orelse return error.TestUnexpectedResult);
                } else {
                    try std.testing.expectEqual(@as(?[]const u8, null), value.wait_for_text);
                }
                try std.testing.expectEqual(case.quiet_ms, value.wait_for_quiet_ms);
            },
            .failure => |failure| {
                defer alloc.free(failure);
                return error.TestUnexpectedResult;
            },
        }
    }

    const too_long_text = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"wait_for_text\":\"" ++
        ("a" ** (managed_contract.max_wait_for_text_bytes + 1)) ++ "\"}";
    const bad_cases = [_]struct { args: []const u8, expected: []const u8 }{
        .{
            .args = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"wait_for_text\":\"\"}",
            .expected = "- wait_for_text must contain 1-256 bytes.",
        },
        .{
            .args = too_long_text,
            .expected = "- wait_for_text must contain 1-256 bytes.",
        },
        .{
            .args = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"wait_for_quiet_ms\":0}",
            .expected = "- wait_for_quiet_ms must be between 1 and 300000.",
        },
        .{
            .args = "{\"action\":\"interact\",\"session_id\":\"shell-1\",\"wait_for_quiet_ms\":300001}",
            .expected = "- wait_for_quiet_ms must be between 1 and 300000.",
        },
        .{
            .args = "{\"action\":\"run\",\"command\":\"true\",\"wait_for_text\":\"ok\"}",
            .expected = "- Field 'wait_for_text' is not supported.",
        },
        .{
            .args = "{\"action\":\"run\",\"command\":\"true\",\"wait_for_quiet_ms\":100}",
            .expected = "- Field 'wait_for_quiet_ms' is not supported.",
        },
        .{
            .args = "{\"action\":\"stop\",\"session_id\":\"shell-1\",\"wait_for_text\":\"ok\"}",
            .expected = "- Field 'wait_for_text' is not supported.",
        },
        .{
            .args = "{\"action\":\"stop\",\"session_id\":\"shell-1\",\"wait_for_quiet_ms\":100}",
            .expected = "- Field 'wait_for_quiet_ms' is not supported.",
        },
    };
    for (bad_cases) |case| {
        const res = try decode(ctx, case.args);
        switch (res) {
            .input => |input| {
                input.deinit(alloc);
                return error.TestUnexpectedResult;
            },
            .failure => |failure| {
                defer alloc.free(failure);
                try std.testing.expect(std.mem.startsWith(u8, failure, "<tool_error "));
                try std.testing.expect(std.mem.endsWith(u8, failure, "</tool_error>"));
                try std.testing.expectEqualStrings("invalid_shell_request", testXmlAttr(failure, "type").?);
                try std.testing.expectEqualStrings("false", testXmlAttr(failure, "executed").?);
                try std.testing.expect(std.mem.find(u8, failure, case.expected) != null);
                try std.testing.expect(std.mem.find(u8, failure, "request.") == null);
            },
        }
    }
}

test "matchTtyChunk detects text across split chunks and screen output" {
    var tail: [managed_contract.max_wait_for_text_bytes]u8 = undefined;
    var tail_len: usize = 0;
    try std.testing.expect(!matchTtyChunk("READY", "", "boot RE", &tail, &tail_len));
    try std.testing.expect(!matchTtyChunk("READY", "", "A", &tail, &tail_len));
    try std.testing.expect(matchTtyChunk("READY", "", "DY!", &tail, &tail_len));

    tail_len = 0;
    try std.testing.expect(!matchTtyChunk("PROMPT>", "", "", &tail, &tail_len));
    try std.testing.expect(matchTtyChunk("PROMPT>", "screen PROMPT>", "\x1b[32mPROMPT>\x1b[0m", &tail, &tail_len));
}

test "shell interact explicit zero yield returns immediately and wait conditions return early" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "requires a POSIX shell");
    const alloc = std.testing.allocator;
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    const command_ctx = command_admission.CommandContext{
        .command = "mkfifo done && printf 'READY_TOKEN\\n' && read -r _ < done",
        .resolved_cwd = cwd,
        .target_os = builtin.os.tag,
        .environment = .legacy,
    };
    var started = try runtime.startCaptured(alloc, .{
        .execution_id = "shell-cond-wait",
        .command = command_ctx.command,
        .cwd = command_ctx.resolved_cwd,
        .environment = command_ctx.environment,
        .authority = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .yolo,
        } },
        .max_output_bytes = 4096,
        .timeout_ms = 15_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    });
    defer started.deinit(alloc);
    try runtime.commitDelivery(started.snapshot.execution_id, started.reservation_id);

    var done_released = false;
    defer if (!done_released) {
        if (tmp.dir.openFile(std.testing.io, "done", .{ .mode = .write_only })) |fifo| {
            defer fifo.close(std.testing.io);
            fifo.writeStreamingAll(std.testing.io, "\n") catch {};
        } else |_| {}
    };

    const ctx = tool_dispatch.DispatchContext{
        .allocator = alloc,
        .workspace_root = cwd,
        .managed_executions = &runtime,
    };

    // 1. wait_for_text returns early well before yield_time_ms.
    const text_decoded = try decode(ctx, "{\"action\":\"interact\",\"session_id\":\"shell-cond-wait\",\"yield_time_ms\":10000,\"wait_for_text\":\"READY_TOKEN\"}");
    const text_input = switch (text_decoded) {
        .input => |value| value,
        .failure => |failure| {
            defer alloc.free(failure);
            return error.TestUnexpectedResult;
        },
    };
    defer text_input.deinit(alloc);
    var text_res = try call(ctx, text_input);
    defer text_res.deinit(alloc);
    const text_body = switch (text_res) {
        .success => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("running", testXmlAttr(text_body, "state").?);
    try std.testing.expect(std.mem.find(u8, text_body, "READY_TOKEN") != null);

    // 2. Explicit yield_time_ms=0 without chars returns immediately without bumping to 5000ms.
    const zero_decoded = try decode(ctx, "{\"action\":\"interact\",\"session_id\":\"shell-cond-wait\",\"yield_time_ms\":0}");
    const zero_input = switch (zero_decoded) {
        .input => |value| value,
        .failure => |failure| {
            defer alloc.free(failure);
            return error.TestUnexpectedResult;
        },
    };
    defer zero_input.deinit(alloc);
    var zero_res = try call(ctx, zero_input);
    defer zero_res.deinit(alloc);
    const zero_body = switch (zero_res) {
        .success => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("running", testXmlAttr(zero_body, "state").?);

    // 3. wait_for_quiet_ms returns early once silent.
    const quiet_decoded = try decode(ctx, "{\"action\":\"interact\",\"session_id\":\"shell-cond-wait\",\"yield_time_ms\":10000,\"wait_for_quiet_ms\":80}");
    const quiet_input = switch (quiet_decoded) {
        .input => |value| value,
        .failure => |failure| {
            defer alloc.free(failure);
            return error.TestUnexpectedResult;
        },
    };
    defer quiet_input.deinit(alloc);
    var quiet_res = try call(ctx, quiet_input);
    defer quiet_res.deinit(alloc);
    const quiet_body = switch (quiet_res) {
        .success => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("running", testXmlAttr(quiet_body, "state").?);
    done_released = true;
    const fifo = try tmp.dir.openFile(std.testing.io, "done", .{ .mode = .write_only });
    defer fifo.close(std.testing.io);
    try fifo.writeStreamingAll(std.testing.io, "\n");
    var completed = try runtime.wait(alloc, "shell-cond-wait", 5_000, null);
    defer completed.deinit(alloc);
    try std.testing.expectEqual(managed_execution.SnapshotState{ .completed = .{ .exit_code = 0 } }, completed.snapshot.state);
    try runtime.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);
}

test "shell_wait decodes flat arguments, clamps wait ceiling, and maps stop" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };

    // Default wait: 30_000 ms, readsOnly=true, irreversible=false
    switch (try decodeWait(ctx, "{\"session_id\":\"sh-1\"}")) {
        .input => |input| {
            defer input.deinit(alloc);
            const value = input.as(OwnedInput).value;
            try std.testing.expectEqual(Action.interact, value.action);
            try std.testing.expectEqualStrings("sh-1", value.session_id.?);
            try std.testing.expectEqual(@as(u32, 30_000), value.yield_time_ms);
            try std.testing.expect(waitReadsOnly(input));
            try std.testing.expect(!waitIrreversible(input));
        },
        .failure => |failure| {
            alloc.free(failure);
            return error.TestUnexpectedResult;
        },
    }

    // Explicit timeout_ms clamped to 300_000 ms
    switch (try decodeWait(ctx, "{\"session_id\":\"sh-2\",\"timeout_ms\":600000}")) {
        .input => |input| {
            defer input.deinit(alloc);
            const value = input.as(OwnedInput).value;
            try std.testing.expectEqual(Action.interact, value.action);
            try std.testing.expectEqual(@as(u32, 300_000), value.yield_time_ms);
        },
        .failure => |failure| {
            alloc.free(failure);
            return error.TestUnexpectedResult;
        },
    }

    // stop=true maps to .stop, readsOnly=false
    switch (try decodeWait(ctx, "{\"session_id\":\"sh-3\",\"stop\":true}")) {
        .input => |input| {
            defer input.deinit(alloc);
            const value = input.as(OwnedInput).value;
            try std.testing.expectEqual(Action.stop, value.action);
            try std.testing.expectEqual(@as(u32, 0), value.yield_time_ms);
            try std.testing.expect(!waitReadsOnly(input));
            try std.testing.expect(!waitIrreversible(input));
        },
        .failure => |failure| {
            alloc.free(failure);
            return error.TestUnexpectedResult;
        },
    }

    // Invalid wait requests return pure XML tool_error without request.* prefix
    for ([_][]const u8{
        "{}",
        "{\"session_id\":\"sh-1\",\"timeout_ms\":0}",
        "{\"session_id\":\"sh-1\",\"command\":\"echo hi\"}",
    }) |bad| {
        switch (try decodeWait(ctx, bad)) {
            .input => |input| {
                input.deinit(alloc);
                return error.TestUnexpectedResult;
            },
            .failure => |failure| {
                defer alloc.free(failure);
                try std.testing.expect(std.mem.find(u8, failure, "invalid_shell_wait_request") != null);
                try std.testing.expect(std.mem.find(u8, failure, "request.") == null);
            },
        }
    }
}

test "shell run honors explicit timeout_ms up to 300s yield ceiling and flat presentation" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };

    const cases = [_]struct { args: []const u8, expected_yield: u32 }{
        .{ .args = "{\"command\":\"true\"}", .expected_yield = 120_000 },
        .{ .args = "{\"command\":\"true\",\"timeout_ms\":5000}", .expected_yield = 120_000 },
        .{ .args = "{\"command\":\"true\",\"timeout_ms\":240000}", .expected_yield = 240_000 },
        .{ .args = "{\"command\":\"true\",\"timeout_ms\":600000}", .expected_yield = 300_000 },
    };
    for (cases) |c| {
        switch (try decode(ctx, c.args)) {
            .input => |input| {
                defer input.deinit(alloc);
                try std.testing.expectEqual(c.expected_yield, input.as(OwnedInput).value.yield_time_ms);
            },
            .failure => |failure| {
                alloc.free(failure);
                return error.TestUnexpectedResult;
            },
        }
    }

    // Flat error omits request.* prefix
    switch (try decode(ctx, "{\"command\":\"true\",\"timeout_ms\":0}")) {
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
        .failure => |failure| {
            defer alloc.free(failure);
            try std.testing.expect(std.mem.find(u8, failure, "timeout_ms must be at least 1.") != null);
            try std.testing.expect(std.mem.find(u8, failure, "request.") == null);
        },
    }

    // Flat presentation infers action when omitted
    var parsed_run = try std.json.parseFromSlice(std.json.Value, alloc, "{\"command\":\"pytest\"}", .{});
    defer parsed_run.deinit();
    const run_pres = presentation(parsed_run.value.object) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Running", run_pres.action_label);

    var parsed_wait = try std.json.parseFromSlice(std.json.Value, alloc, "{\"session_id\":\"s1\"}", .{});
    defer parsed_wait.deinit();
    const wait_pres = presentation(parsed_wait.value.object) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Waiting for", wait_pres.action_label);

    var parsed_stop = try std.json.parseFromSlice(std.json.Value, alloc, "{\"session_id\":\"s1\",\"stop\":true}", .{});
    defer parsed_stop.deinit();
    const stop_pres = presentation(parsed_stop.value.object) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Stopping", stop_pres.action_label);
}

test "shell inline snapshot caps output at 8 KiB with 4 KiB head+tail and handle id marker" {
    const alloc = std.testing.allocator;
    const payload = "HEAD_MARK\n" ++ ("a" ** 4000) ++ "\n" ++ ("m" ** 20000) ++ "\n" ++ ("z" ** 4000) ++ "\nTAIL_MARK";
    const big_snapshot = managed_execution.Snapshot{
        .execution_id = @constCast("shell-cap"),
        .command = @constCast("cat big"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output_delta = @constCast(payload),
        .output_truncated = false,
        .output_file = @constCast("cmd-a1b2c3d4-0123456789abcdef.bin"),
    };
    var inline_truncated: bool = false;
    const body = try formatSnapshotBounded(
        alloc,
        big_snapshot,
        null,
        tool_result_limits.default_max_tool_result_bytes,
        null,
        &inline_truncated,
        "c1",
    );
    defer alloc.free(body);

    try std.testing.expect(inline_truncated);
    try std.testing.expect(body.len <= max_inline_shell_bytes);
    try std.testing.expect(std.mem.find(u8, body, "HEAD_MARK") != null);
    try std.testing.expect(std.mem.find(u8, body, "TAIL_MARK") != null);
    try std.testing.expect(std.mem.find(u8, body, "<truncated omitted_bytes=\"") != null);
    try std.testing.expect(std.mem.find(u8, body, " id=\"c1\">") != null);
    try std.testing.expect(std.mem.find(u8, body, "cmd-a1b2c3d4") == null);

    var command_result_json: ?[]const u8 = null;
    defer if (command_result_json) |json| alloc.free(@constCast(json));
    var memory: ?types.ToolResultMemory = null;
    defer if (memory) |m| if (m.command_output_replay) |replay| switch (replay) {
        .available => |d| alloc.free(@constCast(d.handle)),
        .unavailable => {},
    };
    try publishSnapshotMetadata(.{
        .allocator = alloc,
        .command_result_json_sink = &command_result_json,
        .tool_result_memory_sink = &memory,
    }, big_snapshot, .{}, inline_truncated);
    try std.testing.expect(memory.?.truncated);
    try std.testing.expect(std.mem.find(u8, command_result_json.?, "\"truncated\":true") != null);

    var small_inline_truncated: bool = true;
    const small_snapshot = managed_execution.Snapshot{
        .execution_id = @constCast("shell-small"),
        .command = @constCast("echo OK"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output_delta = @constCast("OK\n"),
        .output_truncated = false,
        .output_file = @constCast("cmd-a1b2c3d4-0123456789abcdef.bin"),
    };
    const small_body = try formatSnapshotBounded(
        alloc,
        small_snapshot,
        null,
        tool_result_limits.default_max_tool_result_bytes,
        null,
        &small_inline_truncated,
        null,
    );
    defer alloc.free(small_body);
    try std.testing.expect(!small_inline_truncated);
}

test "writeSanitizedCmdAttr preserves valid UTF-8 across 96-byte boundary and strips C0/multiline" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { raw: []const u8, expect_dots: bool, expect_empty: bool }{
        // 3-byte UTF-8 CJK characters crossing byte 96 (19 ASCII + 30*3 = 109B)
        .{ .raw = "python3 - <<'PY'\n# 中文测试中文测试中文测试中文测试中文测试中文测试中文测试中文测试中文测试中文测试\nx = \"a&b<c>d\"\nPY", .expect_dots = true, .expect_empty = false },
        // 4-byte emoji crossing byte 96 (94 ASCII + 4-byte rocket)
        .{ .raw = "a" ** 94 ++ "🚀tail", .expect_dots = true, .expect_empty = false },
        // Trailing spaces after 95 bytes must NOT emit ellipsis
        .{ .raw = "a" ** 95 ++ "   \n\t  ", .expect_dots = false, .expect_empty = false },
        // Only whitespace + C0 controls emits nothing
        .{ .raw = "  \x00\x01\x07\x7f \n\t ", .expect_dots = false, .expect_empty = true },
    };
    for (cases) |c| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeSanitizedCmdAttr(alloc, &out.writer, c.raw);
        const written = out.written();
        try std.testing.expect(std.unicode.utf8ValidateSlice(written));
        if (c.expect_empty) {
            try std.testing.expectEqual(@as(usize, 0), written.len);
        } else {
            try std.testing.expect(std.mem.startsWith(u8, written, " cmd=\""));
            try std.testing.expect(std.mem.endsWith(u8, written, "\""));
            try std.testing.expect(std.mem.indexOfScalar(u8, written, '\n') == null);
            try std.testing.expectEqual(c.expect_dots, std.mem.endsWith(u8, written, "...\""));
        }
    }
}

test "formatSnapshot emits duration_ms only at >= 30000ms or timeout while preserving running elapsed_ms" {
    const alloc = std.testing.allocator;

    const below_old = try formatSnapshot(alloc, .{
        .execution_id = @constCast("shell-5s"),
        .command = @constCast("sleep 5"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output_delta = @constCast("ok\n"),
        .output_truncated = false,
        .duration_ms = 5_000,
    }, null);
    defer alloc.free(below_old);
    try std.testing.expect(std.mem.find(u8, below_old, "duration_ms=") == null);

    const below_boundary = try formatSnapshot(alloc, .{
        .execution_id = @constCast("shell-29999"),
        .command = @constCast("sleep 30"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output_delta = @constCast("ok\n"),
        .output_truncated = false,
        .duration_ms = 29_999,
    }, null);
    defer alloc.free(below_boundary);
    try std.testing.expect(std.mem.find(u8, below_boundary, "duration_ms=") == null);

    const at_boundary = try formatSnapshot(alloc, .{
        .execution_id = @constCast("shell-30000"),
        .command = @constCast("sleep 30"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .completed = .{ .exit_code = 0 } },
        .output_delta = @constCast("ok\n"),
        .output_truncated = false,
        .duration_ms = 30_000,
    }, null);
    defer alloc.free(at_boundary);
    try std.testing.expect(std.mem.find(u8, at_boundary, "duration_ms=\"30000\"") != null);

    const timed_out_short = try formatSnapshot(alloc, .{
        .execution_id = @constCast("shell-timeout"),
        .command = @constCast("sleep 5"),
        .cwd = @constCast("/tmp"),
        .retained = false,
        .state = .{ .stopped = null },
        .error_name = @constCast("TimeoutExpired"),
        .output_delta = @constCast(""),
        .output_truncated = false,
        .duration_ms = 520,
    }, null);
    defer alloc.free(timed_out_short);
    try std.testing.expect(std.mem.find(u8, timed_out_short, "duration_ms=\"520\"") != null);

    const running = try formatSnapshot(alloc, .{
        .execution_id = @constCast("shell-run"),
        .command = @constCast("sleep 5"),
        .cwd = @constCast("/tmp"),
        .retained = true,
        .state = .running,
        .output_delta = @constCast(""),
        .output_truncated = false,
        .duration_ms = 200,
        .timeout_ms = 5_000,
    }, null);
    defer alloc.free(running);
    try std.testing.expect(std.mem.find(u8, running, "elapsed_ms=\"200\"") != null);
    try std.testing.expect(std.mem.find(u8, running, "remaining_timeout_ms=\"4800\"") != null);
    try std.testing.expect(std.mem.find(u8, running, "duration_ms=") == null);
}
