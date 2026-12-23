const std = @import("std");
const event_log = @import("event_log.zig");
const i18n = @import("../i18n/i18n.zig");
const localized_text = @import("../i18n/localized_text.zig");
const Presentation = @import("settings.zig").Presentation;

/// Returns caller-owned JSON-RPC notification bytes, without a trailing newline.
/// Localization is connection-scoped; the semantic entry is never mutated.
pub fn event(allocator: std.mem.Allocator, session_id: []const u8, entry: event_log.Entry, locale: i18n.Locale) ![]u8 {
    return eventFor(allocator, session_id, entry, locale, .display);
}

pub fn eventFor(allocator: std.mem.Allocator, session_id: []const u8, entry: event_log.Entry, locale: i18n.Locale, presentation: Presentation) ![]u8 {
    if (entry.event != .object or entry.event.object.contains("session_id") or entry.event.object.contains("seq"))
        return error.InvalidEventPayload;
    const event_type = entry.event.object.get("type") orelse return error.InvalidEventPayload;
    if (event_type != .string or event_type.string.len == 0) return error.InvalidEventPayload;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try json.objectField("jsonrpc");
    try json.write("2.0");
    try json.objectField("method");
    try json.write("_reirin/session/event");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("session_id");
    try writeString(&json, session_id);
    try json.objectField("seq");
    try json.write(entry.seq);
    try writeFields(allocator, &json, entry.event.object, locale, presentation);
    try json.endObject();
    try json.endObject();
    return out.toOwnedSlice();
}

/// Encodes a stored compact JSON event using a caller-owned reusable scratch
/// arena that is reset to a bounded high-water-mark after each event.
pub fn eventJsonForWithScratch(
    allocator: std.mem.Allocator,
    scratch: *std.heap.ArenaAllocator,
    session_id: []const u8,
    entry: event_log.RawEntry,
    locale: i18n.Locale,
    presentation: Presentation,
) ![]u8 {
    defer _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), entry.json, .{});
    return eventFor(allocator, session_id, .{ .seq = entry.seq, .event = parsed }, locale, presentation);
}

/// Returns caller-owned compact JSON, sanitizing every string and object key.
/// Explicit semantic text is rendered in English; literal strings are never
/// relocalized. Use snapshot for connection-localized response objects.
pub fn encodeValue(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try writeValue(allocator, &json, value, .en, .display);
    return out.toOwnedSlice();
}

/// Returns a caller-owned SessionSnapshot object without a trailing newline.
/// Explicit semantic text is rendered recursively for this connection only.
pub fn snapshot(allocator: std.mem.Allocator, value: std.json.Value, locale: i18n.Locale) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try writeSnapshot(allocator, &out.writer, value, locale);
    return out.toOwnedSlice();
}

/// Streams a SessionSnapshot using the same localization and sanitization as
/// snapshot. Borrows value; allocator is only for semantic text rendering.
/// Writes no newline and does not flush. The caller owns the writer and must
/// discard partially written output if encoding or the writer fails.
pub fn writeSnapshot(allocator: std.mem.Allocator, writer: *std.Io.Writer, value: std.json.Value, locale: i18n.Locale) !void {
    return writeSnapshotFor(allocator, writer, value, locale, .display);
}

pub fn writeSnapshotFor(allocator: std.mem.Allocator, writer: *std.Io.Writer, value: std.json.Value, locale: i18n.Locale, presentation: Presentation) !void {
    if (value != .object) return error.InvalidSnapshotPayload;
    var json: std.json.Stringify = .{ .writer = writer };
    try writeValue(allocator, &json, value, locale, presentation);
}

fn writeValue(allocator: std.mem.Allocator, json: *std.json.Stringify, value: std.json.Value, locale: i18n.Locale, presentation: Presentation) anyerror!void {
    switch (value) {
        .string => |text| try writeString(json, text),
        .array => |array| {
            try json.beginArray();
            for (array.items) |item| try writeValue(allocator, json, item, locale, presentation);
            try json.endArray();
        },
        .object => |object| {
            if (try localized_text.renderJsonFor(allocator, value, locale, presentation == .terminal)) |text| {
                defer allocator.free(text);
                try writeString(json, text);
            } else {
                try json.beginObject();
                try writeFields(allocator, json, object, locale, presentation);
                try json.endObject();
            }
        },
        else => try json.write(value),
    }
}

fn writeFields(allocator: std.mem.Allocator, json: *std.json.Stringify, object: std.json.ObjectMap, locale: i18n.Locale, presentation: Presentation) anyerror!void {
    var iterator = object.iterator();
    while (iterator.next()) |field| {
        try json.beginObjectFieldRaw();
        try writeQuotedString(json.writer, field.key_ptr.*);
        json.endObjectFieldRaw();
        try writeValue(allocator, json, field.value_ptr.*, locale, presentation);
    }
}

fn writeString(json: *std.json.Stringify, text: []const u8) std.Io.Writer.Error!void {
    try json.beginWriteRaw();
    try writeQuotedString(json.writer, text);
    json.endWriteRaw();
}

/// Strip terminal controls and replace invalid UTF-8 with escaped U+FFFD while
/// streaming JSON-escaped runs. No intermediate sanitized strings are allocated.
fn writeQuotedString(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    var start: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (controlEnd(text, index)) |end| {
            try std.json.Stringify.encodeJsonStringChars(text[start..index], .{}, writer);
            index = end;
            start = end;
        } else if (text[index] >= 0x80) {
            const sequence_len = std.unicode.utf8ByteSequenceLength(text[index]) catch 0;
            const valid = if (sequence_len > 0 and sequence_len <= text.len - index) blk: {
                _ = std.unicode.utf8Decode(text[index..][0..sequence_len]) catch break :blk false;
                break :blk true;
            } else false;
            if (valid) {
                index += sequence_len;
            } else {
                try std.json.Stringify.encodeJsonStringChars(text[start..index], .{}, writer);
                try writer.writeAll("\\ufffd");
                index += 1;
                start = index;
            }
        } else {
            index += 1;
        }
    }
    try std.json.Stringify.encodeJsonStringChars(text[start..], .{}, writer);
    try writer.writeByte('"');
}

fn controlEnd(text: []const u8, index: usize) ?usize {
    const byte = text[index];
    if (byte == 0x1b) {
        if (index + 1 == text.len) return text.len;
        return switch (text[index + 1]) {
            '[' => csiEnd(text, index + 2),
            ']' => stringControlEnd(text, index + 2, true),
            'P', 'X', '^', '_' => stringControlEnd(text, index + 2, false),
            else => blk: {
                var end = index + 1;
                while (end < text.len and text[end] >= 0x20 and text[end] <= 0x2f) : (end += 1) {}
                if (end < text.len and text[end] >= 0x30 and text[end] <= 0x7e) end += 1;
                break :blk end;
            },
        };
    }
    // C1 controls have a two-byte UTF-8 spelling. Do not mistake continuation
    // bytes in ordinary multilingual text for raw eight-bit terminal controls.
    if (byte == 0xc2 and index + 1 < text.len and text[index + 1] >= 0x80 and text[index + 1] <= 0x9f) {
        return switch (text[index + 1]) {
            0x9b => csiEnd(text, index + 2),
            0x9d => stringControlEnd(text, index + 2, true),
            0x90, 0x98, 0x9e, 0x9f => stringControlEnd(text, index + 2, false),
            else => index + 2,
        };
    }
    if ((byte < 0x20 and byte != '\n' and byte != '\r' and byte != '\t') or byte == 0x7f) return index + 1;
    return null;
}

fn csiEnd(text: []const u8, start: usize) usize {
    var end = start;
    while (end < text.len) : (end += 1) {
        if (text[end] >= 0x40 and text[end] <= 0x7e) return end + 1;
    }
    return text.len;
}

fn stringControlEnd(text: []const u8, start: usize, bel_terminates: bool) usize {
    var end = start;
    while (end < text.len) : (end += 1) {
        if (bel_terminates and text[end] == 0x07) return end + 1;
        if (end + 1 < text.len) {
            if (text[end] == 0x1b and text[end + 1] == '\\') return end + 2;
            if (text[end] == 0xc2 and text[end + 1] == 0x9c) return end + 2;
        }
    }
    return text.len;
}

test "event encoder replay is byte identical to live JSON stream for every locale" {
    const allocator = std.testing.allocator;
    const payloads = [_][]const u8{
        \\{"type":"block_added","block":{"block_id":"a","kind":"assistant","text":"Hello","streaming":true}}
        ,
        \\{"type":"block_text_delta","block_id":"a","field":"text","delta":"\u001b[31m world\u001b[0m"}
        ,
        \\{"type":"status","status":{"phase":"thinking","label":{"_reirin_localized":{"catalog":"output","id":"activity_thinking","args":[]}},"target":"Thinking"}}
        ,
        \\{"type":"usage","usage":{"input_tokens":7,"cost_usd":0.25}}
        ,
        \\{"type":"extension_event","raw":{"label":"Thinking","nested":["\u001b]8;;https://example.com\u0007link\u001b]8;;\u0007"]}}
        ,
    };
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        var log = event_log.EventLog.init(allocator);
        defer log.deinit();
        var live: std.ArrayList([]u8) = .empty;
        defer {
            for (live.items) |line| allocator.free(line);
            live.deinit(allocator);
        }
        for (payloads) |payload| {
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
            defer parsed.deinit();
            const seq = try log.append(parsed.value);
            const line = try event(allocator, "session-a", .{ .seq = seq, .event = parsed.value }, locale);
            errdefer allocator.free(line);
            try live.append(allocator, line);
        }
        const replay = log.replay(0).events;
        try std.testing.expectEqual(live.items.len, replay.len);
        for (replay, live.items) |entry, expected| {
            const actual = try event(allocator, "session-a", entry, locale);
            defer allocator.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
            try std.testing.expect(std.mem.findScalar(u8, actual, '\n') == null);
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, actual, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings("2.0", parsed.value.object.get("jsonrpc").?.string);
            try std.testing.expectEqualStrings("_reirin/session/event", parsed.value.object.get("method").?.string);
            const params = parsed.value.object.get("params").?.object;
            try std.testing.expectEqualStrings("session-a", params.get("session_id").?.string);
            try std.testing.expectEqual(entry.seq, @as(u64, @intCast(params.get("seq").?.integer)));
        }
    }
}

test "event encoder never infers localization from literal status labels" {
    var log = event_log.EventLog.init(std.testing.allocator);
    defer log.deinit();
    _ = try log.appendJson("{\"type\":\"status\",\"status\":{\"phase\":\"thinking\",\"label\":\"Thinking\"}}");
    const en = try event(std.testing.allocator, "s", log.replay(0).events[0], .en);
    defer std.testing.allocator.free(en);
    const zh = try event(std.testing.allocator, "s", log.replay(0).events[0], .zh);
    defer std.testing.allocator.free(zh);
    try std.testing.expectEqualStrings(en, zh);
}

test "JSON encoder strips ANSI OSC string controls and C1 from every nested string and key" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"\u001b[31mkey\u001b[0m":["\u001b[1mBold\u001b[0m","\u001b]8;;https://example.com\u0007link\u001b]8;;\u0007","\u001b]52;c;clipboard\u001b\\safe","\u001bPprivate\u001b\\safe","\u009b31m你好\u009b0m","\u009d8;;url\u009clink\u009d8;;\u009c","x\u0007\u0008\u007fy","\"quoted\"\n\t\\","unfinished\u001b]52;payload"]}
    , .{});
    defer parsed.deinit();
    const line = try encodeValue(allocator, parsed.value);
    defer allocator.free(line);
    var safe = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
    defer safe.deinit();
    const values = safe.value.object.get("key").?.array.items;
    const expected = [_][]const u8{ "Bold", "link", "safe", "safe", "你好", "link", "xy", "\"quoted\"\n\t\\", "unfinished" };
    for (expected, values) |text, value| try std.testing.expectEqualStrings(text, value.string);
    try std.testing.expect(std.mem.findScalar(u8, line, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, line, "\\u001b") == null);
    try std.testing.expect(std.mem.findScalar(u8, line, '\n') == null);
}

test "event encoder sanitizes session IDs and rejects transport fields in payload" {
    var log = event_log.EventLog.init(std.testing.allocator);
    defer log.deinit();
    _ = try log.appendJson("{\"type\":\"notice\",\"text\":\"safe\"}");
    const line = try event(std.testing.allocator, "\x1b[31ms\x1b[0m", log.replay(0).events[0], .en);
    defer std.testing.allocator.free(line);
    try std.testing.expect(std.mem.find(u8, line, "\"session_id\":\"s\"") != null);
    var invalid = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"type\":\"notice\",\"seq\":9}", .{});
    defer invalid.deinit();
    try std.testing.expectError(error.InvalidEventPayload, event(std.testing.allocator, "s", .{ .seq = 1, .event = invalid.value }, .en));
}

test "snapshot and live events localize the same semantic status and tool title" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"session":{"session_id":"s","title":"Thinking"},"seq":7,"blocks":[{"block_id":"tool","kind":"tool","name":"read_file","title":{"_reirin_localized":{"catalog":"tools","id":"reading","args":[]}},"output":"\u001b[31mThinking\u001b[0m"},{"block_id":"user","kind":"user","text":"Thinking","title":"read_file"}],"status":{"phase":"thinking","label":{"_reirin_localized":{"catalog":"output","id":"activity_thinking","args":[]}},"target":"Thinking"},"draft":{"revision":0,"text":"Thinking","attachments":[],"skills":[]},"interactions":[],"raw":{"status":{"phase":"thinking","label":"Thinking"}}}
    , .{});
    defer parsed.deinit();
    var status_event: std.json.Value = .{ .object = .empty };
    defer status_event.object.deinit(allocator);
    try status_event.object.put(allocator, "type", .{ .string = "status" });
    try status_event.object.put(allocator, "status", parsed.value.object.get("status").?);
    var block_event: std.json.Value = .{ .object = .empty };
    defer block_event.object.deinit(allocator);
    try block_event.object.put(allocator, "type", .{ .string = "block_updated" });
    try block_event.object.put(allocator, "block", parsed.value.object.get("blocks").?.array.items[0]);

    var canonical: ?[]u8 = null;
    defer if (canonical) |bytes| allocator.free(bytes);
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        const snapshot_json = try snapshot(allocator, parsed.value, locale);
        defer allocator.free(snapshot_json);
        const status_json = try event(allocator, "s", .{ .seq = 6, .event = status_event }, locale);
        defer allocator.free(status_json);
        const block_json = try event(allocator, "s", .{ .seq = 7, .event = block_event }, locale);
        defer allocator.free(block_json);
        var projected = try std.json.parseFromSlice(std.json.Value, allocator, snapshot_json, .{});
        defer projected.deinit();
        var live_status = try std.json.parseFromSlice(std.json.Value, allocator, status_json, .{});
        defer live_status.deinit();
        var live_block = try std.json.parseFromSlice(std.json.Value, allocator, block_json, .{});
        defer live_block.deinit();

        const snapshot_status = projected.value.object.getPtr("status").?;
        const snapshot_tool = &projected.value.object.getPtr("blocks").?.array.items[0];
        const actual_status = try encodeValue(allocator, snapshot_status.*);
        defer allocator.free(actual_status);
        const expected_status = try encodeValue(allocator, live_status.value.object.get("params").?.object.get("status").?);
        defer allocator.free(expected_status);
        try std.testing.expectEqualStrings(expected_status, actual_status);
        try std.testing.expectEqualStrings(i18n.output.text(locale, .activity_thinking), snapshot_status.object.get("label").?.string);
        const actual_tool = try encodeValue(allocator, snapshot_tool.*);
        defer allocator.free(actual_tool);
        const expected_tool = try encodeValue(allocator, live_block.value.object.get("params").?.object.get("block").?);
        defer allocator.free(expected_tool);
        try std.testing.expectEqualStrings(expected_tool, actual_tool);
        try std.testing.expectEqualStrings(i18n.tools.text(locale, .reading), snapshot_tool.object.get("title").?.string);
        try std.testing.expectEqualStrings("Thinking", snapshot_tool.object.get("output").?.string);

        _ = snapshot_status.object.orderedRemove("label");
        _ = snapshot_tool.object.orderedRemove("title");
        const without_labels = try encodeValue(allocator, projected.value);
        if (canonical) |expected| {
            defer allocator.free(without_labels);
            try std.testing.expectEqualStrings(expected, without_labels);
        } else canonical = without_labels;
        try std.testing.expect(std.mem.findScalar(u8, snapshot_json, '\n') == null);
    }
    try std.testing.expect(parsed.value.object.get("status").?.object.get("label").?.object.contains("_reirin_localized"));
    try std.testing.expect(parsed.value.object.get("blocks").?.array.items[0].object.get("title").?.object.contains("_reirin_localized"));
    try std.testing.expectError(error.InvalidSnapshotPayload, snapshot(allocator, .null, .en));
}

test "snapshot and event encoders preserve custom retry status labels in every locale" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"status":{"phase":"thinking","label":"Retrying request 2 in 3s\u001b[0m","target":"provider"},"blocks":[]}
    , .{});
    defer parsed.deinit();
    var payload: std.json.Value = .{ .object = .empty };
    defer payload.object.deinit(allocator);
    try payload.object.put(allocator, "type", .{ .string = "status" });
    try payload.object.put(allocator, "status", parsed.value.object.get("status").?);
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        const snapshot_json = try snapshot(allocator, parsed.value, locale);
        defer allocator.free(snapshot_json);
        const event_json = try event(allocator, "s", .{ .seq = 1, .event = payload }, locale);
        defer allocator.free(event_json);
        var projected_snapshot = try std.json.parseFromSlice(std.json.Value, allocator, snapshot_json, .{});
        defer projected_snapshot.deinit();
        var projected_event = try std.json.parseFromSlice(std.json.Value, allocator, event_json, .{});
        defer projected_event.deinit();
        try std.testing.expectEqualStrings("Retrying request 2 in 3s", projected_snapshot.value.object.get("status").?.object.get("label").?.string);
        try std.testing.expectEqualStrings("Retrying request 2 in 3s", projected_event.value.object.get("params").?.object.get("status").?.object.get("label").?.string);
    }
}

test "explicit permission metadata renders identically in snapshots and events" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"interaction_id":"permission","kind":"permission","title":{"_reirin_localized":{"catalog":"ui_approval","id":"title","args":[]}},"prompt":{"_reirin_localized":{"catalog":"ui_approval","id":"question_generic","args":[]}},"origin":{"kind":"root","label":"Permission needed"},"action":{"tool":"Deny","summary":"Permission needed","detail":"Allow once","targets":["Allow for this session"]},"choices":[{"id":"once-id","label":{"_reirin_localized":{"catalog":"acp","id":"allow_once","args":[]}},"scope":"once"},{"id":"always-id","label":{"_reirin_localized":{"catalog":"acp","id":"allow_session","args":[]}},"scope":"always"},{"id":"deny-id","label":{"_reirin_localized":{"catalog":"acp","id":"reject","args":[]}},"scope":"deny"},{"id":"remember-deny-id","label":"Remember deny for this saved session","scope":"deny_always"},{"id":"custom","label":"Custom Allow once","scope":"once"},{"id":"literal","label":"Allow once","scope":"once"}],"raw":{"choices":[{"id":"once","label":"Allow once","scope":"once"}]}}
    , .{});
    defer parsed.deinit();
    var payload: std.json.Value = .{ .object = .empty };
    defer payload.object.deinit(allocator);
    try payload.object.put(allocator, "type", .{ .string = "interaction_opened" });
    try payload.object.put(allocator, "interaction", parsed.value);
    var root: std.json.Value = .{ .object = .empty };
    defer root.object.deinit(allocator);
    var pending = std.json.Array.init(allocator);
    defer pending.deinit();
    try pending.append(parsed.value);
    try root.object.put(allocator, "interactions", .{ .array = pending });

    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        const snapshot_json = try snapshot(allocator, root, locale);
        defer allocator.free(snapshot_json);
        const event_json = try event(allocator, "s", .{ .seq = 1, .event = payload }, locale);
        defer allocator.free(event_json);
        var projected_snapshot = try std.json.parseFromSlice(std.json.Value, allocator, snapshot_json, .{});
        defer projected_snapshot.deinit();
        var projected_event = try std.json.parseFromSlice(std.json.Value, allocator, event_json, .{});
        defer projected_event.deinit();
        const interaction = projected_snapshot.value.object.get("interactions").?.array.items[0];
        const expected_json = try encodeValue(allocator, interaction);
        defer allocator.free(expected_json);
        const actual_json = try encodeValue(allocator, projected_event.value.object.get("params").?.object.get("interaction").?);
        defer allocator.free(actual_json);
        try std.testing.expectEqualStrings(expected_json, actual_json);
        try std.testing.expectEqualStrings(i18n.ui_approval.text(locale, .title), interaction.object.get("title").?.string);
        try std.testing.expectEqualStrings(i18n.ui_approval.text(locale, .question_generic), interaction.object.get("prompt").?.string);
        const choices = interaction.object.get("choices").?.array.items;
        const expected_labels = [_][]const u8{
            i18n.acp.text(locale, .allow_once),
            i18n.acp.text(locale, .allow_session),
            i18n.acp.text(locale, .reject),
            "Remember deny for this saved session",
            "Custom Allow once",
            "Allow once",
        };
        const scopes = [_][]const u8{ "once", "always", "deny", "deny_always", "once", "once" };
        for (choices, expected_labels, scopes) |choice, expected_label, scope| {
            try std.testing.expectEqualStrings(expected_label, choice.object.get("label").?.string);
            try std.testing.expectEqualStrings(scope, choice.object.get("scope").?.string);
        }
        try std.testing.expectEqualStrings("once-id", choices[0].object.get("id").?.string);
        try std.testing.expectEqualStrings("Allow once", interaction.object.get("action").?.object.get("detail").?.string);
        try std.testing.expectEqualStrings("Permission needed", interaction.object.get("origin").?.object.get("label").?.string);
        try std.testing.expectEqualStrings("Allow once", interaction.object.get("raw").?.object.get("choices").?.array.items[0].object.get("label").?.string);
    }
    try std.testing.expect(parsed.value.object.get("title").?.object.contains("_reirin_localized"));
    try std.testing.expect(parsed.value.object.get("choices").?.array.items[0].object.get("label").?.object.contains("_reirin_localized"));
}

test "interaction localization leaves custom permission titles and arbitrary wizard text raw" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "permission", "question", "secret", "confirm", "form", "choice", "elicitation", "extension" }) |kind| {
        const input = try std.json.Stringify.valueAlloc(allocator, .{
            .kind = kind,
            .title = "Permission needed",
            .prompt = "Would you like to allow this action?",
            .field_label = "Permission needed",
            .submit_label = "Permission needed",
            .options = &.{.{ .id = "x", .label = "Allow once", .scope = "once" }},
            .choices = &.{.{ .id = "x", .label = "Allow once", .scope = "once" }},
        }, .{});
        defer allocator.free(input);
        var interaction = try std.json.parseFromSlice(std.json.Value, allocator, input, .{});
        defer interaction.deinit();
        var payload: std.json.Value = .{ .object = .empty };
        defer payload.object.deinit(allocator);
        try payload.object.put(allocator, "type", .{ .string = "interaction_opened" });
        try payload.object.put(allocator, "interaction", interaction.value);
        const en = try event(allocator, "s", .{ .seq = 1, .event = payload }, .en);
        defer allocator.free(en);
        for ([_]i18n.Locale{ .zh, .ja }) |locale| {
            const localized = try event(allocator, "s", .{ .seq = 1, .event = payload }, locale);
            defer allocator.free(localized);
            try std.testing.expectEqualStrings(en, localized);
        }
    }
}

test "semantic text renders recursively with typed arguments concat and terminal sanitization" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"nested":[{"_reirin_localized":{"catalog":"ui_approval","id":"title_subagent","args":["\u001b[31mworker\u001b[0m"]}},{"_reirin_localized":{"catalog":"ui_approval","id":"request_owner","args":[4,9]}},{"_reirin_localized":{"parts":["literal ",{"_reirin_localized":{"catalog":"output","id":"activity_thinking","args":[]}}]}}],"literal":"worker needs permission","catalog":"ui_approval","id":"title_subagent","args":["worker"]}
    , .{});
    defer parsed.deinit();
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        const line = try snapshot(allocator, parsed.value, locale);
        defer allocator.free(line);
        var projected = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        defer projected.deinit();
        const values = projected.value.object.get("nested").?.array.items;
        var expected_title: std.Io.Writer.Allocating = .init(allocator);
        defer expected_title.deinit();
        try i18n.ui_approval.format(&expected_title.writer, locale, .title_subagent, .{"worker"});
        try std.testing.expectEqualStrings(expected_title.written(), values[0].string);
        var expected_owner: std.Io.Writer.Allocating = .init(allocator);
        defer expected_owner.deinit();
        try i18n.ui_approval.format(&expected_owner.writer, locale, .request_owner, .{ @as(i64, 4), @as(i64, 9) });
        try std.testing.expectEqualStrings(expected_owner.written(), values[1].string);
        const expected_concat = try std.fmt.allocPrint(allocator, "literal {s}", .{i18n.output.text(locale, .activity_thinking)});
        defer allocator.free(expected_concat);
        try std.testing.expectEqualStrings(expected_concat, values[2].string);
        try std.testing.expectEqualStrings("worker needs permission", projected.value.object.get("literal").?.string);
        try std.testing.expectEqualStrings("ui_approval", projected.value.object.get("catalog").?.string);
        try std.testing.expect(std.mem.find(u8, line, "_reirin_localized") == null);
        try std.testing.expect(std.mem.find(u8, line, "\\u001b") == null);
        try std.testing.expect(std.mem.findScalar(u8, line, '\n') == null);
    }
    const generic = try encodeValue(allocator, parsed.value);
    defer allocator.free(generic);
    const english = try snapshot(allocator, parsed.value, .en);
    defer allocator.free(english);
    try std.testing.expectEqualStrings(english, generic);
}

test "semantic rows render aligned per connection locale and never reach the wire" {
    const allocator = std.testing.allocator;
    const body: localized_text.LocalizedText = .{ .rows = &.{
        .{ .label = localized_text.text(.output, "row_model"), .value = .{ .literal = "\u{1b}[31malpha" } },
        .{ .label = localized_text.text(.output, "row_workspace"), .value = .{ .literal = "/tmp" } },
    } };
    const json = try std.json.Stringify.valueAlloc(allocator, .{ .notice = body }, .{});
    defer allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    for ([_]i18n.Locale{ .en, .zh }) |locale| {
        const line = try snapshot(allocator, parsed.value, locale);
        defer allocator.free(line);
        try std.testing.expect(std.mem.find(u8, line, "_reirin_localized") == null);
        try std.testing.expect(std.mem.find(u8, line, "\\u001b") == null);
        var projected = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        defer projected.deinit();
        const notice = projected.value.object.get("notice").?.string;
        const expected = switch (locale) {
            .zh => "模型    alpha\n工作区  /tmp\n",
            else => "Model      alpha\nWorkspace  /tmp\n",
        };
        try std.testing.expectEqualStrings(expected, notice);
    }
}

test "encoders reject malformed semantic markers instead of leaking metadata to the wire" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "{\"_reirin_localized\":null}",
        "{\"_reirin_localized\":{\"catalog\":\"unknown_catalog\",\"id\":\"title\",\"args\":[]}}",
        "{\"_reirin_localized\":{\"catalog\":\"ui_approval\",\"id\":\"unknown_message\",\"args\":[]}}",
        "{\"_reirin_localized\":{\"catalog\":\"ui_approval\",\"id\":\"title_subagent\",\"args\":[{}]}}",
    }) |marker| {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, marker, .{});
        defer parsed.deinit();
        var payload: std.json.Value = .{ .object = .empty };
        defer payload.object.deinit(allocator);
        try payload.object.put(allocator, "type", .{ .string = "status" });
        try payload.object.put(allocator, "label", parsed.value);
        try std.testing.expectError(error.InvalidLocalizedText, event(allocator, "s", .{ .seq = 1, .event = payload }, .zh));
        try std.testing.expectError(error.InvalidLocalizedText, snapshot(allocator, payload, .ja));
        try std.testing.expectError(error.InvalidLocalizedText, encodeValue(allocator, payload));
    }
}

test "event and generic encoders replace invalid UTF8 and preserve valid multilingual text" {
    const allocator = std.testing.allocator;
    const replacement = "\xef\xbf\xbd";
    const cases = [_]struct { raw: []const u8, expected: []const u8 }{
        .{ .raw = "a\xffé\x80z", .expected = "a" ++ replacement ++ "é" ++ replacement ++ "z" },
        .{ .raw = "x\xe2\x82", .expected = "x" ++ replacement ++ replacement },
        .{ .raw = "\xc0\xaf", .expected = replacement ** 2 },
        .{ .raw = "\xed\xa0\x80", .expected = replacement ** 3 },
        .{ .raw = "\xf4\x90\x80\x80", .expected = replacement ** 4 },
        .{ .raw = "é汉😀", .expected = "é汉😀" },
        .{ .raw = "\x00\x01\x07A\x1b[31mB\x1b[0m\t\n\r", .expected = "AB\t\n\r" },
        .{ .raw = "\x1b]52;c;\xff\x07safe", .expected = "safe" },
    };
    var values = std.json.Array.init(allocator);
    defer values.deinit();
    for (cases) |case| try values.append(.{ .string = case.raw });
    var payload: std.json.Value = .{ .object = .empty };
    defer payload.object.deinit(allocator);
    try payload.object.put(allocator, "type", .{ .string = "extension_event" });
    try payload.object.put(allocator, "ke\xffy", .{ .array = values });
    const generic = try encodeValue(allocator, payload);
    defer allocator.free(generic);
    try std.testing.expect(std.unicode.utf8ValidateSlice(generic));
    try std.testing.expect(std.mem.find(u8, generic, "\\ufffd") != null);
    var parsed_generic = try std.json.parseFromSlice(std.json.Value, allocator, generic, .{});
    defer parsed_generic.deinit();
    for (cases, parsed_generic.value.object.get("ke" ++ replacement ++ "y").?.array.items) |case, value|
        try std.testing.expectEqualStrings(case.expected, value.string);

    var log = event_log.EventLog.init(allocator);
    defer log.deinit();
    _ = try log.append(payload);
    const live = try event(allocator, "session\xff", log.replay(0).events[0], .ja);
    defer allocator.free(live);
    try std.testing.expect(std.unicode.utf8ValidateSlice(live));
    var parsed_live = try std.json.parseFromSlice(std.json.Value, allocator, live, .{});
    defer parsed_live.deinit();
    const params = parsed_live.value.object.get("params").?.object;
    try std.testing.expectEqualStrings("session" ++ replacement, params.get("session_id").?.string);
    for (cases, params.get("ke" ++ replacement ++ "y").?.array.items) |case, value|
        try std.testing.expectEqualStrings(case.expected, value.string);
}

test "snapshot writer matches allocated bytes and exact output bounds in every locale" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"seq":9,"blocks":[{"block_id":"tool","kind":"tool","title":{"_reirin_localized":{"catalog":"tools","id":"reading","args":[]}},"output":"placeholder"}],"status":{"phase":"thinking","label":{"_reirin_localized":{"catalog":"output","id":"activity_thinking","args":[]}}},"raw":{"literal":"Thinking","nested":["\u001b]8;;https://example.com\u0007link\u001b]8;;\u0007","\"quoted\"\n\t\\"]}}
    , .{});
    defer parsed.deinit();
    parsed.value.object.getPtr("blocks").?.array.items[0].object.getPtr("output").?.* = .{ .string = "\x1b[31m你好\x1b[0m\xffé😀" };
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        const expected = try snapshot(allocator, parsed.value, locale);
        defer allocator.free(expected);
        const storage = try allocator.alloc(u8, expected.len);
        defer allocator.free(storage);
        var writer: std.Io.Writer = .fixed(storage);
        try writeSnapshot(allocator, &writer, parsed.value, locale);
        try std.testing.expectEqualStrings(expected, writer.buffered());
        try std.testing.expect(std.unicode.utf8ValidateSlice(writer.buffered()));
        try std.testing.expect(std.mem.findScalar(u8, writer.buffered(), '\n') == null);
        try std.testing.expect(std.mem.find(u8, writer.buffered(), "_reirin_localized") == null);
        var projected = try std.json.parseFromSlice(std.json.Value, allocator, writer.buffered(), .{});
        defer projected.deinit();
        try std.testing.expectEqualStrings("你好\xef\xbf\xbdé😀", projected.value.object.get("blocks").?.array.items[0].object.get("output").?.string);
        try std.testing.expectEqualStrings(i18n.output.text(locale, .activity_thinking), projected.value.object.get("status").?.object.get("label").?.string);
        try std.testing.expectEqualStrings("Thinking", projected.value.object.get("raw").?.object.get("literal").?.string);

        var short: std.Io.Writer = .fixed(storage[0 .. storage.len - 1]);
        try std.testing.expectError(error.WriteFailed, writeSnapshot(allocator, &short, parsed.value, locale));
    }
}

test "snapshot writer streams large borrowed values within a fixed scratch allocator" {
    try @import("test_tier").requireSlow();
    const allocator = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const source = arena.allocator();
    const output = try source.alloc(u8, 256 * 1024);
    @memset(output, 'x');
    var blocks = std.json.Array.init(source);
    var block_bytes: usize = 0;
    for (0..8) |index| {
        const id = try std.fmt.allocPrint(source, "block-{d}", .{index});
        var block: std.json.ObjectMap = .empty;
        try block.put(source, "block_id", .{ .string = id });
        try block.put(source, "kind", .{ .string = "tool" });
        try block.put(source, "output", .{ .string = output });
        try blocks.append(.{ .object = block });
        block_bytes += "{\"block_id\":\"".len + id.len + "\",\"kind\":\"tool\",\"output\":\"".len + output.len + "\"}".len;
        if (index != 0) block_bytes += 1;
    }
    const status = try std.json.parseFromSlice(std.json.Value, source,
        \\{"phase":"thinking","label":{"_reirin_localized":{"catalog":"output","id":"activity_thinking","args":[]}}}
    , .{});
    var value: std.json.Value = .{ .object = .empty };
    try value.object.put(source, "seq", .{ .integer = 7 });
    try value.object.put(source, "blocks", .{ .array = blocks });
    try value.object.put(source, "status", status.value);
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        var scratch: [16 * 1024]u8 = undefined;
        var bounded: std.heap.FixedBufferAllocator = .init(&scratch);
        var buffer: [128]u8 = undefined;
        var counter: std.Io.Writer.Discarding = .init(&buffer);
        try writeSnapshot(bounded.allocator(), &counter.writer, value, locale);
        const expected = "{\"seq\":7,\"blocks\":[".len + block_bytes + "],\"status\":{\"phase\":\"thinking\",\"label\":\"".len + i18n.output.text(locale, .activity_thinking).len + "\"}}".len;
        try std.testing.expectEqual(@as(u64, @intCast(expected)), counter.fullCount());
        try std.testing.expect(counter.fullCount() > scratch.len * 100);
    }
}

test "snapshot writer propagates writer and semantic failures without fallback" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"seq\":1,\"blocks\":[]}", .{});
    defer parsed.deinit();
    var failing: std.Io.Writer = .failing;
    try std.testing.expectError(error.WriteFailed, writeSnapshot(allocator, &failing, parsed.value, .en));

    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try std.testing.expectError(error.InvalidSnapshotPayload, writeSnapshot(allocator, &writer, .null, .en));
    try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
    var invalid = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"status":{"label":{"_reirin_localized":{"catalog":"output","id":"missing_message","args":[]}}}}
    , .{});
    defer invalid.deinit();
    var counter: std.Io.Writer.Discarding = .init(&buffer);
    try std.testing.expectError(error.InvalidLocalizedText, writeSnapshot(allocator, &counter.writer, invalid.value, .ja));
}

test "compact raw replay encoder matches live JSON stream across every locale" {
    const allocator = std.testing.allocator;
    const payloads = [_][]const u8{
        \\{"type":"block_added","block":{"block_id":"a","kind":"assistant","text":"Hello","streaming":true}}
        ,
        \\{"type":"block_text_delta","block_id":"a","field":"text","delta":"\u001b[31m world\u001b[0m"}
        ,
        \\{"type":"status","status":{"phase":"thinking","label":{"_reirin_localized":{"catalog":"output","id":"activity_thinking","args":[]}},"target":"Thinking"}}
        ,
        \\{"type":"usage","usage":{"input_tokens":7,"cost_usd":0.25}}
        ,
    };
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        var log = event_log.CompactEventLog.init(allocator);
        defer log.deinit();
        var live: std.ArrayList([]u8) = .empty;
        defer {
            for (live.items) |line| allocator.free(line);
            live.deinit(allocator);
        }
        for (payloads) |payload| {
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
            defer parsed.deinit();
            const seq = try log.append(parsed.value);
            const line = try event(allocator, "session-a", .{ .seq = seq, .event = parsed.value }, locale);
            errdefer allocator.free(line);
            try live.append(allocator, line);
        }
        var iter = log.replayRaw(0).events;
        try std.testing.expectEqual(live.items.len, iter.len());
        var scratch: std.heap.ArenaAllocator = .init(allocator);
        defer scratch.deinit();
        var idx: usize = 0;
        while (iter.next()) |raw| : (idx += 1) {
            const actual = try eventJsonForWithScratch(allocator, &scratch, "session-a", raw, locale, .display);
            defer allocator.free(actual);
            try std.testing.expectEqualStrings(live.items[idx], actual);
        }
    }
}
