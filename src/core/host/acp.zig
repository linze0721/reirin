//! ACP protocol adapter over the host-owned product engine.
const std = @import("std");
const runtime = @import("engine/runtime.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const io_mod = @import("../shared/io.zig");
const host_target = @import("../hosts/target.zig");
const jsonrpc = @import("../shared/jsonrpc.zig");
const acp_types = @import("engine/types.zig");
const sessions = @import("engine/sessions.zig");
const orchestration = @import("engine/orchestration.zig");
const elicitation = @import("../mcp/elicitation.zig");
const host_tool_runtime = @import("../tooling/host_tool_runtime.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;
const ServerState = runtime.ServerState;
const ErrorCode = jsonrpc.ErrorCode;
/// Provider-executed tools require an advertisement absent from configured providers.
const libreirin_provider_tool_registry = tool_dispatch.Registry{};

const AcpMethod = enum {
    request_cancel,
    initialize,
    session_cancel,
    session_new,
    session_load,
    session_resume,
    session_close,
    session_list,
    session_remove,
    session_prompt,
    session_set_config_option,
    session_set_mode,
    libreirin_checkpoint,
    libreirin_restore,
    libreirin_new,
    libreirin_steer,
    unknown,

    fn parse(method: []const u8) AcpMethod {
        if (std.mem.eql(u8, method, "$/cancel_request")) return .request_cancel;
        if (std.mem.eql(u8, method, "initialize")) return .initialize;
        if (std.mem.eql(u8, method, "session/cancel")) return .session_cancel;
        if (std.mem.eql(u8, method, "session/new")) return .session_new;
        if (std.mem.eql(u8, method, "session/load")) return .session_load;
        if (std.mem.eql(u8, method, "session/resume")) return .session_resume;
        if (std.mem.eql(u8, method, "session/close")) return .session_close;
        if (std.mem.eql(u8, method, "session/list")) return .session_list;
        if (std.mem.eql(u8, method, "session/remove")) return .session_remove;
        if (std.mem.eql(u8, method, "session/prompt")) return .session_prompt;
        if (std.mem.eql(u8, method, "session/set_config_option")) return .session_set_config_option;
        if (std.mem.eql(u8, method, "session/set_mode")) return .session_set_mode;
        if (std.mem.eql(u8, method, "libreirin/checkpoint")) return .libreirin_checkpoint;
        if (std.mem.eql(u8, method, "libreirin/restore")) return .libreirin_restore;
        if (std.mem.eql(u8, method, "libreirin/new")) return .libreirin_new;
        if (std.mem.eql(u8, method, "libreirin/steer")) return .libreirin_steer;
        return .unknown;
    }

    fn waitsForActivePrompt(self: AcpMethod) bool {
        return switch (self) {
            .initialize,
            .request_cancel,
            .session_cancel,
            .session_set_mode,
            .session_new,
            .session_load,
            .session_resume,
            .session_close,
            .libreirin_new,
            .libreirin_steer,
            => false,
            .session_list,
            .session_remove,
            .session_prompt,
            .session_set_config_option,
            .libreirin_checkpoint,
            .libreirin_restore,
            .unknown,
            => true,
        };
    }

    fn isLibreirin(self: AcpMethod) bool {
        return switch (self) {
            .libreirin_checkpoint, .libreirin_restore, .libreirin_new, .libreirin_steer => true,
            else => false,
        };
    }
};

/// Handles one typed message without owning a reader or transport loop.
pub fn dispatchMessage(state: *ServerState, msg: *jsonrpc.Message) !void {
    return dispatchForClient(state, msg, null, runtime.ClientCapabilities.fromRuntime(state));
}

/// Hosted sessions select the submitting connection without changing runtime defaults.
pub fn dispatchForClient(state: *ServerState, msg: *jsonrpc.Message, connection_id: ?u64, capabilities: runtime.ClientCapabilities) !void {
    if (msg.isResponse()) return handleClientResponse(state, state.alloc, msg, connection_id);
    if (!shouldRespondToMessage(msg)) return dispatchNotification(state, state.alloc, msg, connection_id);
    return dispatch(state, state.alloc, msg, connection_id, capabilities);
}

fn shouldRespondToMessage(msg: *const jsonrpc.Message) bool {
    return !msg.isResponse() and msg.id != null;
}

fn handleClientResponse(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message, connection_id: ?u64) void {
    const id = msg.id orelse return;
    const numeric_id: u64 = switch (id) {
        .integer => |value| if (value > 0) @intCast(value) else return,
        else => return,
    };
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    const pending = state.pending_outbound.getPtr(numeric_id) orelse return;
    const owner = if (pending.target) |target| @as(?u64, target.connection_id) else null;
    if (owner != connection_id or pending.response != null) return;
    const result_copy = if (msg.result_raw) |raw| mem_utils.dupe(alloc, raw) catch |err| {
        telemetry.log(.warn, "acp", .{}, "client response retention failed id={d} err={s}", .{ numeric_id, @errorName(err) });
        return;
    } else null;
    const error_copy = if (msg.error_raw) |raw| mem_utils.dupe(alloc, raw) catch |err| {
        telemetry.log(.warn, "acp", .{}, "client error retention failed id={d} err={s}", .{ numeric_id, @errorName(err) });
        if (result_copy) |value| mem_utils.free(alloc, value);
        return;
    } else null;

    pending.response = .{
        .result_json = result_copy,
        .error_json = error_copy,
    };
    state.outbound_cond.broadcast(io_mod.getIo());
}

fn dispatchNotification(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, connection_id: ?u64) void {
    runtime.reapRuntime(state);
    if (!state.initialized) return;
    switch (AcpMethod.parse(msg.method)) {
        .request_cancel => handleRequestCancellation(state, alloc, msg.params_raw, connection_id),
        .session_cancel => {
            if (runtime.notificationTargetsActiveSession(state, alloc, msg.params_raw)) {
                if (state.command_host) |host| host.cancelAcpSession(connection_id) else runtime.handleCancel(state, true);
            }
        },
        else => {},
    }
}

fn dispatch(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, connection_id: ?u64, capabilities: runtime.ClientCapabilities) !void {
    runtime.reapRuntime(state);
    const method = AcpMethod.parse(msg.method);

    if (method == .initialize) {
        return handleInitialize(state, alloc, msg);
    }

    if (!state.initialized) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Not initialized. Call initialize first.",
        });
    }

    if (method == .session_cancel) {
        if (!try runtime.requireActiveSessionTarget(state, alloc, msg)) return;
        if (state.command_host) |host| host.cancelAcpSession(connection_id) else runtime.handleCancel(state, true);
        return state.writer.writeResponse(alloc, msg.id, "null");
    }

    if (method.isLibreirin() and !state.cfg.minimal_kernel) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.method_not_found,
            .message = "Method not found",
        });
    }

    const prompt_running = state.active_prompt != null or
        (if (state.command_host) |host| host.backgrounds.foreground() != null else false);
    if (method.waitsForActivePrompt() and prompt_running) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Prompt already in progress",
        });
    }

    if (comptime host_target.is_wasm) {
        return switch (method) {
            .session_new => sessions.handleNewWasmSession(state, alloc, msg),
            .session_load => sessions.handleLoadWasmSession(state, alloc, msg),
            .session_list => sessions.handleListWasmSessions(state, alloc, msg),
            .session_remove => sessions.handleRemoveWasmSession(state, alloc, msg),
            .session_prompt => runtime.startPrompt(state, alloc, msg, capabilities),
            .session_set_config_option => runtime.handleSetConfigOption(state, alloc, msg),
            .session_set_mode => runtime.handleSetMode(state, alloc, msg),
            .libreirin_checkpoint => runtime.handleKernelCheckpoint(state, alloc, msg),
            .libreirin_restore => runtime.handleKernelRestore(state, alloc, msg),
            .libreirin_new => sessions.handleNewLibreirinSession(state, alloc, msg),
            .libreirin_steer => runtime.handleKernelSteer(state, alloc, msg),
            else => state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.method_not_found,
                .message = "Method not available in the web core yet",
            }),
        };
    }

    return switch (method) {
        .session_new => sessions.handleNewSession(state, alloc, msg),
        .session_load => if (connection_id != null) sessions.handleRestoreForClient(state, alloc, msg, .load, capabilities.elicitation, &state.writer) else sessions.handleLoadSession(state, alloc, msg),
        .session_resume => if (connection_id != null) sessions.handleRestoreForClient(state, alloc, msg, .reconnect, capabilities.elicitation, &state.writer) else sessions.handleResumeSession(state, alloc, msg),
        .session_close => runtime.handleCloseSession(state, alloc, msg),
        .session_list => sessions.handleListSessions(state, alloc, msg),
        .session_prompt => runtime.startPrompt(state, alloc, msg, capabilities),
        .session_set_config_option => runtime.handleSetConfigOption(state, alloc, msg),
        .session_set_mode => runtime.handleSetMode(state, alloc, msg),
        .libreirin_checkpoint => runtime.handleKernelCheckpoint(state, alloc, msg),
        .libreirin_restore => runtime.handleKernelRestore(state, alloc, msg),
        .libreirin_new => sessions.handleNewLibreirinSession(state, alloc, msg),
        .libreirin_steer => runtime.handleKernelSteer(state, alloc, msg),
        .initialize,
        .request_cancel,
        .session_cancel,
        .session_remove,
        .unknown,
        => state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.method_not_found,
            .message = "Method not found",
        }),
    };
}

pub fn requestIdsEqual(lhs: jsonrpc.RequestId, rhs: jsonrpc.RequestId) bool {
    return switch (lhs) {
        .integer => |value| switch (rhs) {
            .integer => |other| value == other,
            else => false,
        },
        .string => |value| switch (rhs) {
            .string => |other| std.mem.eql(u8, value, other),
            else => false,
        },
        .null => rhs == .null,
    };
}

fn requestIdFromValue(value: std.json.Value) ?jsonrpc.RequestId {
    return switch (value) {
        .integer => |id| .{ .integer = id },
        .string => |id| .{ .string = id },
        .null => .null,
        else => null,
    };
}

fn handleRequestCancellation(
    state: *ServerState,
    alloc: Allocator,
    params: ?[]const u8,
    connection_id: ?u64,
) void {
    const raw = params orelse return;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const value = parsed.value.object.get("requestId") orelse return;
    const requested = requestIdFromValue(value) orelse return;
    if (state.command_host) |host| {
        host.cancelAcpRequest(connection_id, requested);
        return;
    }
    const active = state.active_prompt orelse return;
    const active_id = active.msg.id orelse return;
    if (!requestIdsEqual(active_id, requested)) return;
    runtime.handleCancel(state, true);
}

const InitializeRequest = struct {
    client_fs_read: bool = false,
    client_fs_write: bool = false,
    client_terminal: bool = false,
    client_elicitation: elicitation.Capabilities = .{},
    orchestration: bool = false,
    client_visuals: bool = false,
    client_kitty_graphics: bool = false,
    client_sixel: bool = false,
    host_tools: host_tool_runtime.Runtime = .{},
    host_instructions: []u8 = &.{},

    fn deinit(self: *InitializeRequest, alloc: Allocator) void {
        self.host_tools.deinit();
        if (self.host_instructions.len > 0) mem_utils.free(alloc, self.host_instructions);
        self.* = .{};
    }
};

fn parseInitializeRequest(
    alloc: Allocator,
    params: ?[]const u8,
    allow_libreirin: bool,
) !InitializeRequest {
    const raw = params orelse return error.InvalidInitializeParams;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch
        return error.InvalidInitializeParams;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidInitializeParams;

    const version = parsed.value.object.get("protocolVersion") orelse
        return error.InvalidInitializeParams;
    if (version != .integer) return error.InvalidInitializeParams;
    if (version.integer < 0 or version.integer > std.math.maxInt(u16))
        return error.InvalidInitializeParams;

    var request = InitializeRequest{};
    request.orchestration = orchestration.negotiate(parsed.value);
    if (parsed.value.object.get("_meta")) |meta| {
        if (meta == .object) {
            if (meta.object.get("reirin")) |reirin_meta| {
                if (reirin_meta == .object) {
                    if (reirin_meta.object.get("capabilities")) |caps| {
                        if (caps == .array) {
                            for (caps.array.items) |cap| {
                                if (cap != .string) continue;
                                if (std.mem.eql(u8, cap.string, "visuals")) {
                                    request.client_visuals = true;
                                } else if (std.mem.eql(u8, cap.string, "kitty_graphics")) {
                                    request.client_kitty_graphics = true;
                                } else if (std.mem.eql(u8, cap.string, "sixel")) {
                                    request.client_sixel = true;
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    const capabilities = parsed.value.object.get("clientCapabilities") orelse
        return request;
    if (capabilities != .object) return request;
    if (capabilities.object.get("fs")) |fs| {
        if (fs == .object) {
            if (fs.object.get("readTextFile")) |value| {
                request.client_fs_read = value == .bool and value.bool;
            }
            if (fs.object.get("writeTextFile")) |value| {
                request.client_fs_write = value == .bool and value.bool;
            }
        }
    }
    if (capabilities.object.get("terminal")) |value| {
        request.client_terminal = value == .bool and value.bool;
    }
    request.client_elicitation = elicitation.parseAcpCapabilities(capabilities);
    if (allow_libreirin) {
        if (capabilities.object.get("libreirin")) |libreirin| {
            if (libreirin != .object) return error.InvalidInitializeParams;
            request.host_tools = try host_tool_runtime.Runtime.initWithProviderRegistry(
                alloc,
                libreirin.object.get("tools"),
                libreirin_provider_tool_registry,
            );
            errdefer request.host_tools.deinit();
            for (request.host_tools.tools) |tool| {
                if (request.orchestration and std.mem.eql(u8, tool.name, "finish"))
                    return error.InvalidInitializeParams;
            }
            if (libreirin.object.get("instructions")) |instructions| {
                if (instructions != .string or instructions.string.len > 64 * 1024) {
                    return error.InvalidInitializeParams;
                }
                request.host_instructions = try mem_utils.dupe(alloc, instructions.string);
            }
        }
    }
    return request;
}

/// Validates standard ACP initialization without admitting private native tools.
pub fn negotiateClientCapabilities(alloc: Allocator, params: ?[]const u8) !runtime.ClientCapabilities {
    var request = try parseInitializeRequest(alloc, params, false);
    defer request.deinit(alloc);
    return .{
        .fs_read = request.client_fs_read,
        .fs_write = request.client_fs_write,
        .terminal = request.client_terminal,
        .elicitation = request.client_elicitation,
        .orchestration = request.orchestration,
        .visuals = request.client_visuals,
        .kitty_graphics = request.client_kitty_graphics,
        .sixel = request.client_sixel,
    };
}

test "ACP host tools cannot shadow reserved finish tool name" {
    const alloc = std.testing.allocator;
    const finish = "{\"protocolVersion\":1,\"clientCapabilities\":{\"libreirin\":{\"orchestration\":{\"version\":1},\"tools\":[{\"name\":\"finish\",\"description\":\"host collision\",\"inputSchema\":{\"type\":\"object\"}}]}}}";
    try std.testing.expectError(error.InvalidInitializeParams, parseInitializeRequest(alloc, finish, true));
    var native = try parseInitializeRequest(alloc, finish, false);
    defer native.deinit(alloc);
    try std.testing.expect(native.orchestration);
    try std.testing.expectEqual(@as(usize, 0), native.host_tools.tools.len);
}

test "ACP host roots expose finish only with orchestration" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |enabled| {
        var request = try parseInitializeRequest(alloc, "{\"protocolVersion\":1,\"clientCapabilities\":{\"libreirin\":{\"tools\":[{\"name\":\"fixture_echo\",\"description\":\"echo fixture\",\"inputSchema\":{\"type\":\"object\"}}]}}}", true);
        defer request.deinit(alloc);
        var state = ServerState{
            .alloc = alloc,
            .cfg = undefined,
            .writer = jsonrpc.Writer.init(),
            .orchestration = enabled,
            .host_tools = request.host_tools,
        };
        request.host_tools = .{};
        defer state.host_tools.deinit();
        defer if (state.composed_host_tools.len > 0) alloc.free(state.composed_host_tools);
        defer if (state.composed_host_tool_order.len > 0) alloc.free(state.composed_host_tool_order);
        try runtime.configureHostToolSet(&state);
        const tools = runtime.hostToolSet(&state, enabled);
        try std.testing.expect(tools.registry.lookup("fixture_echo") != null);
        try std.testing.expectEqual(enabled, tools.registry.lookup("finish") != null);
    }
}

test "ACP initialize owns libreirin tools and instructions only for libreirin hosts" {
    const alloc = std.testing.allocator;
    var request = try parseInitializeRequest(
        alloc,
        \\{"protocolVersion":1,"clientCapabilities":{"libreirin":{"tools":[{"name":"lookup","description":"Lookup","inputSchema":{"type":"object"}}],"instructions":"Be concise."}}}
    ,
        true,
    );
    defer request.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), request.host_tools.tools.len);
    try std.testing.expectEqualStrings("lookup", request.host_tools.tools[0].name);
    try std.testing.expectEqualStrings("Be concise.", request.host_instructions);

    var ordinary = try parseInitializeRequest(
        alloc,
        \\{"protocolVersion":1,"clientCapabilities":{"libreirin":"ignored"}}
    ,
        false,
    );
    defer ordinary.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), ordinary.host_tools.tools.len);
    try std.testing.expectEqual(@as(usize, 0), ordinary.host_instructions.len);
}

test "ACP notifications with absent id are not response targets" {
    const alloc = std.testing.allocator;
    var notification = try jsonrpc.parseMessage(
        alloc,
        "{\"jsonrpc\":\"2.0\",\"method\":\"unknown/notification\",\"params\":{}}",
    );
    defer jsonrpc.freeMessage(alloc, &notification);
    try std.testing.expect(!shouldRespondToMessage(&notification));

    var null_id_request = try jsonrpc.parseMessage(
        alloc,
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"unknown/request\",\"params\":{}}",
    );
    defer jsonrpc.freeMessage(alloc, &null_id_request);
    try std.testing.expect(shouldRespondToMessage(&null_id_request));
}

test "ACP initialize request validation requires a uint16 protocol version" {
    const alloc = std.testing.allocator;
    const valid = try parseInitializeRequest(
        alloc,
        "{\"protocolVersion\":1,\"clientCapabilities\":{\"fs\":{\"readTextFile\":true},\"terminal\":true}}",
        false,
    );
    try std.testing.expect(valid.client_fs_read);
    try std.testing.expect(!valid.client_fs_write);
    try std.testing.expect(valid.client_terminal);

    _ = try parseInitializeRequest(alloc, "{\"protocolVersion\":0}", false);
    _ = try parseInitializeRequest(alloc, "{\"protocolVersion\":2}", false);
    _ = try parseInitializeRequest(alloc, "{\"protocolVersion\":65535}", false);

    const cases = [_]struct {
        params: ?[]const u8,
        expected: anyerror,
    }{
        .{ .params = null, .expected = error.InvalidInitializeParams },
        .{ .params = "{}", .expected = error.InvalidInitializeParams },
        .{ .params = "[]", .expected = error.InvalidInitializeParams },
        .{ .params = "{\"protocolVersion\":\"one\"}", .expected = error.InvalidInitializeParams },
        .{ .params = "{\"protocolVersion\":-1}", .expected = error.InvalidInitializeParams },
        .{ .params = "{\"protocolVersion\":70000}", .expected = error.InvalidInitializeParams },
    };
    for (cases) |case| {
        try std.testing.expectError(
            case.expected,
            parseInitializeRequest(alloc, case.params, false),
        );
    }
}

test "ACP permission responses map canonical option ids" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { json: []const u8, expected: types.ToolPermissionDecision }{
        .{ .json = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_once\"}}", .expected = .once },
        .{ .json = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_always\"}}", .expected = .always },
        .{ .json = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"reject_once\"}}", .expected = .deny },
        .{ .json = "{\"outcome\":{\"outcome\":\"cancelled\"}}", .expected = .deny },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, try permissionDecisionForResponse(alloc, case.json));
    }
    const malformed_cases = [_][]const u8{
        "{\"outcome\":{\"outcome\":\"selected\"}}",
        "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_forever\"}}",
        "{\"outcome\":{\"outcome\":\"granted\"}}",
        "{\"outcome\":\"selected\"}",
        "{}",
        "[]",
    };
    for (malformed_cases) |json| {
        try std.testing.expectEqual(types.ToolPermissionDecision.deny, try permissionDecisionForResponse(alloc, json));
    }
}

test "ACP outbound waiters resolve to deny on cancellation" {
    const Capture = struct {
        saw_request_cancellation: bool = false,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, frame, "\"method\":\"$/cancel_request\"") != null and
                std.mem.find(u8, frame, "\"requestId\":3") != null)
            {
                self.saw_request_cancellation = true;
            }
        }
    };
    var capture = Capture{};
    var state = ServerState{
        .alloc = std.testing.allocator,
        .cfg = undefined,
        .writer = jsonrpc.Writer.initCallback(&capture, Capture.write),
    };
    defer state.pending_outbound.deinit(state.alloc);

    const id = runtime.beginPermissionRequest(&state, null) orelse return error.TestExpectedEqual;
    const concurrent = runtime.beginPermissionRequest(&state, null) orelse return error.TestExpectedEqual;

    runtime.cancelRuntime(&state);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, runtime.awaitPermissionDecision(&state, id));
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, runtime.awaitPermissionDecision(&state, concurrent));
    try std.testing.expectEqual(@as(usize, 0), state.pending_outbound.count());

    const second = runtime.beginPermissionRequest(&state, null) orelse return error.TestExpectedEqual;
    try std.testing.expect(second != id);
    runtime.cancelOutboundRequest(&state, second);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, runtime.awaitPermissionDecision(&state, second));
    try std.testing.expect(capture.saw_request_cancellation);
}

test "ACP outbound responses correlate out of order and ignore unknown ids" {
    const alloc = std.testing.allocator;
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.init(),
    };
    defer state.pending_outbound.deinit(alloc);

    const first = (try runtime.beginOutboundRequest(&state, .elicitation, null)).?;
    const second = (try runtime.beginOutboundRequest(&state, .elicitation, null)).?;
    var responses = [_]jsonrpc.Message{
        .{ .id = .{ .integer = @intCast(second) }, .result_raw = "{\"action\":\"decline\"}" },
        .{ .id = .{ .integer = 9999 }, .result_raw = "{\"action\":\"accept\"}" },
        .{ .id = .{ .integer = @intCast(first) }, .result_raw = "{\"action\":\"cancel\"}" },
        .{ .id = .{ .integer = @intCast(second) }, .result_raw = "{\"action\":\"accept\"}" },
    };
    for (&responses) |*response| try dispatchMessage(&state, response);

    var second_response = runtime.awaitOutboundResponse(&state, second, .elicitation).?;
    defer second_response.deinit(alloc);
    try std.testing.expectEqualStrings("{\"action\":\"decline\"}", second_response.result_json.?);
    var first_response = runtime.awaitOutboundResponse(&state, first, .elicitation).?;
    defer first_response.deinit(alloc);
    try std.testing.expectEqualStrings("{\"action\":\"cancel\"}", first_response.result_json.?);
    try std.testing.expectEqual(@as(usize, 0), state.pending_outbound.count());
}

fn permissionDecisionForResponse(alloc: Allocator, result_json: []const u8) !types.ToolPermissionDecision {
    var state = ServerState{ .alloc = alloc, .cfg = undefined, .writer = jsonrpc.Writer.init() };
    defer state.pending_outbound.deinit(alloc);
    const id = runtime.beginPermissionRequest(&state, null) orelse return error.TestExpectedEqual;
    var response = jsonrpc.Message{ .id = .{ .integer = @intCast(id) }, .result_raw = @constCast(result_json) };
    try dispatchMessage(&state, &response);
    return runtime.awaitPermissionDecision(&state, id);
}

fn handleInitialize(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    if (state.initialized) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Already initialized",
        });
    }

    var request = parseInitializeRequest(
        alloc,
        msg.params_raw,
        state.cfg.minimal_kernel,
    ) catch {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid initialize params",
        });
    };
    defer request.deinit(alloc);
    if (try runtime.initializeRuntime(state)) |failure| {
        var rejection = failure;
        defer rejection.deinit(alloc);
        return state.writer.writeError(alloc, msg.id, rejection.rpc_error);
    }

    state.client_fs_read = request.client_fs_read;
    state.client_fs_write = request.client_fs_write;
    state.client_terminal = request.client_terminal;
    state.client_elicitation = request.client_elicitation;
    state.orchestration = request.orchestration;
    state.client_visuals = request.client_visuals;
    state.client_kitty_graphics = request.client_kitty_graphics;
    state.client_sixel = request.client_sixel;
    state.host_tools.deinit();
    state.host_tools = request.host_tools;
    request.host_tools = .{};
    if (state.host_instructions.len > 0) mem_utils.free(alloc, state.host_instructions);
    state.host_instructions = request.host_instructions;
    request.host_instructions = &.{};
    try runtime.configureHostToolSet(state);
    telemetry.log(.info, "acp", .{}, "libreirin host capabilities tools={d} instructions_bytes={d}", .{
        state.host_tools.tools.len,
        state.host_instructions.len,
    });
    state.initialized = true;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try acp_types.writeInitializeResponseWithOrchestration(&out.writer, !host_target.is_wasm, state.orchestration);
    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
}

/// In-process ACP is reserved for the restricted NAPI/WASM product profile.
/// Native stdio ACP is owned by the daemon bridge, not this engine adapter.
pub fn runRestrictedWithTransport(
    alloc: Allocator,
    cfg: runtime.Config,
    reader_value: jsonrpc.Reader,
    writer_value: jsonrpc.Writer,
) !void {
    if (!cfg.minimal_kernel) return error.RestrictedProfileRequired;
    if (cfg.log_file) |path| {
        const workspace_root = cfg.workspace_root_override orelse ".";
        const absolute_workspace = if (std.fs.path.isAbsolute(workspace_root)) null else try io_mod.realpathAlloc(alloc, workspace_root);
        defer if (absolute_workspace) |absolute| alloc.free(absolute);
        const resolved_path = try std.fs.path.resolve(alloc, &.{ absolute_workspace orelse workspace_root, path });
        defer alloc.free(resolved_path);
        telemetry.setLogPath(resolved_path);
    }

    var state = runtime.runtimeState(alloc, cfg, writer_value);
    defer state.deinit();
    // Release any prompt thread parked on a pending approval before
    // state.deinit() joins it, or shutdown deadlocks.
    defer runtime.handleCancel(&state, false);
    try runtime.prepareRuntime(&state);

    var reader = reader_value;
    while (!state.terminate_connection) {
        runtime.reapActivePrompt(&state, false);
        const line_result = try reader.readLine(alloc);
        if (line_result == null) break;
        const line = switch (line_result.?) {
            .overflow => {
                try state.writer.writeError(alloc, null, .{
                    .code = ErrorCode.request_frame_too_large,
                    .message = "Request frame too large",
                });
                continue;
            },
            .line => |value| value,
        };
        defer mem_utils.free(alloc, line);

        var msg = jsonrpc.parseMessage(alloc, line) catch |err| {
            const code = switch (err) {
                error.ParseError => ErrorCode.parse_error,
                else => ErrorCode.invalid_request,
            };
            try state.writer.writeError(alloc, null, .{ .code = code, .message = "Parse error" });
            continue;
        };
        defer jsonrpc.freeMessage(alloc, &msg);

        if (msg.isResponse()) {
            handleClientResponse(&state, alloc, &msg, null);
            continue;
        }

        if (!shouldRespondToMessage(&msg)) {
            dispatchNotification(&state, alloc, &msg, null);
            if (state.terminate_connection) break;
            continue;
        }

        dispatch(&state, alloc, &msg, null, runtime.ClientCapabilities.fromRuntime(&state)) catch |err| {
            const auth_notice = auth_runtime.preparationFailureNotice(err);
            try state.writer.writeError(alloc, msg.id, .{
                .code = if (auth_notice != null) ErrorCode.invalid_request else ErrorCode.internal_error,
                .message = auth_notice orelse @errorName(err),
            });
        };
        if (state.terminate_connection) break;
    }
}

/// Restricted hosts whose platform Reader/Writer are supplied by their embedding.
pub fn runRestricted(alloc: Allocator, cfg: runtime.Config) !void {
    return runRestrictedWithTransport(alloc, cfg, jsonrpc.Reader.init(), jsonrpc.Writer.init());
}

test "ACP initialize dispatch rejects invalid and repeated requests and ignores initialize notifications" {
    const Capture = struct {
        bytes: std.ArrayList(u8) = .empty,
        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try self.bytes.appendSlice(std.testing.allocator, frame);
        }
    };
    const alloc = std.testing.allocator;
    var capture = Capture{};
    defer capture.bytes.deinit(alloc);
    var state = ServerState{ .alloc = alloc, .cfg = @import("host.zig").defaultConfig(), .writer = jsonrpc.Writer.initCallback(&capture, Capture.write) };
    var notification = jsonrpc.Message{ .method = "initialize", .params_raw = "{}" };
    try dispatchMessage(&state, &notification);
    try std.testing.expectEqual(@as(usize, 0), capture.bytes.items.len);
    try std.testing.expect(!state.initialized);

    var invalid = jsonrpc.Message{ .id = .{ .integer = 1 }, .method = "initialize", .params_raw = "{}" };
    try dispatchMessage(&state, &invalid);
    const rejected = try std.json.parseFromSlice(std.json.Value, alloc, capture.bytes.items, .{});
    defer rejected.deinit();
    try std.testing.expectEqual(ErrorCode.invalid_params, rejected.value.object.get("error").?.object.get("code").?.integer);
    try std.testing.expect(!state.initialized);
    capture.bytes.clearRetainingCapacity();

    state.initialized = true;
    state.client_fs_read = true;
    state.orchestration = true;
    var repeated = jsonrpc.Message{ .id = .{ .integer = 2 }, .method = "initialize", .params_raw = "{\"protocolVersion\":1}" };
    try dispatchMessage(&state, &repeated);
    const already = try std.json.parseFromSlice(std.json.Value, alloc, capture.bytes.items, .{});
    defer already.deinit();
    try std.testing.expectEqual(ErrorCode.invalid_request, already.value.object.get("error").?.object.get("code").?.integer);
    try std.testing.expectEqualStrings("Already initialized", already.value.object.get("error").?.object.get("message").?.string);
    try std.testing.expect(state.client_fs_read and state.orchestration);
}

test "ACP hosted outbound responses and cancellation retain their originating connection" {
    const Capture = struct {
        cancellations: usize = 0,
        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.find(u8, frame, "\"method\":\"$/cancel_request\"") != null) self.cancellations += 1;
        }
    };
    const alloc = std.testing.allocator;
    var fallback = Capture{};
    var first_client = Capture{};
    var second_client = Capture{};
    var ids: std.atomic.Value(u64) = .init(1);
    var state = ServerState{ .alloc = alloc, .cfg = undefined, .writer = jsonrpc.Writer.initCallback(&fallback, Capture.write), .outbound_request_ids = &ids };
    defer state.pending_outbound.deinit(alloc);
    var first_writer = jsonrpc.Writer.initCallback(&first_client, Capture.write);
    var second_writer = jsonrpc.Writer.initCallback(&second_client, Capture.write);
    const first = (try runtime.beginOutboundRequest(&state, .elicitation, .{ .connection_id = 71, .writer = &first_writer })).?;
    const second = (try runtime.beginOutboundRequest(&state, .elicitation, .{ .connection_id = 72, .writer = &second_writer })).?;
    var response = jsonrpc.Message{ .id = .{ .integer = @intCast(second) }, .result_raw = "{\"action\":\"accept\"}" };
    try dispatchForClient(&state, &response, 71, .{});
    try std.testing.expect(state.pending_outbound.get(second).?.response == null);
    response.id = .{ .string = "2" };
    try dispatchForClient(&state, &response, 72, .{});
    try std.testing.expect(state.pending_outbound.get(second).?.response == null);
    response.id = .{ .integer = @intCast(second) };
    try dispatchForClient(&state, &response, 72, .{});
    response.result_raw = "{\"action\":\"decline\"}";
    try dispatchForClient(&state, &response, 72, .{});
    runtime.cancelClientOutbound(&state, 71, true);
    var first_response = runtime.awaitOutboundResponse(&state, first, .elicitation).?;
    defer first_response.deinit(alloc);
    try std.testing.expect(first_response.cancelled);
    var second_response = runtime.awaitOutboundResponse(&state, second, .elicitation).?;
    defer second_response.deinit(alloc);
    try std.testing.expectEqualStrings("{\"action\":\"accept\"}", second_response.result_json.?);
    try std.testing.expectEqual(@as(usize, 1), first_client.cancellations);
    try std.testing.expectEqual(@as(usize, 0), second_client.cancellations);
    try std.testing.expectEqual(@as(usize, 0), fallback.cancellations);
    try std.testing.expectEqual(@as(usize, 0), state.pending_outbound.count());
}
