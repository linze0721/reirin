//! OpenAI-compatible HTTP speech-to-text client (`POST <asr_url>/v1/audio/transcriptions`).
//! Pure Zig stdlib (`std.http.Client`) with zero external dependencies.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const Allocator = std.mem.Allocator;

pub const max_audio_bytes: usize = 25 * 1024 * 1024;
pub const max_response_bytes: usize = 2 * 1024 * 1024;

pub const Request = struct {
    asr_url: []const u8,
    wav_bytes: []const u8,
    filename: []const u8 = "audio.wav",
    language: []const u8 = "auto",
    polish: bool = true,
    api_key: ?[]const u8 = null,
};

pub const Result = struct {
    text: []u8,
    raw_text: ?[]u8 = null,
    asr_ms: ?i64 = null,
    polish_ms: ?i64 = null,
    audio_dur: ?f64 = null,

    pub fn deinit(self: *Result, alloc: Allocator) void {
        alloc.free(self.text);
        if (self.raw_text) |r| alloc.free(r);
        self.* = undefined;
    }
};

/// Normalize a user-configured ASR base URL into the full transcription endpoint.
pub fn resolveEndpoint(alloc: Allocator, base_url: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, base_url, " \t\r\n/");
    if (trimmed.len == 0) return error.AsrUrlNotConfigured;
    if (std.mem.endsWith(u8, trimmed, "/v1/audio/transcriptions")) {
        return alloc.dupe(u8, trimmed);
    }
    if (std.mem.endsWith(u8, trimmed, "/v1")) {
        return std.fmt.allocPrint(alloc, "{s}/audio/transcriptions", .{trimmed});
    }
    return std.fmt.allocPrint(alloc, "{s}/v1/audio/transcriptions", .{trimmed});
}

/// Build a multipart/form-data request body carrying the WAV file and options.
pub fn buildMultipartBody(alloc: Allocator, boundary: []const u8, req: Request) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;

    try writeFormField(w, boundary, "language", if (req.language.len > 0) req.language else "auto");
    try writeFormField(w, boundary, "response_format", "json");
    try writeFormField(w, boundary, "polish", if (req.polish) "true" else "false");

    try w.print("--{s}\r\n", .{boundary});
    try w.print("Content-Disposition: form-data; name=\"file\"; filename=\"{s}\"\r\n", .{req.filename});
    try w.writeAll("Content-Type: audio/wav\r\n\r\n");
    try w.writeAll(req.wav_bytes);
    try w.writeAll("\r\n");
    try w.print("--{s}--\r\n", .{boundary});

    return out.toOwnedSlice();
}

fn writeFormField(w: *std.Io.Writer, boundary: []const u8, name: []const u8, value: []const u8) !void {
    try w.print("--{s}\r\n", .{boundary});
    try w.print("Content-Disposition: form-data; name=\"{s}\"\r\n\r\n", .{name});
    try w.writeAll(value);
    try w.writeAll("\r\n");
}

/// Parse an OpenAI-compatible JSON transcription response (or plain text fallback).
pub fn parseResponse(alloc: Allocator, body: []const u8) !Result {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len == 0) return .{ .text = try alloc.dupe(u8, "") };
    if (trimmed[0] == '{') {
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, trimmed, .{}) catch {
            return .{ .text = try alloc.dupe(u8, trimmed) };
        };
        defer parsed.deinit();
        if (parsed.value == .object) {
            const text_val = parsed.value.object.get("text");
            const text_src = if (text_val != null and text_val.? == .string) text_val.?.string else "";
            const raw_val = parsed.value.object.get("raw_text");
            const raw_dup = if (raw_val != null and raw_val.? == .string and raw_val.?.string.len > 0)
                try alloc.dupe(u8, raw_val.?.string)
            else
                null;
            errdefer if (raw_dup) |r| alloc.free(r);
            const text_dup = try alloc.dupe(u8, std.mem.trim(u8, text_src, " \t\r\n"));
            return .{
                .text = text_dup,
                .raw_text = raw_dup,
                .asr_ms = optInt(parsed.value, "asr_ms"),
                .polish_ms = optInt(parsed.value, "polish_ms"),
                .audio_dur = optFloat(parsed.value, "audio_dur"),
            };
        }
    }
    return .{ .text = try alloc.dupe(u8, trimmed) };
}

/// Upload WAV bytes to the configured ASR endpoint and return the transcribed text.
pub fn transcribe(alloc: Allocator, req: Request) !Result {
    if (req.wav_bytes.len == 0 or req.wav_bytes.len > max_audio_bytes) return error.InvalidAudioPayload;
    const endpoint = try resolveEndpoint(alloc, req.asr_url);
    defer alloc.free(endpoint);
    const uri = try std.Uri.parse(endpoint);

    const boundary = "----ReirinWhiteboardAsrBoundary7f9c2a";
    const body = try buildMultipartBody(alloc, boundary, req);
    defer alloc.free(body);

    const content_type = try std.fmt.allocPrint(alloc, "multipart/form-data; boundary={s}", .{boundary});
    defer alloc.free(content_type);

    var client: std.http.Client = .{ .allocator = alloc, .io = io_mod.getIo() };
    defer client.deinit();

    var auth_header: ?[]u8 = null;
    defer if (auth_header) |h| alloc.free(h);
    if (req.api_key) |key| {
        if (key.len > 0) auth_header = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key});
    }

    var http_req = try client.request(.POST, uri, .{
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = .{
            .authorization = if (auth_header) |h| .{ .override = h } else .omit,
            .content_type = .{ .override = content_type },
            .user_agent = .{ .override = "reirin-whiteboard" },
        },
    });
    defer http_req.deinit();

    try http_req.sendBodyComplete(body);
    var redirect_buf: [1024]u8 = undefined;
    var response = try http_req.receiveHead(&redirect_buf);
    const status_code: u16 = @intFromEnum(response.head.status);

    var transfer_buf: [8192]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    const resp_body = try reader.allocRemaining(alloc, .limited(max_response_bytes));
    defer alloc.free(resp_body);

    if (status_code < 200 or status_code >= 300) {
        return error.AsrHttpFailed;
    }
    return parseResponse(alloc, resp_body);
}

fn optInt(val: std.json.Value, key: []const u8) ?i64 {
    const f = val.object.get(key) orelse return null;
    return switch (f) {
        .integer => |n| n,
        .float => |n| @intFromFloat(n),
        else => null,
    };
}

fn optFloat(val: std.json.Value, key: []const u8) ?f64 {
    const f = val.object.get(key) orelse return null;
    return switch (f) {
        .float => |n| n,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

const testing = std.testing;

test "whiteboard asr resolves endpoints, builds multipart body, and parses JSON" {
    const alloc = testing.allocator;

    const url1 = try resolveEndpoint(alloc, "http://127.0.0.1:18100");
    defer alloc.free(url1);
    try testing.expectEqualStrings("http://127.0.0.1:18100/v1/audio/transcriptions", url1);

    const url2 = try resolveEndpoint(alloc, "http://127.0.0.1:18100/v1/");
    defer alloc.free(url2);
    try testing.expectEqualStrings("http://127.0.0.1:18100/v1/audio/transcriptions", url2);

    const url3 = try resolveEndpoint(alloc, "https://example.test/v1/audio/transcriptions");
    defer alloc.free(url3);
    try testing.expectEqualStrings("https://example.test/v1/audio/transcriptions", url3);

    try testing.expectError(error.AsrUrlNotConfigured, resolveEndpoint(alloc, "   "));

    const body = try buildMultipartBody(alloc, "BOUND", .{
        .asr_url = "http://127.0.0.1:18100",
        .wav_bytes = "RIFF\x00\x00\x00\x00WAVE",
        .language = "zh",
        .polish = true,
    });
    defer alloc.free(body);
    try testing.expect(std.mem.find(u8, body, "name=\"language\"\r\n\r\nzh") != null);
    try testing.expect(std.mem.find(u8, body, "filename=\"audio.wav\"") != null);
    try testing.expect(std.mem.find(u8, body, "RIFF\x00\x00\x00\x00WAVE") != null);

    var parsed = try parseResponse(alloc,
        \\{"text":"在这里放一个登录卡片","raw_text":"在这里放一个登录卡片嗯","polished":true,"asr_ms":420,"polish_ms":110,"audio_dur":2.4}
    );
    defer parsed.deinit(alloc);
    try testing.expectEqualStrings("在这里放一个登录卡片", parsed.text);
    try testing.expectEqualStrings("在这里放一个登录卡片嗯", parsed.raw_text.?);
    try testing.expectEqual(@as(?i64, 420), parsed.asr_ms);
}
