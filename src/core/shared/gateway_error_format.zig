const std = @import("std");
const mem_utils = @import("mem_utils.zig");
const display_width = @import("display_width.zig");
const text_utils = @import("text_utils.zig");
const localized_text = @import("../i18n/localized_text.zig");

const Allocator = std.mem.Allocator;
const max_published_error_bytes: usize = 1024;
const max_recovery_diagnostic_bytes: usize = 600;

pub fn formatSchemaDiagnostic(alloc: Allocator, detail: []const u8) !?[]u8 {
    if (detail.len == 0) return null;

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer parsed.deinit();

    const root = objectValue(parsed.value) orelse return null;
    const error_value = root.get("error") orelse return null;
    const error_object = objectValue(error_value) orelse return null;
    const message = stringField(error_object, "message");

    const param_path = if (error_object.get("param")) |param_value|
        try formatParamPath(alloc, param_value)
    else
        null;
    defer if (param_path) |path| mem_utils.free(alloc, path);

    const expected = stringField(error_object, "expected") orelse schemaKindAfter(message, "expected ");
    const received = stringField(error_object, "received") orelse schemaKindAfter(message, "received ");

    if (param_path == null and expected == null and received == null) return null;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    var wrote = false;
    if (param_path) |path| {
        try out.writer.writeAll("path=");
        try appendSafeToken(&out.writer, path);
        wrote = true;
    }
    if (expected) |kind| {
        if (kind.len > 0) {
            if (wrote) try out.writer.writeByte(' ');
            try out.writer.writeAll("expected=");
            try appendSafeToken(&out.writer, kind);
            wrote = true;
        }
    }
    if (received) |kind| {
        if (kind.len > 0) {
            if (wrote) try out.writer.writeByte(' ');
            try out.writer.writeAll("received=");
            try appendSafeToken(&out.writer, kind);
            wrote = true;
        }
    }
    if (!wrote) {
        mem_utils.deinitWriter(&out);
        return null;
    }
    return try out.toOwnedSlice();
}

pub fn formatHttpErrorMessage(alloc: Allocator, status: std.http.Status, detail: []const u8) ![]u8 {
    const message = try httpErrorText(alloc, status, detail);
    defer message.deinit(alloc);
    return message.render(alloc, .en);
}

/// Keep the requested path independent of the provider's possibly empty body.
pub fn httpErrorTextWithPath(alloc: Allocator, status: std.http.Status, detail: []const u8, request_path: ?[]const u8) !localized_text.LocalizedText {
    const message = try httpErrorText(alloc, status, detail);
    errdefer message.deinit(alloc);
    const path = request_path orelse return message;
    if (status != .not_found or path.len == 0) return message;
    const parts = try alloc.alloc(localized_text.LocalizedText, 3);
    errdefer alloc.free(parts);
    parts[0] = message;
    parts[1] = try localized_text.text(.app_runtime, "http_request_path").clone(alloc);
    errdefer parts[1].deinit(alloc);
    parts[2] = .{ .literal = try sanitizeExternalText(alloc, path, 512) };
    return .{ .concat = parts };
}

/// Returns owned presentation metadata, with bounded and masked provider data.
/// The caller releases it with LocalizedText.deinit after publishing or rendering.
pub fn httpErrorText(alloc: Allocator, status: std.http.Status, detail: []const u8) !localized_text.LocalizedText {
    if (detail.len == 0) return .{ .literal = try std.fmt.allocPrint(alloc, "HTTP {d}", .{@intFromEnum(status)}) };
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .literal = try formatFallbackBounded(alloc, status, detail, max_published_error_bytes) },
    };
    defer parsed.deinit();
    const root = objectValue(parsed.value) orelse return .{ .literal = try formatFallbackBounded(alloc, status, detail, max_published_error_bytes) };
    const error_value = root.get("error") orelse return .{ .literal = try formatFallbackBounded(alloc, status, detail, max_published_error_bytes) };
    const object = objectValue(error_value) orelse return .{ .literal = try formatFallbackBounded(alloc, status, detail, max_published_error_bytes) };
    const param = if (object.get("param")) |value| objectValue(value) else null;
    const code = stringField(object, "code") orelse stringField(object, "type") orelse if (param) |value| stringField(value, "name") else null;
    const message = stringField(object, "message") orelse if (param) |value| stringField(value, "message") else null;
    const provider = stringField(object, "provider") orelse providerFromGatewayMessage(message);
    const denied = status == .unauthorized or status == .forbidden;
    const title = localized_text.text(.app_runtime, if (denied) "api_access_denied" else "api_request_failed");
    const parts = try alloc.alloc(localized_text.LocalizedText, if (provider != null) 5 else 3);
    var initialized: usize = 0;
    errdefer {
        for (parts[0..initialized]) |part| part.deinit(alloc);
        alloc.free(parts);
    }
    parts[initialized] = try title.clone(alloc);
    initialized += 1;
    const http = try std.fmt.allocPrint(alloc, "  HTTP {d}", .{@intFromEnum(status)});
    parts[initialized] = .{ .literal = http };
    initialized += 1;
    // Budget using fixed English chrome, preserving the existing published
    // external-data bound without rendering locale-dependent text at production.
    var remaining = max_published_error_bytes - http.len - (if (denied) @as(usize, "API access denied".len) else "API request failed".len);
    if (provider) |name| {
        parts[initialized] = try localized_text.text(.app_runtime, "http_provider").clone(alloc);
        initialized += 1;
        remaining -= "  Provider: ".len;
        const safe = try sanitizeExternalText(alloc, name, remaining);
        parts[initialized] = .{ .literal = safe };
        initialized += 1;
        remaining -= safe.len;
    }
    var tail: std.Io.Writer.Allocating = .init(alloc);
    defer tail.deinit();
    writeHttpErrorTail(&tail.writer, code, message) catch return error.OutOfMemory;
    parts[initialized] = .{ .literal = if (remaining == 0) try alloc.dupe(u8, "") else try sanitizeExternalText(alloc, tail.written(), remaining) };
    return .{ .concat = parts };
}

fn writeHttpErrorTail(writer: *std.Io.Writer, code: ?[]const u8, message: ?[]const u8) std.Io.Writer.Error!void {
    if (code) |value| {
        try writer.print("  {s}", .{value});
        if (message) |text| if (!std.mem.eql(u8, value, text)) try writer.print(": {s}", .{text});
    } else if (message) |text| {
        try writer.print("  {s}", .{text});
    }
}

test "semantic HTTP errors retain localized chrome and sanitized external data" {
    const alloc = std.testing.allocator;
    const message = try httpErrorText(alloc, .forbidden,
        \\{"error":{"provider":"wafer","code":"provider_error","message":"API_KEY=abcdefghijklmnop"}}
    );
    defer message.deinit(alloc);
    const cloned = try message.clone(alloc);
    defer cloned.deinit(alloc);
    for ([_]struct { locale: @import("../i18n/i18n.zig").Locale, expected: []const u8 }{
        .{ .locale = .en, .expected = "API access denied  HTTP 403  Provider: wafer  provider_error: API_KEY=[redacted]" },
        .{ .locale = .zh, .expected = "API 访问被拒绝  HTTP 403  提供商：wafer  provider_error: API_KEY=[redacted]" },
        .{ .locale = .ja, .expected = "API アクセスが拒否されました  HTTP 403  プロバイダー：wafer  provider_error: API_KEY=[redacted]" },
    }) |case| {
        const rendered = try cloned.render(alloc, case.locale);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(case.expected, rendered);
    }
}

fn checkHttpErrorTextAllocationFailures(alloc: Allocator) !void {
    const message = try httpErrorText(alloc, .forbidden,
        \\{"error":{"provider":"wafer","code":"provider_error","message":"external detail"}}
    );
    defer message.deinit(alloc);
    const rendered = try message.render(alloc, .zh);
    defer alloc.free(rendered);
}

test "semantic HTTP errors release partial ownership on allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkHttpErrorTextAllocationFailures, .{});
}

pub fn formatHttpRecoveryDiagnostic(alloc: Allocator, status: std.http.Status, detail: []const u8) ![]u8 {
    return formatHttpDiagnostic(alloc, status, detail, max_recovery_diagnostic_bytes);
}

/// Caller-owned, terminal-safe detail for a gateway failure. A missing detail
/// and status leave the caller's ordinary error-name fallback unchanged.
pub fn formatFailureDetail(alloc: Allocator, status: ?std.http.Status, detail: ?[]const u8) !?[]u8 {
    const message = detail orelse "";
    if (status) |http_status| return try formatHttpDiagnostic(alloc, http_status, message, std.math.maxInt(usize));
    if (message.len == 0) return null;
    return try sanitizeExternalText(alloc, message, std.math.maxInt(usize));
}

fn formatHttpDiagnostic(
    alloc: Allocator,
    status: std.http.Status,
    detail: []const u8,
    max_bytes: usize,
) ![]u8 {
    if (detail.len == 0) return std.fmt.allocPrint(alloc, "HTTP {d}", .{@intFromEnum(status)});

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, detail, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return formatFallbackBounded(alloc, status, detail, max_bytes),
    };
    defer parsed.deinit();

    const root = objectValue(parsed.value) orelse
        return formatFallbackBounded(alloc, status, detail, max_bytes);
    const error_value = root.get("error") orelse
        return formatFallbackBounded(alloc, status, detail, max_bytes);
    const error_object = objectValue(error_value) orelse
        return formatFallbackBounded(alloc, status, detail, max_bytes);
    const param_object = if (error_object.get("param")) |param_value| objectValue(param_value) else null;
    const code = stringField(error_object, "code") orelse
        stringField(error_object, "type") orelse
        if (param_object) |param| stringField(param, "name") else null;
    const message = stringField(error_object, "message") orelse if (param_object) |param| stringField(param, "message") else null;
    const provider = stringField(error_object, "provider") orelse providerFromGatewayMessage(message);

    const raw = try formatParsedHttpMessage(
        alloc,
        @intFromEnum(status),
        provider,
        code,
        message,
    );
    defer mem_utils.free(alloc, raw);
    return sanitizeExternalText(alloc, raw, max_bytes);
}

fn formatParsedHttpMessage(
    alloc: Allocator,
    status_code: u16,
    provider: ?[]const u8,
    code: ?[]const u8,
    message: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    try out.writer.print("HTTP {d}", .{status_code});

    if (provider) |provider_text| {
        try out.writer.print("  Provider: {s}", .{provider_text});
    }
    if (code) |code_text| {
        try out.writer.print("  {s}", .{code_text});
        if (message) |message_text| {
            if (!std.mem.eql(u8, code_text, message_text)) {
                try out.writer.print(": {s}", .{message_text});
            }
        }
    } else if (message) |message_text| {
        try out.writer.print("  {s}", .{message_text});
    }
    return out.toOwnedSlice();
}

pub fn formatMarkedLine(alloc: Allocator, marker_prefix: []const u8, message: []const u8, cols: u16) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    const safe_cols = @max(@as(usize, cols), 1);
    const prefix_width = display_width.visibleWidth(marker_prefix);
    const continuation_width = @max(prefix_width, 1);
    const continuation_indent = try alloc.alloc(u8, continuation_width);
    defer mem_utils.free(alloc, continuation_indent);
    @memset(continuation_indent, ' ');

    var remaining = message;
    var first = true;
    while (remaining.len > 0) {
        const prefix = if (first) marker_prefix else continuation_indent;
        const available = if (safe_cols > display_width.visibleWidth(prefix))
            safe_cols - display_width.visibleWidth(prefix)
        else
            1;
        var chunk = wrapCut(remaining, available);
        if (chunk.len == 0) {
            const rune = display_width.decodeNextRune(remaining, 0);
            chunk = remaining[0..rune.len];
        }

        if (!first) try out.append(alloc, '\n');
        try out.appendSlice(alloc, prefix);
        try out.appendSlice(alloc, chunk);

        remaining = trimBreakWhitespace(remaining[chunk.len..]);
        first = false;
    }

    if (message.len == 0) try out.appendSlice(alloc, marker_prefix);
    return try out.toOwnedSlice(alloc);
}

fn formatFallbackBounded(
    alloc: Allocator,
    status: std.http.Status,
    detail: []const u8,
    max_bytes: usize,
) ![]u8 {
    const raw = try std.fmt.allocPrint(alloc, "HTTP {d}: {s}", .{ @intFromEnum(status), detail });
    defer mem_utils.free(alloc, raw);
    return sanitizeExternalText(alloc, raw, max_bytes);
}

fn sanitizeExternalText(alloc: Allocator, raw: []const u8, max_bytes: usize) ![]u8 {
    const masked = try text_utils.maskSecrets(alloc, raw);
    defer if (masked.ptr != raw.ptr) mem_utils.free(alloc, masked);

    const encoded = try text_utils.encodeTerminalSafe(alloc, masked, max_bytes);
    return encoded.bytes;
}

fn objectValue(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn formatParamPath(alloc: Allocator, value: std.json.Value) !?[]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    if (!try writeParamPath(&out.writer, value)) {
        mem_utils.deinitWriter(&out);
        return null;
    }
    return try out.toOwnedSlice();
}

fn writeParamPath(writer: *std.Io.Writer, value: std.json.Value) !bool {
    switch (value) {
        .string => |text| {
            if (text.len == 0) return false;
            try appendSafeToken(writer, text);
            return true;
        },
        .array => |array| {
            if (array.items.len == 0) return false;
            for (array.items, 0..) |item, i| {
                if (i > 0) try writer.writeByte('.');
                switch (item) {
                    .string => |text| try appendSafeToken(writer, text),
                    .integer => |number| try writer.print("{d}", .{number}),
                    .number_string => |raw| try appendSafeToken(writer, raw),
                    .object => |object| {
                        if (object.get("path")) |path| {
                            if (!try writeParamPath(writer, path)) try writer.writeAll("object");
                        } else if (object.get("param")) |param| {
                            if (!try writeParamPath(writer, param)) try writer.writeAll("object");
                        } else {
                            try writer.writeAll("object");
                        }
                    },
                    else => try writer.writeAll(jsonKindName(item)),
                }
            }
            return true;
        },
        .object => |object| {
            if (object.get("path")) |path| return writeParamPath(writer, path);
            if (object.get("param")) |param| return writeParamPath(writer, param);
            return false;
        },
        else => return false,
    }
}

fn schemaKindAfter(message: ?[]const u8, marker: []const u8) ?[]const u8 {
    const text = message orelse return null;
    const marker_index = std.mem.indexOf(u8, text, marker) orelse return null;
    var start = marker_index + marker.len;
    while (start < text.len and (text[start] == ' ' or text[start] == '\'' or text[start] == '"' or text[start] == '`')) : (start += 1) {}
    var end = start;
    while (end < text.len) : (end += 1) {
        switch (text[end]) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-' => {},
            else => break,
        }
    }
    if (end == start) return null;
    return text[start..end];
}

fn appendSafeToken(writer: *std.Io.Writer, raw: []const u8) !void {
    var wrote = false;
    var last_was_underscore = false;
    for (raw) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '[', ']' => {
                try writer.writeByte(c);
                wrote = true;
                last_was_underscore = c == '_';
            },
            else => {
                if (!last_was_underscore) {
                    try writer.writeByte('_');
                    wrote = true;
                    last_was_underscore = true;
                }
            },
        }
    }
    if (!wrote) try writer.writeAll("unknown");
}

fn jsonKindName(value: std.json.Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "bool",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

fn providerFromGatewayMessage(message: ?[]const u8) ?[]const u8 {
    const text = message orelse return null;
    const marker = "Providers considered: ";
    const start = std.mem.indexOf(u8, text, marker) orelse return null;
    const provider_text = trimBreakWhitespace(text[start + marker.len ..]);
    var end: usize = 0;
    while (end < provider_text.len) : (end += 1) {
        switch (provider_text[end]) {
            '.', '\n', '\r', '\t' => break,
            else => {},
        }
    }
    if (end == 0) return null;
    return provider_text[0..end];
}

fn wrapCut(text: []const u8, max_width: usize) []const u8 {
    const prefix = display_width.prefixByWidth(text, max_width);
    if (prefix.len == text.len) return prefix;

    var last_space: ?usize = null;
    var index: usize = 0;
    while (index < prefix.len) {
        const rune = display_width.decodeNextRune(prefix, index);
        if (prefix[index] == ' ' or prefix[index] == '\t') last_space = index;
        index += rune.len;
    }
    if (last_space) |space_index| {
        if (space_index > 0) return text[0..space_index];
    }
    return prefix;
}

fn trimBreakWhitespace(text: []const u8) []const u8 {
    var index: usize = 0;
    while (index < text.len and (text[index] == ' ' or text[index] == '\t')) : (index += 1) {}
    return text[index..];
}

test "formatHttpErrorMessage renders restricted provider response shapes without raw JSON" {
    const cases = [_]struct { detail: []const u8, expected: []const u8 }{
        .{
            .detail =
            \\{"error":{"code":"RestrictedProvidersError","message":"demo account is restricted from provider wafer","provider":"wafer"}}
            ,
            .expected = "API access denied  HTTP 403  Provider: wafer  RestrictedProvidersError: demo account is restricted from provider wafer",
        },
        .{
            .detail =
            \\{"error":{"message":"Your team has restricted access to this provider. Contact the owner of the account for more details. Providers considered: wafer","type":"no_providers_available","param":{"name":"RestrictedProvidersError","message":"Your team has restricted access to this provider. Contact the owner of the account for more details. Providers considered: wafer"}},"providerMetadata":{"gateway":{"routing":{}}}}
            ,
            .expected = "API access denied  HTTP 403  Provider: wafer  no_providers_available: Your team has restricted access to this provider. Contact the owner of the account for more details. Providers considered: wafer",
        },
    };
    for (cases) |case| {
        const line = try formatHttpErrorMessage(std.testing.allocator, .forbidden, case.detail);
        defer std.testing.allocator.free(line);
        try std.testing.expectEqualStrings(case.expected, line);
    }
}

test "formatHttpErrorMessage masks structured and fallback secrets" {
    const alloc = std.testing.allocator;
    const secret = "abcdefghijklmnop";
    const structured_detail =
        \\{"error":{"code":"provider_error","message":"AI_GATEWAY_API_KEY=abcdefghijklmnop"}}
    ;
    const structured = try formatHttpErrorMessage(alloc, .service_unavailable, structured_detail);
    defer alloc.free(structured);
    try std.testing.expectEqualStrings(
        "API request failed  HTTP 503  provider_error: AI_GATEWAY_API_KEY=[redacted]",
        structured,
    );
    try std.testing.expect(std.mem.find(u8, structured, secret) == null);

    const fallback = try formatHttpErrorMessage(
        alloc,
        .service_unavailable,
        "API_KEY=abcdefghijklmnop",
    );
    defer alloc.free(fallback);
    try std.testing.expectEqualStrings("HTTP 503: API_KEY=[redacted]", fallback);
    try std.testing.expect(std.mem.find(u8, fallback, secret) == null);
}

test "formatSchemaDiagnostic renders array and issue-object parameter paths" {
    const details = [_][]const u8{
        \\{"error":{"message":"Invalid input: expected string, received array","param":["prompt",0,"content"]}}
        ,
        \\{"error":{"message":"Invalid input: expected string, received array","param":[{"expected":"string","code":"invalid_type","path":["prompt",0,"content"],"message":"Invalid input: expected string, received array"}],"type":"invalid_request_error"}}
        ,
    };
    for (details) |detail| {
        const diagnostic = try formatSchemaDiagnostic(std.testing.allocator, detail);
        defer if (diagnostic) |owned| std.testing.allocator.free(owned);
        try std.testing.expect(diagnostic != null);
        try std.testing.expectEqualStrings("path=prompt.0.content expected=string received=array", diagnostic.?);
    }
}

test "formatSchemaDiagnostic ignores restricted provider body without schema path" {
    const detail =
        \\{"error":{"message":"Your team has restricted access to this provider. Providers considered: wafer","type":"no_providers_available","param":{"name":"RestrictedProvidersError","message":"Your team has restricted access to this provider. Providers considered: wafer"}}}
    ;
    const diagnostic = try formatSchemaDiagnostic(std.testing.allocator, detail);
    defer if (diagnostic) |owned| std.testing.allocator.free(owned);
    try std.testing.expect(diagnostic == null);
}

test "formatMarkedLine indents wrapped continuation under message text" {
    const message = "API access denied  HTTP 403  Provider: wafer  demo account is restricted from provider wafer";
    const line = try formatMarkedLine(std.testing.allocator, "▲ ", message, 72);
    defer std.testing.allocator.free(line);

    try std.testing.expectEqualStrings(
        "▲ API access denied  HTTP 403  Provider: wafer  demo account is\n  restricted from provider wafer",
        line,
    );
}
