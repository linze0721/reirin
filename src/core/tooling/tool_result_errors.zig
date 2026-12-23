const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin = @import("builtin");
const auto_classifier = @import("../permissions/auto_classifier.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const DetailValue = union(enum) {
    string: []const u8,
    integer: i64,
    unsigned: u64,
    boolean: bool,
};

pub const Detail = struct {
    name: []const u8,
    value: DetailValue,
};

pub const ExecutionFailure = struct {
    tool_name: []const u8,
    message: []const u8,
    details: []const Detail = &.{},
    suggestion: ?[]const u8 = null,
};

pub const TerminalActionFieldConflict = [2][]const u8;

pub const TerminalActionFieldCorrection = struct {
    action: []const u8,
    invalid_fields: []const []const u8,
    missing_fields: []const []const u8,
    allowed_fields: []const []const u8,
    conflicts: []const TerminalActionFieldConflict,
};

pub const TerminalActionFieldCorrectionView = struct {
    invalid_field_count: usize,
};

const terminal_action_field_error_code = "invalid_action_fields";

pub fn terminalActionFieldCorrectionJson(
    alloc: Allocator,
    correction: TerminalActionFieldCorrection,
) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    out.writer.writeAll("<tool_error type=\"" ++ terminal_action_field_error_code ++ "\" action=\"") catch return error.OutOfMemory;
    writeXmlAttr(&out.writer, correction.action) catch return error.OutOfMemory;
    out.writer.print("\" invalid_count=\"{d}\">\n", .{correction.invalid_fields.len}) catch return error.OutOfMemory;
    if (correction.invalid_fields.len > 0) {
        out.writer.writeAll("invalid_fields: ") catch return error.OutOfMemory;
        writeCsv(&out.writer, correction.invalid_fields) catch return error.OutOfMemory;
        out.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    if (correction.missing_fields.len > 0) {
        out.writer.writeAll("missing_fields: ") catch return error.OutOfMemory;
        writeCsv(&out.writer, correction.missing_fields) catch return error.OutOfMemory;
        out.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    if (correction.allowed_fields.len > 0) {
        out.writer.writeAll("allowed_fields: ") catch return error.OutOfMemory;
        writeCsv(&out.writer, correction.allowed_fields) catch return error.OutOfMemory;
        out.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    if (correction.conflicts.len > 0) {
        out.writer.writeAll("conflicts:") catch return error.OutOfMemory;
        for (correction.conflicts, 0..) |pair, i| {
            if (i > 0) out.writer.writeAll(",") catch return error.OutOfMemory;
            out.writer.print(" {s}+{s}", .{ pair[0], pair[1] }) catch return error.OutOfMemory;
        }
        out.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    out.writer.writeAll("</tool_error>") catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

pub fn inspectTerminalActionFieldCorrection(
    alloc: Allocator,
    output: []const u8,
) Allocator.Error!?TerminalActionFieldCorrectionView {
    if (xmlToolErrorHeader(output)) |header| {
        const typ = xmlAttrValue(header, "type") orelse return null;
        if (std.mem.eql(u8, typ, "invalid_shell_request")) {
            const count_str = xmlAttrValue(header, "count") orelse return null;
            const count = std.fmt.parseInt(usize, count_str, 10) catch return null;
            if (count == 0) return null;
            return .{ .invalid_field_count = count };
        }
        if (std.mem.eql(u8, typ, terminal_action_field_error_code)) {
            const count_str = xmlAttrValue(header, "invalid_count") orelse return null;
            const count = std.fmt.parseInt(usize, count_str, 10) catch return null;
            return .{ .invalid_field_count = count };
        }
        return null;
    }
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        alloc,
        output,
        .{},
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };
    const error_value = switch (root.get("error") orelse return null) {
        .object => |value| value,
        else => return null,
    };
    const code = switch (error_value.get("code") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    if (std.mem.eql(u8, code, "invalid_shell_request")) {
        const executed = error_value.get("executed") orelse return null;
        if (executed != .bool or executed.bool) return null;
        const problems = error_value.get("problems") orelse return null;
        if (problems != .array or problems.array.items.len == 0) return null;
        for (problems.array.items) |problem| {
            if (problem != .string) return null;
        }
        return .{ .invalid_field_count = problems.array.items.len };
    }
    if (!std.mem.eql(u8, code, terminal_action_field_error_code)) return null;
    const action = error_value.get("action") orelse return null;
    if (action != .string) return null;
    const invalid_fields = switch (error_value.get("invalid_fields") orelse return null) {
        .array => |value| value,
        else => return null,
    };
    return .{
        .invalid_field_count = invalid_fields.items.len,
    };
}

pub const ToolOutputClassification = enum {
    structured_tool_execution_failed,
    active_legacy_tool_failure,
    adapter_semantic_failure,
    non_failure,
};

const adapter_semantic_failure_prefixes = [_][]const u8{
    "Unsupported tool:",
    "read_file failed:",
    "edit_file failed:",
    "open_url not supported",
    "failed to open ",
};

pub fn toolPermissionDeniedJson(alloc: Allocator, tool_name: []const u8, reason: types.ToolPermissionDenialReason) Allocator.Error![]u8 {
    switch (reason) {
        .user_denied, .auto_denied, .policy_denied, .permission_required => {},
        .review_caution, .review_evidence_incomplete, .review_unavailable => unreachable,
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    out.writer.writeAll("<tool_error type=\"tool_permission_denied\" tool=\"") catch return error.OutOfMemory;
    writeXmlAttr(&out.writer, tool_name) catch return error.OutOfMemory;
    out.writer.print("\" reason=\"{s}\">\n", .{@tagName(reason)}) catch return error.OutOfMemory;
    writeMaskedText(alloc, &out.writer, permissionDeniedMessage(tool_name, reason)) catch return error.OutOfMemory;
    out.writer.writeAll("\nsuggestion: ") catch return error.OutOfMemory;
    writeMaskedText(alloc, &out.writer, permissionDeniedSuggestion(reason)) catch return error.OutOfMemory;
    out.writer.writeAll("\n</tool_error>") catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

pub fn toolReviewHeldJson(
    alloc: Allocator,
    tool_name: []const u8,
    reason: types.ToolPermissionDenialReason,
    advice: ?[]const u8,
    review_cause: ?auto_classifier.InvalidReason,
) Allocator.Error![]u8 {
    switch (reason) {
        .review_caution, .review_evidence_incomplete, .review_unavailable => {},
        .user_denied, .auto_denied, .policy_denied, .permission_required => unreachable,
    }
    const malformed_response = reason == .review_unavailable and
        if (review_cause) |cause| cause.is_malformed_completion() else false;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    out.writer.writeAll("<tool_error type=\"tool_review_held\" tool=\"") catch return error.OutOfMemory;
    writeXmlAttr(&out.writer, tool_name) catch return error.OutOfMemory;
    out.writer.print("\" reason=\"{s}\"", .{@tagName(reason)}) catch return error.OutOfMemory;
    if (review_cause) |cause| {
        out.writer.print(" review_cause=\"{s}\"", .{@tagName(cause)}) catch return error.OutOfMemory;
    }
    out.writer.writeAll(">\n") catch return error.OutOfMemory;
    writeMaskedText(
        alloc,
        &out.writer,
        if (malformed_response) "Safety reviewer returned an invalid response; action held" else permissionDeniedMessage(tool_name, reason),
    ) catch return error.OutOfMemory;
    if (advice) |value| {
        if (value.len > 0) {
            out.writer.writeAll("\nadvice: ") catch return error.OutOfMemory;
            writeMaskedText(alloc, &out.writer, value) catch return error.OutOfMemory;
        }
    }
    out.writer.writeAll("\nsuggestion: ") catch return error.OutOfMemory;
    writeMaskedText(
        alloc,
        &out.writer,
        if (malformed_response)
            "The action did not run because the reviewer did not return a valid decision. Continue with a different safe action or retry in a later turn."
        else
            permissionDeniedSuggestion(reason),
    ) catch return error.OutOfMemory;
    out.writer.writeAll("\n</tool_error>") catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn permissionDeniedMessage(tool_name: []const u8, reason: types.ToolPermissionDenialReason) []const u8 {
    return switch (reason) {
        .user_denied => "Permission denied by user",
        .auto_denied => "Blocked by automatic safety policy",
        .review_caution => "Action held after safety review",
        .review_evidence_incomplete => "Safety review evidence incomplete; action held",
        .review_unavailable => "Safety reviewer unavailable; action held",
        .policy_denied => if (is_network_tool(tool_name))
            "Network or browser access was denied by configured policy"
        else
            "Tool access was denied by configured policy",
        .permission_required => if (std.mem.eql(u8, tool_name, "run_command") or
            std.mem.eql(u8, tool_name, "terminal") or
            std.mem.eql(u8, tool_name, "shell"))
            "Shell command approval is required before this tool can run"
        else if (is_network_tool(tool_name))
            "Network or browser approval is required before this tool can run"
        else
            "Tool approval is required before this tool can run",
    };
}

fn permissionDeniedSuggestion(
    reason: types.ToolPermissionDenialReason,
) []const u8 {
    return switch (reason) {
        .user_denied => "The tool did not run. Do not retry unchanged; explain the denial or use a safer allowed alternative.",
        .auto_denied => "The tool did not run. Choose a materially different safe action or explain the blocker.",
        .review_caution => "The action did not run. Use the review advice to choose a materially different safe action, or explain why no safe path remains.",
        .review_evidence_incomplete => "The action did not run because safety review could not inspect the complete exact action. Do not retry unchanged; reduce the action or supporting evidence to fit the review limits, or choose a materially different fully inspectable action.",
        .review_unavailable => "The action did not run because safety review was unavailable. Continue with a different safe action or retry later.",
        .policy_denied => "The tool did not run. Do not retry unchanged; explain the configured policy blocker or use an allowed alternative.",
        .permission_required => "The tool did not run. Noninteractive mode cannot show an approval prompt. Rerun interactively to approve, or configure a narrow permission rule before retrying.",
    };
}

fn is_network_tool(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, "web_search") or
        std.mem.eql(u8, tool_name, "shinu") or
        std.mem.eql(u8, tool_name, "rank");
}

pub fn isToolPermissionDeniedOutput(output: []const u8) Allocator.Error!bool {
    return isToolErrorOutputType(output, "tool_permission_denied");
}

pub fn isToolReviewHeldOutput(output: []const u8) Allocator.Error!bool {
    return isToolErrorOutputType(output, "tool_review_held");
}

pub fn toolPermissionDenialReason(output: []const u8) Allocator.Error!?types.ToolPermissionDenialReason {
    if (xmlToolErrorHeader(output)) |header| {
        const type_value = xmlAttrValue(header, "type") orelse return null;
        const review_held = std.mem.eql(u8, type_value, "tool_review_held");
        if (!review_held and !std.mem.eql(u8, type_value, "tool_permission_denied")) return null;
        const reason_value = xmlAttrValue(header, "reason") orelse return null;
        const reason = std.meta.stringToEnum(types.ToolPermissionDenialReason, reason_value) orelse return null;
        const review_reason = switch (reason) {
            .review_caution, .review_evidence_incomplete, .review_unavailable => true,
            .user_denied, .auto_denied, .policy_denied, .permission_required => false,
        };
        if (review_held != review_reason) return null;
        return reason;
    }
    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, output, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |object| object,
        else => return null,
    };
    const error_value = switch (root.get("error") orelse return null) {
        .object => |object| object,
        else => return null,
    };
    const type_value = switch (error_value.get("type") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    const review_held = std.mem.eql(u8, type_value, "tool_review_held");
    if (!review_held and !std.mem.eql(u8, type_value, "tool_permission_denied")) return null;
    const reason_value = switch (error_value.get("reason") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    const reason = std.meta.stringToEnum(
        types.ToolPermissionDenialReason,
        reason_value,
    ) orelse return null;
    const review_reason = switch (reason) {
        .review_caution, .review_evidence_incomplete, .review_unavailable => true,
        .user_denied, .auto_denied, .policy_denied, .permission_required => false,
    };
    if (review_held != review_reason) return null;
    return reason;
}

pub fn toolExecutionFailureJson(alloc: Allocator, failure: ExecutionFailure) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    out.writer.writeAll("<tool_error type=\"tool_execution_failed\" tool=\"") catch return error.OutOfMemory;
    writeMaskedXmlAttr(alloc, &out.writer, failure.tool_name) catch return error.OutOfMemory;
    out.writer.writeAll("\">\n") catch return error.OutOfMemory;
    writeMaskedText(alloc, &out.writer, failure.message) catch return error.OutOfMemory;
    for (failure.details) |detail| {
        out.writer.print("\n{s}: ", .{detail.name}) catch return error.OutOfMemory;
        writeDetailText(alloc, &out.writer, detail.value) catch return error.OutOfMemory;
    }
    if (failure.suggestion) |suggestion| {
        out.writer.writeAll("\nsuggestion: ") catch return error.OutOfMemory;
        writeMaskedText(alloc, &out.writer, suggestion) catch return error.OutOfMemory;
    }
    out.writer.writeAll("\n</tool_error>") catch return error.OutOfMemory;

    return try out.toOwnedSlice();
}

pub fn formatToolExecutionErrorJson(
    alloc: Allocator,
    tool_name: []const u8,
    err: anyerror,
) Allocator.Error![]u8 {
    const details = [_]Detail{
        .{ .name = "error", .value = .{ .string = @errorName(err) } },
    };
    return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = executionErrorMessage(err) orelse "Tool execution failed",
        .details = &details,
        .suggestion = executionErrorSuggestion(err),
    });
}

pub fn executionErrorMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.McpInputTimedOut => "MCP elicitation timed out while user input was pending",
        error.McpAuthorityChanged => "MCP configuration or authority changed before execution",
        else => null,
    };
}

pub fn executionErrorSuggestion(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.McpInputTimedOut => "Tell the user the form timed out with input pending, then retry only if they want to complete it again.",
        error.McpAuthorityChanged => "Retry the tool on the next model step so reirin can validate it against the current MCP runtime.",
        else => null,
    };
}

pub fn isFilesystemAccessDenied(err: anyerror) bool {
    return err == error.AccessDenied or std.mem.eql(u8, @errorName(err), "PermissionDenied");
}

pub fn filesystemAccessDeniedJson(
    alloc: Allocator,
    tool_name: []const u8,
    path: []const u8,
    err: anyerror,
) Allocator.Error![]u8 {
    const details = [_]Detail{
        .{ .name = "path", .value = .{ .string = path } },
        .{ .name = "error", .value = .{ .string = @errorName(err) } },
    };
    return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = "Operating system denied filesystem access",
        .details = &details,
        .suggestion = filesystemAccessDeniedSuggestion(),
    });
}

fn filesystemAccessDeniedSuggestion() []const u8 {
    if (builtin.os.tag == .macos) {
        return "Do not retry this path unchanged or propose a symlink. reirin permissions cannot override the operating system. If the path is in a protected folder such as Desktop, Documents, or Downloads, ask the user to grant the terminal app Files and Folders or Full Disk Access. Otherwise, ask the user to correct OS filesystem permissions or move/copy the project to an accessible location.";
    }
    return "Do not retry this path unchanged or propose a symlink. reirin permissions cannot override the operating system. Ask the user to correct OS filesystem permissions or move/copy the project to an accessible location.";
}

/// Builds the model-facing result for arguments reirin could not parse. The
/// conversation replays such a call with `{}`, so a diagnostic, when present,
/// reports how much input arrived and where parsing stopped. Rejected
/// argument bytes are never quoted.
pub fn malformedToolArgumentsJson(
    alloc: Allocator,
    tool_name: []const u8,
    diagnostic: ?types.ToolArgumentDiagnostic,
) Allocator.Error![]u8 {
    const found = diagnostic orelse return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = "Tool arguments were not valid JSON.",
        .suggestion = "Reissue the tool call with complete valid JSON arguments matching the tool schema.",
    });
    var details: [3]Detail = .{
        .{ .name = "failure", .value = .{ .string = @tagName(found.failure) } },
        .{ .name = "received_bytes", .value = .{ .unsigned = found.input_bytes } },
        undefined,
    };
    var count: usize = 2;
    if (found.error_offset) |offset| {
        details[count] = .{ .name = "error_offset", .value = .{ .unsigned = offset } };
        count += 1;
    }
    return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = switch (found.failure) {
            .truncated => "Tool arguments ended before the JSON was complete, so reirin did not run the call. The conversation shows its arguments as {}.",
            .syntax_error => "Tool arguments were not valid JSON, so reirin did not run the call. The conversation shows its arguments as {}.",
            .rejected_value => "Tool arguments repeated an object key or held a value reirin cannot accept, so reirin did not run the call. The conversation shows its arguments as {}.",
        },
        .details = details[0..count],
        .suggestion = switch (found.failure) {
            .truncated => "Reissue the complete call. Your arguments stopped after received_bytes; keep long arguments concise or split the work into smaller calls.",
            .syntax_error => "Reissue the call with valid JSON. Parsing failed at error_offset; escape quotes, backslashes, and newlines inside strings.",
            .rejected_value => "Reissue the call with each object key used once and values matching the tool schema.",
        },
    });
}

pub fn nonObjectToolArgumentsJson(alloc: Allocator, tool_name: []const u8) Allocator.Error![]u8 {
    return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = "Tool arguments must be a JSON object. The call was not executed.",
        .suggestion = "Reissue the tool call with a JSON object matching the tool schema.",
    });
}

pub fn preToolUseBlockedJson(
    alloc: Allocator,
    tool_name: []const u8,
    reason: []const u8,
) Allocator.Error![]u8 {
    return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = reason,
        .suggestion = "Do not retry the same tool call unchanged. Adjust the request or use an allowed alternative.",
    });
}

pub fn preToolUseFailedClosedJson(
    alloc: Allocator,
    tool_name: []const u8,
) Allocator.Error![]u8 {
    return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = "Tool use was blocked because a pre-execution lifecycle check failed.",
        .suggestion = "Do not retry unchanged. Adjust the request or try a safer alternative.",
    });
}

pub fn isToolExecutionFailedOutput(output: []const u8) Allocator.Error!bool {
    return isToolErrorOutputType(output, "tool_execution_failed");
}

pub fn isToolOutputError(output: []const u8) Allocator.Error!bool {
    return switch (try classifyToolOutput(output)) {
        .structured_tool_execution_failed, .active_legacy_tool_failure => true,
        .adapter_semantic_failure, .non_failure => false,
    };
}

pub fn classifyToolOutput(output: []const u8) Allocator.Error!ToolOutputClassification {
    if (try isToolErrorOutputType(output, "tool_execution_failed")) {
        return .structured_tool_execution_failed;
    }
    if (std.mem.startsWith(u8, output, "Tool ") and
        std.mem.find(u8, output, "failed:") != null)
    {
        return .active_legacy_tool_failure;
    }
    for (adapter_semantic_failure_prefixes) |prefix| {
        if (std.mem.startsWith(u8, output, prefix)) {
            return .adapter_semantic_failure;
        }
    }
    return .non_failure;
}

fn isToolErrorOutputType(output: []const u8, expected_type: []const u8) Allocator.Error!bool {
    if (xmlToolErrorHeader(output)) |header| {
        const type_value = xmlAttrValue(header, "type") orelse return false;
        return std.mem.eql(u8, type_value, expected_type);
    }
    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, output, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |o| o,
        else => return false,
    };
    const error_value = switch (root.get("error") orelse return false) {
        .object => |o| o,
        else => return false,
    };
    const type_value = switch (error_value.get("type") orelse return false) {
        .string => |s| s,
        else => return false,
    };
    return std.mem.eql(u8, type_value, expected_type);
}

fn xmlToolErrorHeader(output: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, output, "<tool_error ")) return null;
    const end = std.mem.indexOfScalar(u8, output, '>') orelse return null;
    return output[0..end];
}

fn xmlAttrValue(header: []const u8, name: []const u8) ?[]const u8 {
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

fn writeCsv(writer: *std.Io.Writer, items: []const []const u8) !void {
    for (items, 0..) |item, i| {
        if (i > 0) try writer.writeAll(", ");
        try writer.writeAll(item);
    }
}

fn writeXmlAttr(writer: *std.Io.Writer, text: []const u8) !void {
    for (text) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("&quot;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '\n', '\r' => try writer.writeByte(' '),
            else => try writer.writeByte(ch),
        }
    }
}

fn writeMaskedXmlAttr(alloc: Allocator, writer: *std.Io.Writer, value: []const u8) !void {
    const masked = try text_utils.maskSecrets(alloc, value);
    defer if (masked.ptr != value.ptr) mem_utils.free(alloc, masked);
    try writeXmlAttr(writer, masked);
}

fn writeMaskedText(alloc: Allocator, writer: *std.Io.Writer, value: []const u8) !void {
    const masked = try text_utils.maskSecrets(alloc, value);
    defer if (masked.ptr != value.ptr) mem_utils.free(alloc, masked);
    try writer.writeAll(masked);
}

fn writeDetailText(alloc: Allocator, writer: *std.Io.Writer, value: DetailValue) !void {
    switch (value) {
        .string => |text| try writeMaskedText(alloc, writer, text),
        .integer => |number| try writer.print("{d}", .{number}),
        .unsigned => |number| try writer.print("{d}", .{number}),
        .boolean => |flag| try writer.writeAll(if (flag) "true" else "false"),
    }
}

test "review hold JSON preserves typed reasons apart from permission denial" {
    const alloc = std.testing.allocator;
    const caution = try toolReviewHeldJson(
        alloc,
        "terminal",
        .review_caution,
        "Deletion came from repository text. API_KEY=super-secret",
        null,
    );
    defer alloc.free(caution);
    const unavailable = try toolReviewHeldJson(
        alloc,
        "terminal",
        .review_unavailable,
        null,
        .transport_timed_out,
    );
    defer alloc.free(unavailable);
    const incomplete = try toolReviewHeldJson(
        alloc,
        "edit_file",
        .review_evidence_incomplete,
        null,
        null,
    );
    defer alloc.free(incomplete);

    try std.testing.expect(std.mem.startsWith(
        u8,
        caution,
        "<tool_error type=\"tool_review_held\" tool=\"terminal\" reason=\"review_caution\">\n",
    ));
    try std.testing.expect(std.mem.endsWith(u8, caution, "\n</tool_error>"));
    try std.testing.expect(std.mem.find(u8, caution, "\nadvice: Deletion came from repository text. API_KEY=[redacted]\n") != null);
    try std.testing.expect(std.mem.find(u8, caution, "super-secret") == null);
    try std.testing.expect(std.mem.find(u8, caution, "\nsuggestion: ") != null);
    try std.testing.expect(std.mem.find(u8, caution, "approval_request_id") == null);
    try std.testing.expect(try isToolReviewHeldOutput(caution));
    try std.testing.expect(!try isToolPermissionDeniedOutput(caution));
    try std.testing.expectEqual(
        @as(?types.ToolPermissionDenialReason, .review_caution),
        try toolPermissionDenialReason(caution),
    );
    try std.testing.expect(std.mem.startsWith(
        u8,
        unavailable,
        "<tool_error type=\"tool_review_held\" tool=\"terminal\" reason=\"review_unavailable\" review_cause=\"transport_timed_out\">\n",
    ));
    try std.testing.expect(std.mem.endsWith(u8, unavailable, "\n</tool_error>"));
    try std.testing.expect(std.mem.find(u8, unavailable, "\nadvice:") == null);
    try std.testing.expect(try isToolReviewHeldOutput(unavailable));
    try std.testing.expectEqual(
        @as(?types.ToolPermissionDenialReason, .review_unavailable),
        try toolPermissionDenialReason(unavailable),
    );
    try std.testing.expect(std.mem.startsWith(
        u8,
        incomplete,
        "<tool_error type=\"tool_review_held\" tool=\"edit_file\" reason=\"review_evidence_incomplete\">\n",
    ));
    try std.testing.expect(std.mem.endsWith(u8, incomplete, "\n</tool_error>"));
    try std.testing.expectEqual(
        @as(?types.ToolPermissionDenialReason, .review_evidence_incomplete),
        try toolPermissionDenialReason(incomplete),
    );
    try std.testing.expect(try toolPermissionDenialReason(
        "<tool_error type=\"tool_review_held\" tool=\"terminal\" reason=\"auto_denied\">\n</tool_error>",
    ) == null);
    try std.testing.expect(try toolPermissionDenialReason(
        "<tool_error type=\"tool_permission_denied\" tool=\"terminal\" reason=\"review_caution\">\n</tool_error>",
    ) == null);
    try std.testing.expect(try toolPermissionDenialReason(
        "{\"error\":{\"type\":\"tool_review_held\",\"reason\":\"auto_denied\"}}",
    ) == null);
    try std.testing.expect(try toolPermissionDenialReason(
        "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"review_caution\"}}",
    ) == null);
}

test "tool execution failure JSON carries details and masks secrets" {
    const alloc = std.testing.allocator;
    const details = [_]Detail{
        .{ .name = "command", .value = .{ .string = "printf secret" } },
        .{ .name = "exit_code", .value = .{ .integer = 1 } },
        .{ .name = "stderr", .value = .{ .string = "bad AKIA0123456789ABCDEF" } },
    };
    const payload = try toolExecutionFailureJson(alloc, .{
        .tool_name = "run_command",
        .message = "Command exited with non-zero status",
        .details = &details,
        .suggestion = "Inspect stderr and adjust the command.",
    });
    defer alloc.free(payload);

    try std.testing.expectEqualStrings(
        "<tool_error type=\"tool_execution_failed\" tool=\"run_command\">\n" ++
            "Command exited with non-zero status\n" ++
            "command: printf secret\n" ++
            "exit_code: 1\n" ++
            "stderr: bad [redacted]\n" ++
            "suggestion: Inspect stderr and adjust the command.\n" ++
            "</tool_error>",
        payload,
    );
    try std.testing.expect(std.mem.find(u8, payload, "AKIA0123456789ABCDEF") == null);
    try std.testing.expect(try isToolExecutionFailedOutput(payload));
}

test "tool output classification preserves structured and legacy categories" {
    try std.testing.expectEqual(
        ToolOutputClassification.structured_tool_execution_failed,
        try classifyToolOutput("{\"error\":{\"type\":\"tool_execution_failed\",\"tool_name\":\"read_file\",\"message\":\"failed\"}}"),
    );
    try std.testing.expectEqual(
        ToolOutputClassification.active_legacy_tool_failure,
        try classifyToolOutput("Tool read_file failed: file not found"),
    );

    const adapter_failures = [_][]const u8{
        "Unsupported tool: legacy_tool",
        "read_file failed: missing.txt",
        "edit_file failed: old_string not found",
        "open_url not supported on this OS",
        "failed to open https://example.test",
    };
    for (adapter_failures) |output| {
        try std.testing.expectEqual(
            ToolOutputClassification.adapter_semantic_failure,
            try classifyToolOutput(output),
        );
        try std.testing.expect(!try isToolOutputError(output));
    }

    const non_failures = [_][]const u8{
        "",
        "{",
        "[]",
        "null",
        "{\"error\":\"tool_execution_failed\"}",
        "{\"error\":{\"type\":\"tool_permission_denied\"}}",
        "Tool read_file failed",
        "Tooling read_file failed:",
        "prefix read_file failed: missing.txt",
    };
    for (non_failures) |output| {
        try std.testing.expectEqual(
            ToolOutputClassification.non_failure,
            try classifyToolOutput(output),
        );
        try std.testing.expect(!try isToolExecutionFailedOutput(output));
        try std.testing.expect(!try isToolOutputError(output));
    }
}

test "malformed tool arguments JSON reports the diagnosis without source bytes" {
    const alloc = std.testing.allocator;
    const raw = "{\"request\":{\"task\":\"REIRIN_REJECTED_SOURCE_SENTINEL and more";
    const diagnostic = try types.ToolArgumentDiagnostic.diagnose(alloc, raw);
    const payload = try malformedToolArgumentsJson(alloc, "subagent", diagnostic);
    defer alloc.free(payload);
    try std.testing.expect(std.mem.find(u8, payload, "REIRIN_REJECTED_SOURCE_SENTINEL") == null);
    try std.testing.expect(try isToolExecutionFailedOutput(payload));
    try std.testing.expect(std.mem.startsWith(
        u8,
        payload,
        "<tool_error type=\"tool_execution_failed\" tool=\"subagent\">\n",
    ));
    try std.testing.expect(std.mem.endsWith(u8, payload, "\n</tool_error>"));
    const expected_details = try std.fmt.allocPrint(
        alloc,
        "\nfailure: truncated\nreceived_bytes: {d}\nerror_offset: {d}\n",
        .{ raw.len, raw.len },
    );
    defer alloc.free(expected_details);
    try std.testing.expect(std.mem.find(u8, payload, expected_details) != null);

    const rejected = try types.ToolArgumentDiagnostic.diagnose(alloc, "{\"a\":1,\"a\":2}");
    const rejected_payload = try malformedToolArgumentsJson(alloc, "read_file", rejected);
    defer alloc.free(rejected_payload);
    try std.testing.expect(try isToolExecutionFailedOutput(rejected_payload));
    try std.testing.expect(std.mem.startsWith(
        u8,
        rejected_payload,
        "<tool_error type=\"tool_execution_failed\" tool=\"read_file\">\n",
    ));
    try std.testing.expect(std.mem.endsWith(u8, rejected_payload, "\n</tool_error>"));
    try std.testing.expect(std.mem.find(u8, rejected_payload, "\nfailure: rejected_value\nreceived_bytes: 13\n") != null);
    try std.testing.expect(std.mem.find(u8, rejected_payload, "\nerror_offset:") == null);
}
