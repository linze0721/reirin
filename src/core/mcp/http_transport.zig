const std = @import("std");
const mcp_contract = @import("mcp_contract.zig");

const Allocator = std.mem.Allocator;

const MediaType = enum { json, sse };

pub fn mediaTypeEssence(value: []const u8) []const u8 {
    const separator = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
    return std.mem.trim(u8, value[0..separator], " \t");
}

pub fn parseMediaType(value: []const u8) ?MediaType {
    const media_type = mediaTypeEssence(value);
    if (std.ascii.eqlIgnoreCase(media_type, "application/json")) return .json;
    if (std.ascii.eqlIgnoreCase(media_type, "text/event-stream")) return .sse;
    return null;
}

/// Reads `reader` to its end into a caller-owned buffer and fails with
/// `error.ResponseTooLarge` once the body exceeds `max_response_bytes`.
pub fn readBoundedBody(
    alloc: Allocator,
    reader: *std.Io.Reader,
    max_response_bytes: usize,
) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const read_len = try reader.readSliceShort(&chunk);
        if (read_len > max_response_bytes -| body.items.len) {
            return error.ResponseTooLarge;
        }
        try body.appendSlice(alloc, chunk[0..read_len]);
        if (read_len < chunk.len) break;
    }
    return body.toOwnedSlice(alloc);
}

/// Returns the next span of stream bytes for an SSE parser, refilling the
/// reader when it is empty. The span ends after the first CR or LF so every
/// line terminator lands at a chunk boundary. Null means the stream ended.
/// The caller feeds the span, then tosses `chunk.len` bytes from `reader`.
pub fn nextSseChunk(reader: *std.Io.Reader) error{ReadFailed}!?[]const u8 {
    while (true) {
        if (reader.buffered().len == 0) {
            reader.fillMore() catch |err| switch (err) {
                error.EndOfStream => return null,
                error.ReadFailed => return error.ReadFailed,
            };
        }
        const chunk = reader.buffered();
        if (chunk.len == 0) continue;
        const len = if (std.mem.indexOfAny(u8, chunk, "\r\n")) |index|
            index + 1
        else
            chunk.len;
        return chunk[0..len];
    }
}

/// Delivers `notifications/progress` params to `sink`. Returns false and
/// delivers nothing when `progress` is missing or not a JSON number.
pub fn deliverProgress(
    params: std.json.ObjectMap,
    sink: ?mcp_contract.ProgressSink,
) bool {
    const progress_value = params.get("progress") orelse return false;
    const progress = jsonNumberAsF64(progress_value) orelse return false;
    const total = if (params.get("total")) |value|
        jsonNumberAsF64(value)
    else
        null;
    const message = if (params.get("message")) |value|
        if (value == .string) value.string else null
    else
        null;
    if (sink) |progress_sink| {
        progress_sink.callback(progress_sink.context, .{
            .progress = progress,
            .total = total,
            .message = message,
        });
    }
    return true;
}

fn jsonNumberAsF64(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        else => null,
    };
}

test "modern MCP response media types tolerate case and parameters only" {
    try std.testing.expectEqual(MediaType.json, parseMediaType("Application/JSON; charset=utf-8").?);
    try std.testing.expectEqual(MediaType.sse, parseMediaType(" text/event-stream ; charset=utf-8").?);
    try std.testing.expect(parseMediaType("application/problem+json") == null);
    try std.testing.expect(parseMediaType("text/plain") == null);
}
