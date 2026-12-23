const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const build_options = @import("build_options");
const mcp_json = @import("mcp_json.zig");
const mcp_contract = @import("mcp_contract.zig");
const elicitation = @import("elicitation.zig");
const protocol_negotiation = @import("protocol_negotiation.zig");
const common = @import("features/common.zig");
const tools_feature = @import("features/tools.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const ServerCapabilities = @import("catalog_state.zig").ServerCapabilities;
const Allocator = std.mem.Allocator;
const StdioProtocol = protocol_negotiation.Protocol;
const modern_protocol_version = protocol_negotiation.modern_protocol_version;

/// Borrows the generated top-level method without inspecting request content.
pub fn requestMethod(body: []const u8) ?[]const u8 {
    var scratch: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    var scanner = std.json.Scanner.initCompleteInput(fixed.allocator(), body);
    defer scanner.deinit();
    if ((scanner.next() catch return null) != .object_begin) return null;
    while (true) {
        const key = scanner.next() catch return null;
        if (key != .string) return null;
        if (std.mem.eql(u8, key.string, "method")) {
            const value = scanner.next() catch return null;
            return if (value == .string) value.string else null;
        }
        scanner.skipValue() catch return null;
    }
}

test "MCP telemetry method ignores nested content and malformed envelopes" {
    try std.testing.expectEqualStrings("tools/call", requestMethod("{\"params\":{\"method\":\"private\"},\"method\":\"tools/call\"}").?);
    try std.testing.expect(requestMethod("{\"params\":{\"method\":\"private\"}}") == null);
    try std.testing.expect(requestMethod("not json") == null);
}

pub fn responseHasError(body: []const u8) bool {
    var scratch: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    var scanner = std.json.Scanner.initCompleteInput(fixed.allocator(), body);
    defer scanner.deinit();
    if ((scanner.next() catch return false) != .object_begin) return false;
    while (true) {
        const key = scanner.next() catch return false;
        if (key != .string) return false;
        if (std.mem.eql(u8, key.string, "result")) return false;
        if (std.mem.eql(u8, key.string, "error")) {
            return (scanner.next() catch return false) != .null;
        }
        scanner.skipValue() catch return false;
    }
}

test "MCP telemetry observes only envelope protocol errors" {
    try std.testing.expect(responseHasError("{\"id\":1,\"error\":{\"code\":-32603,\"message\":\"private\"}}"));
    try std.testing.expect(!responseHasError("{\"id\":1,\"result\":{\"error\":\"private\"}}"));
    try std.testing.expect(!responseHasError("{\"error\":null}"));
}

pub fn buildDiscoverRequest(alloc: Allocator, request_id: u64) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try out.writer.print("{d}", .{request_id});
    try out.writer.writeAll(",\"method\":\"server/discover\",\"params\":{\"_meta\":");
    try writeModernRequestMetadata(&out.writer);
    try out.writer.writeAll("}}");
    return try out.toOwnedSlice();
}

pub fn buildToolsListRequest(
    alloc: Allocator,
    request_id: u64,
    protocol: StdioProtocol,
    cursor: ?[]const u8,
) ![]u8 {
    return common.buildPaginatedRequest(
        alloc,
        request_id,
        featureProtocol(protocol),
        "tools/list",
        cursor,
        writeModernRequestMetadata,
    );
}

pub fn writeModernRequestMetadata(writer: *std.Io.Writer) !void {
    return writeModernRequestMetadataWithProgress(writer, null, .{});
}

pub fn buildToolCallRequest(alloc: Allocator, request_id: u64, original_name: []const u8, arguments_json: []const u8) ![]u8 {
    return buildToolCallRequestForProtocol(
        alloc,
        request_id,
        original_name,
        arguments_json,
        .legacy,
        null,
        null,
        .{},
    );
}

pub fn buildToolCallRequestForProtocol(
    alloc: Allocator,
    request_id: u64,
    original_name: []const u8,
    arguments_json: []const u8,
    protocol: StdioProtocol,
    progress_token: ?u64,
    continuation: ?tool_mcp_runtime.Continuation,
    capabilities: elicitation.Capabilities,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try out.writer.print("{d}", .{request_id});
    try out.writer.writeAll(",\"method\":\"tools/call\",\"params\":{");
    if (protocol == .modern) {
        try out.writer.writeAll("\"_meta\":");
        try writeModernRequestMetadataWithProgress(&out.writer, progress_token, capabilities);
        try out.writer.writeAll(",");
    } else if (progress_token) |token| {
        try out.writer.print("\"_meta\":{{\"progressToken\":{d}}},", .{token});
    }
    try out.writer.writeAll("\"name\":");
    try std.json.Stringify.value(original_name, .{}, &out.writer);
    try out.writer.writeAll(",\"arguments\":");
    // Models may pretty-print arguments; a raw newline would split the NDJSON
    // frame, so compact them onto a single line before framing.
    try mcp_json.write_compact(&out.writer, arguments_json);
    if (continuation) |value| {
        try out.writer.writeAll(",\"inputResponses\":");
        try mcp_json.write_compact(&out.writer, value.input_responses_json);
        if (value.request_state_json) |state| {
            try out.writer.writeAll(",\"requestState\":");
            try mcp_json.write_compact(&out.writer, state);
        }
    }
    try out.writer.writeAll("}}");

    return try out.toOwnedSlice();
}

fn writeModernRequestMetadataWithProgress(
    writer: *std.Io.Writer,
    progress_token: ?u64,
    capabilities: elicitation.Capabilities,
) !void {
    try writer.writeAll("{\"io.modelcontextprotocol/protocolVersion\":\"");
    try writer.writeAll(modern_protocol_version);
    try writer.writeAll("\",\"io.modelcontextprotocol/clientInfo\":{\"name\":\"reirin\",\"version\":");
    try std.json.Stringify.value(build_options.version, .{}, writer);
    try writer.writeAll("},\"io.modelcontextprotocol/clientCapabilities\":{");
    if (capabilities.any()) {
        try writer.writeAll("\"elicitation\":{");
        var wrote_mode = false;
        if (capabilities.form) {
            try writer.writeAll("\"form\":{}");
            wrote_mode = true;
        }
        if (capabilities.url) {
            if (wrote_mode) try writer.writeByte(',');
            try writer.writeAll("\"url\":{}");
        }
        try writer.writeByte('}');
    }
    try writer.writeByte('}');
    if (progress_token) |token| {
        try writer.print(",\"progressToken\":{d}", .{token});
    }
    try writer.writeByte('}');
}

fn writeModernRequestMetadataForm(writer: *std.Io.Writer) !void {
    return writeModernRequestMetadataWithProgress(writer, null, .{ .form = true });
}

fn writeModernRequestMetadataUrl(writer: *std.Io.Writer) !void {
    return writeModernRequestMetadataWithProgress(writer, null, .{ .url = true });
}

fn writeModernRequestMetadataFormAndUrl(writer: *std.Io.Writer) !void {
    return writeModernRequestMetadataWithProgress(writer, null, .{ .form = true, .url = true });
}

pub fn buildLegacyInitializeRequest(
    alloc: Allocator,
    request_id: u64,
    protocol_version: []const u8,
    negotiated_wire: ?elicitation.Wire,
    elicitation_capabilities: elicitation.Capabilities,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"initialize\",\"params\":{{\"protocolVersion\":",
        .{request_id},
    );
    try std.json.Stringify.value(protocol_version, .{}, &out.writer);
    try out.writer.writeAll(",\"capabilities\":{");
    if (negotiated_wire != null and elicitation_capabilities.form) {
        try out.writer.writeAll("\"elicitation\":");
        if (negotiated_wire.? == .legacy_mcp_2025_06) {
            try out.writer.writeAll("{}");
        } else {
            try out.writer.writeAll("{\"form\":{}");
            if (elicitation_capabilities.url) try out.writer.writeAll(",\"url\":{}");
            try out.writer.writeByte('}');
        }
    } else if (negotiated_wire == .legacy_mcp_2025_11 and elicitation_capabilities.url) {
        try out.writer.writeAll("\"elicitation\":{\"url\":{}}");
    }
    try out.writer.writeAll("},\"clientInfo\":{\"name\":\"reirin\",\"version\":");
    try std.json.Stringify.value(build_options.version, .{}, &out.writer);
    try out.writer.writeAll("}}}");
    return out.toOwnedSlice();
}

test "MCP requests use the build identity without changing protocol versions" {
    const alloc = std.testing.allocator;
    const legacy_protocol_version = "2025-06-18";
    const initialize = try buildLegacyInitializeRequest(alloc, 1, legacy_protocol_version, null, .{});
    defer alloc.free(initialize);
    var legacy = try std.json.parseFromSlice(std.json.Value, alloc, initialize, .{});
    defer legacy.deinit();
    const legacy_params = legacy.value.object.get("params").?;
    try std.testing.expectEqualStrings(legacy_protocol_version, legacy_params.object.get("protocolVersion").?.string);
    const legacy_client = legacy_params.object.get("clientInfo").?;
    try std.testing.expectEqualStrings("reirin", legacy_client.object.get("name").?.string);
    try std.testing.expectEqualStrings(build_options.version, legacy_client.object.get("version").?.string);

    const discover = try buildDiscoverRequest(alloc, 2);
    defer alloc.free(discover);
    var modern = try std.json.parseFromSlice(std.json.Value, alloc, discover, .{});
    defer modern.deinit();
    const metadata = modern.value.object.get("params").?.object.get("_meta").?;
    try std.testing.expectEqualStrings(modern_protocol_version, metadata.object.get("io.modelcontextprotocol/protocolVersion").?.string);
    const modern_client = metadata.object.get("io.modelcontextprotocol/clientInfo").?;
    try std.testing.expectEqualStrings("reirin", modern_client.object.get("name").?.string);
    try std.testing.expectEqualStrings(build_options.version, modern_client.object.get("version").?.string);
}

pub fn buildCancellationNotification(
    alloc: Allocator,
    request_id: u64,
    reason: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll(
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":",
    );
    try out.writer.print("{d}", .{request_id});
    try out.writer.writeAll(",\"reason\":");
    try std.json.Stringify.value(reason, .{}, &out.writer);
    try out.writer.writeAll("}}");
    return out.toOwnedSlice();
}

test "MCP cancellation notifications escape reasons without introducing frame boundaries" {
    const cases = [_]struct { reason: []const u8, encoded_reason: []const u8 }{
        .{ .reason = "user \"cancel\"", .encoded_reason = "\"user \\\"cancel\\\"\"" },
        .{ .reason = "cancel\r\n\\next", .encoded_reason = "\"cancel\\r\\n\\\\next\"" },
    };
    for (cases) |case| {
        const body = try buildCancellationNotification(std.testing.allocator, 17, case.reason);
        defer std.testing.allocator.free(body);
        const expected = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":17,\"reason\":{s}}}}}",
            .{case.encoded_reason},
        );
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, body);
    }
}

pub fn parseServerCapabilitiesFromResponse(
    alloc: Allocator,
    response: []const u8,
) !ParsedServerCapabilities {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, response, .{}) catch
        return error.McpInvalidJson;
    defer parsed.deinit();
    return parseServerCapabilities(parsed.value);
}

pub fn parseServerIdentity(value: std.json.Value) !ParsedServerIdentity {
    try mcp_contract.validateJsonRpcResponseEnvelope(value);
    const result = value.object.get("result") orelse return error.McpInvalidResult;
    if (result != .object) return error.McpInvalidResult;
    const info = blk: {
        if (result.object.get("_meta")) |meta| {
            if (meta != .object) return error.McpInvalidResult;
            if (meta.object.get("io.modelcontextprotocol/serverInfo")) |modern| {
                break :blk modern;
            }
        }
        break :blk result.object.get("serverInfo") orelse return .{};
    };
    if (info != .object) return error.McpInvalidResult;
    const name = if (info.object.get("name")) |field| blk: {
        if (field != .string) return error.McpInvalidResult;
        break :blk if (field.string.len > 0) field.string else null;
    } else null;
    const version = if (info.object.get("version")) |field| blk: {
        if (field != .string) return error.McpInvalidResult;
        break :blk if (field.string.len > 0) field.string else null;
    } else null;
    return .{ .name = name, .version = version };
}

pub fn parseServerCapabilities(value: std.json.Value) !ParsedServerCapabilities {
    try mcp_contract.validateJsonRpcResponseEnvelope(value);
    if (value.object.contains("error")) return .{};
    const result = value.object.get("result").?;
    if (result != .object) return error.McpInvalidResult;
    const capabilities = result.object.get("capabilities") orelse return .{};
    if (capabilities != .object) return error.McpInvalidResult;
    var parsed: ParsedServerCapabilities = .{};
    if (capabilities.object.get("tools")) |tools| {
        if (tools != .object) return error.McpInvalidResult;
        parsed.tools_list_changed = try optionalCapabilityBool(tools.object, "listChanged");
    }
    if (capabilities.object.get("resources")) |resources| {
        if (resources != .object) return error.McpInvalidResult;
        parsed.features.resources = true;
        parsed.features.resources_list_changed = try optionalCapabilityBool(resources.object, "listChanged");
        parsed.features.resources_subscribe = try optionalCapabilityBool(resources.object, "subscribe");
    }
    if (capabilities.object.get("prompts")) |prompts| {
        if (prompts != .object) return error.McpInvalidResult;
        parsed.features.prompts = true;
        parsed.features.prompts_list_changed = try optionalCapabilityBool(prompts.object, "listChanged");
    }
    if (capabilities.object.get("completions")) |completions| {
        if (completions != .object) return error.McpInvalidResult;
        parsed.features.completion = true;
    }
    return parsed;
}

fn optionalCapabilityBool(object: std.json.ObjectMap, name: []const u8) !bool {
    const value = object.get(name) orelse return false;
    if (value != .bool) return error.McpInvalidResult;
    return value.bool;
}

pub fn featureProtocol(protocol: StdioProtocol) tools_feature.Protocol {
    return switch (protocol) {
        .legacy => .legacy,
        .modern => .modern,
        .unselected => .legacy,
    };
}

const ParsedServerIdentity = struct {
    name: ?[]const u8 = null,
    version: ?[]const u8 = null,
};

const ParsedServerCapabilities = struct {
    tools_list_changed: bool = false,
    features: ServerCapabilities = .{},
};

pub fn metadataWriterForCapabilities(
    capabilities: elicitation.Capabilities,
) *const fn (*std.Io.Writer) anyerror!void {
    if (capabilities.form and capabilities.url) return writeModernRequestMetadataFormAndUrl;
    if (capabilities.form) return writeModernRequestMetadataForm;
    if (capabilities.url) return writeModernRequestMetadataUrl;
    return writeModernRequestMetadata;
}
