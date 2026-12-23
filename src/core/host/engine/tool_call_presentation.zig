const std = @import("std");
const acp_types = @import("types.zig");
const server = @import("runtime.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const tool_presentation = @import("../../tooling/tool_presentation.zig");
const tool_result_errors = @import("../../tooling/tool_result_errors.zig");
const tool_set_contract = @import("../../tooling/tool_set.zig");
const text_utils = @import("../../shared/text_utils.zig");
const telemetry = @import("../../telemetry/telemetry.zig");
const builtin_tools = @import("../../../builtins/tools.zig");
const browser_workspace_tools = @import("../../../builtins/browser_workspace_tools.zig");
const host_target = @import("../../hosts/target.zig");
const types = @import("../../shared/types.zig");
const i18n = @import("../../i18n/i18n.zig");
const localized = @import("../../i18n/localized_text.zig");
const tool_args = @import("../../tooling/tool_args.zig");
const runtime_tool_presentation = @import("../../agent/runtime/tool_presentation.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;

/// Maps an internal tool name to the public ACP-facing name.
pub fn acpToolName(tool_name: []const u8) []const u8 {
    return if (tool_presentation.isProviderSearchAlias(tool_name)) "web_search" else tool_name;
}

pub fn mapToolKind(tool_name: []const u8) acp_types.ToolCallKind {
    if (tool_presentation.isProviderSearchAlias(tool_name)) return .search;
    if (std.mem.eql(u8, tool_name, "glob_files")) return .read;
    if (std.mem.eql(u8, tool_name, "grep_files")) return .search;
    if (std.mem.eql(u8, tool_name, "read_file")) return .read;
    if (std.mem.eql(u8, tool_name, "web_fetch")) return .fetch;
    if (std.mem.eql(u8, tool_name, "web_search")) return .search;
    if (std.mem.eql(u8, tool_name, "shinu")) return .execute;
    if (std.mem.eql(u8, tool_name, "rank")) return .search;
    if (std.mem.eql(u8, tool_name, "write_file")) return .edit;
    if (std.mem.eql(u8, tool_name, "edit_file")) return .edit;
    if (std.mem.eql(u8, tool_name, "shell")) return .execute;
    return .other;
}

pub fn describeToolTitle(registry: tool_dispatch.Registry, arena: Allocator, locale: i18n.Locale, call: ToolCall) ![]const u8 {
    if (registry.lookup(call.name) != null) {
        if (try tool_presentation.formatSubagentPlainAction(arena, locale, call, .identity)) |title| return title;
    }
    if (tool_presentation.isProviderSearchAlias(call.name)) {
        return tool_presentation.formatPlainAction(arena, .{
            .locale = locale,
            .tool_registry = registry,
            .call = call,
        });
    }
    if (tool_dispatch.toolCallPresentation(arena, registry, call)) |presentation| {
        return std.fmt.allocPrint(arena, "{s}", .{tool_presentation.staticLabel(locale, presentation.action_label)});
    }
    return std.fmt.allocPrint(arena, "{s}", .{call.name});
}
/// Bounded semantic wording for all interactive clients. Raw arguments and
/// results remain exclusively in lazy block detail, not these display fields.
pub const BlockPresentation = struct {
    title: localized.LocalizedText,
    summary: ?localized.LocalizedText = null,
    activity_kind: ?types.ToolActivityKind = null,
    terminal_action: ?enum { run, interact, stop } = null,
    command: ?[]const u8 = null,
    process: ?Process = null,
    subagent: ?Subagent = null,

    pub const Subagent = struct {
        name: localized.LocalizedText,
        action: enum { run, message },
        outcome: enum { running, completed, background, failed, cancelled, not_executed },
    };

    pub const Process = struct {
        kind: enum { exit_code, signal, timed_out, output_capture_failed },
        code: ?i64 = null,

        pub fn jsonStringify(self: Process, writer: *std.json.Stringify) !void {
            try writer.beginObject();
            try writer.objectField("kind");
            try writer.write(self.kind);
            if (self.code) |code| {
                try writer.objectField("code");
                try writer.write(code);
            }
            try writer.endObject();
        }
    };

    pub fn jsonStringify(self: BlockPresentation, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (std.meta.fields(BlockPresentation)) |field| {
            const value = @field(self, field.name);
            if (@typeInfo(field.type) == .optional) {
                if (value) |present| {
                    try writer.objectField(field.name);
                    try writer.write(present);
                }
            } else {
                try writer.objectField(field.name);
                try writer.write(value);
            }
        }
        try writer.endObject();
    }
};

pub const BlockState = enum { active, completed, failed, denied, cancelled, deferred };
pub const BlockProjection = struct { presentation: BlockPresentation, completed_title: localized.LocalizedText };

/// Recognizes only trusted registry metadata, never tool arguments or output.
fn semanticLabel(english: []const u8) localized.LocalizedText {
    inline for (comptime std.meta.tags(i18n.tools.Msg)) |key| {
        if (std.mem.eql(u8, english, comptime i18n.tools.text(.en, key))) return localized.text(.tools, @tagName(key));
    }
    return .{ .literal = english };
}

/// Dynamic MCP tools are not in the registry; their names carry the `mcp_`
/// namespace that `mcp/tool_names.zig` assigns to every discovered tool.
fn isDynamicMcpName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "mcp_");
}

/// The server's own failure text for a failed dynamic MCP row, flattened to
/// one masked terminal-safe line ("Failed <tool>: <detail>"). Null for other
/// tools or an empty result. Arena-backed.
pub fn mcpFailureDetail(alloc: Allocator, tool_name: []const u8, output: []const u8) !?[]const u8 {
    if (!isDynamicMcpName(tool_name) or output.len == 0) return null;
    const detail = try runtime_tool_presentation.mcpFailureEnvelopeText(alloc, output) orelse output;
    const encoded = try text_utils.encodeTerminalSafeInline(alloc, try text_utils.maskSecrets(alloc, detail), 256);
    return if (encoded.bytes.len == 0) null else encoded.bytes;
}

/// Returns arena-backed display data. The transcript clones any borrowed call
/// identity before releasing the worker event; raw arguments are never returned.
pub fn blockPresentation(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
    state: BlockState,
    output: ?[]const u8,
    display_target: ?[]const u8,
    run_ordinal: u32,
    process: ?types.CommandProcessPresentation,
) !BlockProjection {
    var scratch_state: std.heap.ArenaAllocator = .init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const provider_search = tool_presentation.isProviderSearchAlias(call.name);
    var result: BlockPresentation = .{ .title = if (provider_search) localized.text(.tools, "searching") else .{ .literal = acpToolName(call.name) }, .activity_kind = if (provider_search) .read else tool_dispatch.toolActivityKind(registry, call.name) };
    const outer = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => blk: {
            const tool = registry.lookup(call.name) orelse break :blk .{ .presentation = result, .completed_title = if (provider_search) localized.text(.tools, "searched") else result.title };
            result.title = semanticLabel(tool.action_label);
            break :blk .{ .presentation = result, .completed_title = semanticLabel(tool.completed_action_label) };
        },
    };
    const args = if (outer.get("request")) |request| switch (request) {
        .object => |object| object,
        else => outer,
    } else outer;
    if (try tool_presentation.subagentRequest(scratch, call)) |request| {
        const outcome = if (output) |bytes| try tool_presentation.subagentOutcome(scratch, .en, bytes, state == .completed) else null;
        const row_state: tool_presentation.SubagentRowState = if (outcome) |settled| switch (settled.state) {
            .running => .done,
            else => settled.state,
        } else if (state == .active) .running else if (state == .completed) .done else if (state == .cancelled) .cancelled else .failed;
        const name: localized.LocalizedText = if (request.agent) |name| .{ .literal = name } else try localized.withTerminal(scratch, localized.text(.output, "helper"), if (run_ordinal > 0) try localized.formatTuple(scratch, .tools, "agent_number", .{run_ordinal}) else localized.text(.tools, "agent"));
        result.title = try name.clone(alloc);
        result.subagent = .{ .name = result.title, .action = if (request.agent != null) .message else .run, .outcome = if (outcome != null and outcome.?.state == .running) .background else switch (row_state) {
            .running => .running,
            .done => .completed,
            .failed => .failed,
            .cancelled => .cancelled,
        } };
        if (outcome) |settled| {
            if (request.agent != null) {
                if (settled.delivery) |delivery| result.title = try localized.formatTuple(alloc, .tools, "agent_feedback", .{ result.subagent.?.name, localized.text(.tools, @tagName(delivery)) });
            }
        }
        const reason = if (outcome) |settled| settled.reason else "";
        const reason_text = [_]localized.LocalizedText{ .{ .literal = "  " }, .{ .literal = reason } };
        const tail: localized.LocalizedText = if (outcome != null and outcome.?.state == .running) backgroundSuffix() else if (reason.len != 0) .{ .concat = &reason_text } else .{ .literal = "" };
        result.summary = try (localized.LocalizedText{ .concat = &.{ .{ .literal = request.preview }, tail } }).clone(alloc);
        return .{ .presentation = result, .completed_title = result.title };
    }
    if (try tool_presentation.subagentAction(alloc, .en, call, .identity)) |action| {
        result.title = .{ .literal = action.label };
        result.summary = .{ .literal = action.detail };
        return .{ .presentation = result, .completed_title = result.title };
    }
    const spec = registry.lookup(call.name);
    const metadata = if (spec) |tool| tool_dispatch.presentationForArgs(tool.*, args) else null;
    if (metadata) |value| result.activity_kind = value.activity_kind;
    const action = tool_args.optionalStringArg(args, "action");
    if (std.mem.eql(u8, call.name, "shell")) {
        if (action) |value| result.terminal_action = std.meta.stringToEnum(@typeInfo(@TypeOf(result.terminal_action)).optional.child, value);
    }
    const dynamic_mcp = spec == null and isDynamicMcpName(call.name);
    const label = if (metadata) |value| if (state == .completed) value.completed_action_label else value.action_label else if (tool_presentation.isProviderSearchAlias(call.name)) if (state == .completed) "Searched" else "Searching" else if (result.terminal_action == .run) if (state == .completed) "Ran" else "Running" else if (dynamic_mcp) if (state == .completed) "Ran MCP" else "Running MCP" else call.name;
    const completed_label = if (metadata) |value| value.completed_action_label else if (tool_presentation.isProviderSearchAlias(call.name)) "Searched" else if (result.terminal_action == .run) "Ran" else if (dynamic_mcp) "Ran MCP" else call.name;
    result.title = switch (state) {
        .failed => localized.text(.tools, "failed_label"),
        .denied => localized.text(.tools, "denied_label"),
        .cancelled => localized.text(.tools, "cancelled_label"),
        .deferred => localized.text(.tools, "runtime_deferred"),
        else => semanticLabel(label),
    };
    const raw_target = display_target orelse if (metadata) |value| tool_presentation.resolvedSkillName(call, value) orelse tool_dispatch.presentationLabelValue(value, args) orelse value.label_arg_default else if (tool_presentation.isProviderSearchAlias(call.name)) tool_args.optionalStringArg(args, "query") orelse "web" else if (result.terminal_action == .run) tool_args.optionalStringArg(args, "command") orelse "command" else call.name;
    var target = raw_target;
    // A projected command is already one terminal-safe line; keep its exact
    // spacing as main's row does instead of flattening whitespace runs again.
    var projected_command = false;
    if (result.terminal_action != null) {
        if (try tool_presentation.formatRunCommandDetailBounded(scratch, raw_target, workspace_root, tool_presentation.max_run_command_reflow_bytes)) |projected| {
            target = projected;
            projected_command = true;
        }
        result.command = (if (projected_command) try text_utils.encodeTerminalSafe(alloc, target, tool_presentation.max_run_command_reflow_bytes) else try text_utils.encodeTerminalSafeInline(alloc, target, tool_presentation.max_run_command_reflow_bytes)).bytes;
    } else if (tool_presentation.isProviderSearchAlias(call.name) or (spec != null and spec.?.executor_kind == .web_search)) {
        target = try tool_presentation.formatWebSearchActionDetail(scratch, .en, args);
    } else if (spec != null and spec.?.executor_kind == .visual) {
        target = tool_args.optionalStringArg(args, "title") orelse tool_args.optionalStringArg(args, "visual_id") orelse "visual";
    }
    // A path keeps its line breaks as visible escapes, like the file approval, so a
    // hostile name cannot pass for a different path once flattened to one line.
    const path_target = metadata != null and metadata.?.label_arg_kind == .path;
    result.summary = .{ .literal = (if (path_target or projected_command) try text_utils.encodeTerminalSafe(alloc, target, 4096) else try text_utils.encodeTerminalSafeInline(alloc, target, 4096)).bytes };
    if (process) |value| result.process = switch (value) {
        .exit_code => |code| .{ .kind = .exit_code, .code = code },
        .signal => |signal| .{ .kind = .signal, .code = signal },
        .timed_out => .{ .kind = .timed_out },
        .output_capture_failed => .{ .kind = .output_capture_failed },
    };
    return .{ .presentation = result, .completed_title = semanticLabel(completed_label) };
}

pub fn backgroundSuffix() localized.LocalizedText {
    return comptime localized.forPresentation(&.{
        .{ .literal = "" },
        .{ .concat = &.{ .{ .literal = "  " }, localized.text(.tools, "started_in_background") } },
    });
}

pub fn activeToolSet(state: *const server.ServerState, orchestration_enabled: bool) tool_set_contract.ToolSet {
    if (state.host_tools.tools.len > 0) return server.hostToolSet(state, orchestration_enabled);
    if (state.cfg.browser_terminal) return browser_workspace_tools.selectToolSet(false, state.cfg.workspace_host != null);
    if (comptime host_target.is_wasm) return server.hostToolSet(state, orchestration_enabled);
    if (state.cfg.allow_native_tools) return builtin_tools.advertisement_set;
    return server.hostToolSet(state, orchestration_enabled);
}

pub fn activeToolRegistry(state: *const server.ServerState) tool_dispatch.Registry {
    return activeToolSet(state, state.orchestration).registry;
}

/// Applies the live path's tool_call_update content contract: unsafe bytes are
/// replaced with a notice, permission-denied and review-held failures keep
/// their full text, and everything else is clipped to the 200-byte preview.
pub fn toolUpdateContentText(locale: i18n.Locale, is_failure: bool, output: []const u8) Allocator.Error![]const u8 {
    if (!text_utils.isModelSafeText(output)) {
        telemetry.log(
            .warn,
            "acp",
            .{},
            "tool update omitted binary or non-utf8 output bytes={d}",
            .{output.len},
        );
        return i18n.acp.text(locale, .unsafe_tool_output);
    }
    if (is_failure and
        (try tool_result_errors.isToolPermissionDeniedOutput(output) or
            try tool_result_errors.isToolReviewHeldOutput(output)))
    {
        return output;
    }
    return text_utils.utf8PrefixByBytes(output, 200);
}

test "restricted terminal workspace projects only browser shell and evidence" {
    const restricted = @import("../restricted.zig");
    const workspace = @import("../../hosts/js_host_workspace.zig");
    const Boundary = struct {
        fn execute(_: Allocator, _: []const u8, _: []const u8, _: u32) @typeInfo(@typeInfo(@FieldType(workspace.Executor, "execute_fn")).pointer.child).@"fn".return_type.? {
            return error.WorkspaceUnavailable;
        }
    };
    const info: workspace.Info = undefined;
    var state: server.ServerState = .{
        .alloc = std.testing.allocator,
        .cfg = restricted.config(.{ .providers = .{}, .browser_terminal = true }),
        .writer = undefined,
    };
    const without_workspace = activeToolSet(&state, false);
    try std.testing.expect(without_workspace.registry.lookup("shell") == null);
    try std.testing.expectEqual(@as(usize, 0), without_workspace.order.len);
    state.cfg.workspace_host = .{ .info = &info, .executor = .{ .execute_fn = Boundary.execute } };
    const selected = activeToolSet(&state, false);
    try std.testing.expectEqual(@as(usize, 1), selected.order.len);
    try std.testing.expectEqualStrings("shell", selected.order[0]);
    const shell = selected.registry.lookup("shell").?;
    try std.testing.expectEqual(.workspace_clean, shell.captured_command_host);
    try std.testing.expectEqualStrings("action", shell.model_schema.input_schema.required[0]);
    try std.testing.expectEqualStrings("command", shell.model_schema.input_schema.required[1]);
    for ([_][]const u8{ "read_file", "write_file", "edit_file", "web_fetch", "subagent" }) |name| {
        try std.testing.expect(selected.registry.lookup(name) == null);
    }
    try std.testing.expect(!state.cfg.allow_native_tools);
}

test "restricted SDK file capabilities keep host dispatch instead of native implementations" {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, "[{\"name\":\"read_file\",\"description\":\"Read supplied workspace\",\"inputSchema\":{\"type\":\"object\"}}]", .{});
    defer parsed.deinit();
    var state: server.ServerState = .{
        .alloc = alloc,
        .cfg = @import("../restricted.zig").config(.{ .providers = .{} }),
        .writer = undefined,
    };
    state.host_tools = try @import("../../tooling/host_tool_runtime.zig").Runtime.initWithProviderRegistry(alloc, parsed.value, .{});
    defer state.host_tools.deinit();
    try server.configureHostToolSet(&state);
    defer alloc.free(state.composed_host_tools);
    defer alloc.free(state.composed_host_tool_order);
    const selected = activeToolSet(&state, false);
    try std.testing.expectEqual(.host, selected.registry.lookup("read_file").?.executor_kind);
    try std.testing.expect(selected.registry.lookup("write_file") == null);
    try std.testing.expect(selected.registry.lookup("shell") == null);
}

test "shell run row keeps the command's exact interior spacing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{ .id = "spaced", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"printf '  %s  \\\\n' \\\"A\\\"\\nprintf   B\"}" };
    const projected = try blockPresentation(arena, builtin_tools.registry, "/work", call, .completed, null, null, 0, null);
    try std.testing.expectEqualStrings("printf '  %s  \\n' \"A\" printf   B", projected.presentation.command.?);
    try std.testing.expectEqualStrings("printf '  %s  \\n' \"A\" printf   B", projected.presentation.summary.?.literal);
}
