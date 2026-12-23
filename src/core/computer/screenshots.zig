//! Request-only computer screenshot and superseded scene history projections.
const std = @import("std");
const types = @import("../shared/types.zig");
const result_store = @import("../session/result_store.zig");
const session_child_store = @import("../session/session_child_store.zig");
const context_limits = @import("../config/context_limits.zig");
const Allocator = std.mem.Allocator;

pub const omitted_note = "[Computer screenshots omitted; text observation retained.]\n";
const retained_images: usize = 3;
const prune_turns: usize = 25;
const prune_results: usize = 40;
const keep_results: usize = 8;

const DesktopSceneResult = struct {
    action: []const u8,
    machine: ?[]const u8,
    text: []const u8,
    failed: bool,
};

fn is_scene_result(message: types.ChatMessage) bool {
    return message.role == .tool and std.mem.eql(u8, message.tool_name orelse "", "desktop") and
        (if (message.tool_result_memory) |memory| memory.native == null else true);
}

fn is_superseded_scene_line(line: []const u8) bool {
    if (std.mem.startsWith(u8, line, "find ") or std.mem.startsWith(u8, line, "ask ")) return true;
    if (line.len < 5 or line[0] != 's') return false;
    var index: usize = 1;
    while (index < line.len and std.ascii.isDigit(line[index])) : (index += 1) {}
    if (index == 1 or index == line.len or line[index] != ':') return false;
    index += 1;
    const element_start = index;
    while (index < line.len and std.ascii.isDigit(line[index])) : (index += 1) {}
    return index > element_start and index < line.len and line[index] == ' ';
}

fn omit_scene_lines(arena: Allocator, text: []const u8) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (is_superseded_scene_line(line)) break;
    } else return null;

    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    lines.reset();
    var offset: usize = 0;
    var removed: usize = 0;
    var last_newline = false;
    while (lines.next()) |line| {
        const newline = offset + line.len < text.len;
        offset += line.len + @intFromBool(newline);
        if (is_superseded_scene_line(line)) {
            removed += 1;
            last_newline = newline;
            continue;
        }
        if (removed > 0) {
            try out.writer.print("[{d} superseded scene lines omitted]", .{removed});
            if (last_newline) try out.writer.writeByte('\n');
            removed = 0;
        }
        try out.writer.writeAll(line);
        if (newline) try out.writer.writeByte('\n');
    }
    if (removed > 0) {
        try out.writer.print("[{d} superseded scene lines omitted]", .{removed});
        if (last_newline) try out.writer.writeByte('\n');
    }
    return try out.toOwnedSlice();
}

fn omit_scene_result(arena: Allocator, content: []const u8) !?[]const u8 {
    const parsed = std.json.parseFromSlice([]DesktopSceneResult, arena, content, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        // Tool result limits may have cut through the JSON envelope.
        return null;
    };
    defer parsed.deinit();
    var changed = false;
    for (parsed.value) |*result| {
        if (try omit_scene_lines(arena, result.text)) |text| {
            result.text = text;
            changed = true;
        }
    }
    if (!changed) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    try std.json.Stringify.value(parsed.value, .{}, &out.writer);
    return try out.toOwnedSlice();
}

/// Arena-owned, request-only projection, including the active turn's desktop
/// results. Retain eight scenes at each forty-result checkpoint, then leave
/// that projected prefix byte-identical until the next checkpoint. Superseded
/// element IDs are already invalid for actions after the runtime retains a
/// newer scene. Images, handles, and durable history remain untouched.
/// Prefix-signed replay must be dropped after edits; chat-completions reasoning
/// is not prefix-signed and must instead be retained by passing false.
pub fn project_scene_history(
    arena: Allocator,
    messages: []const types.ChatMessage,
    drop_later_replay: bool,
) ![]const types.ChatMessage {
    var count: usize = 0;
    for (messages) |message| {
        if (is_scene_result(message)) count += 1;
    }
    const checkpoint = count - count % prune_results;
    if (checkpoint == 0) return messages;
    const prune_before = checkpoint - keep_results;
    var projected: ?[]types.ChatMessage = null;
    var ordinal: usize = 0;
    var replay_start = messages.len;
    for (messages, 0..) |message, index| {
        if (!is_scene_result(message)) continue;
        if (ordinal == prune_before) break;
        ordinal += 1;
        const content = try omit_scene_result(arena, message.content orelse continue) orelse continue;
        if (projected == null) {
            projected = try arena.dupe(types.ChatMessage, messages);
            replay_start = index + 1;
        }
        projected.?[index].content = content;
        var memory = message.tool_result_memory orelse types.ToolResultMemory{};
        memory.truncated = true;
        projected.?[index].tool_result_memory = memory;
    }
    const owned = projected orelse return messages;
    if (!drop_later_replay) return owned;
    var retained = replay_start;
    for (owned[replay_start..], replay_start..) |*message, index| {
        const had_replay = message.provider_replay != null;
        message.provider_replay = null;
        if (had_replay and message.role == .assistant and message.tool_calls.len == 0 and
            (message.content == null or message.content.?.len == 0)) continue;
        if (retained != index) owned[retained] = message.*;
        retained += 1;
    }
    return owned[0..retained];
}

/// Tool names and native result metadata are host-owned provenance. Never
/// infer screenshot identity from output text, MIME type, or artifact name.
pub fn is_desktop_result(message: types.ChatMessage) bool {
    return message.role == .tool and (std.mem.eql(u8, message.tool_name orelse "", "desktop") or
        if (message.tool_result_memory) |memory| memory.native != null else false);
}

fn has_screenshots(message: types.ChatMessage) bool {
    if (!is_desktop_result(message)) return false;
    const memory = message.tool_result_memory orelse return false;
    return memory.tool_images.len > 0 or memory.tool_image_handle != null;
}

fn starts_turn(message: types.ChatMessage) bool {
    return message.role == .user and message.context_origin == .user_turn and !message.restored_steering;
}

fn checkpoint_end(history: []const types.ChatMessage) usize {
    var turns: usize = 0;
    for (history) |message| if (starts_turn(message)) {
        turns += 1;
    };
    const checkpoint = turns - turns % prune_turns;
    if (checkpoint == 0) return 0;
    turns = 0;
    for (history, 0..) |message, index| {
        if (!starts_turn(message)) continue;
        turns += 1;
        if (turns > checkpoint) return index;
    }
    return history.len;
}

fn omit_images(arena: Allocator, message: types.ChatMessage, kept: []const types.ToolImage, text_limit: ?usize) !types.ChatMessage {
    var projected = message;
    var memory = projected.tool_result_memory.?;
    memory.tool_images = kept;
    // A projected-away handle must not be rehydrated later in the request.
    memory.tool_image_handle = null;
    const content = message.content orelse "";
    const limit = text_limit orelse std.math.maxInt(usize);
    const keep = context_limits.utf8PrefixLength(content, limit -| omitted_note.len);
    memory.truncated = memory.truncated or keep < content.len;
    projected.tool_result_memory = memory;
    projected.content = try std.mem.concat(arena, u8, &.{ omitted_note[0..@min(limit, omitted_note.len)], content[0..keep] });
    return projected;
}

const HistoryBudget = struct {
    machines: std.StringHashMapUnmanaged(usize) = .empty,
    unnamed: usize = 0,

    fn retain(self: *HistoryBudget, arena: Allocator, machine: ?[]const u8) !bool {
        const count = if (machine) |name| count: {
            const entry = try self.machines.getOrPut(arena, name);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            break :count entry.value_ptr;
        } else &self.unnamed;
        if (count.* == retained_images) return false;
        count.* += 1;
        return true;
    }
};

/// Arena-owned shallow request projection; archive messages/payloads stay
/// untouched. `history_end` excludes the active request and all its tool steps.
/// At each 25-completed-turn boundary retain the newest three screenshot images
/// per machine before that boundary. Absent provenance shares one unnamed bucket.
/// Later images accumulate until the next checkpoint, keeping earlier request
/// bytes identical between prunes, including on resume. Stored batches must be
/// inspected to discover machines that have no newer screenshots.
pub fn project_history(
    arena: Allocator,
    messages: []const types.ChatMessage,
    history_end: usize,
    capability: ?*session_child_store.SessionChildCapability,
    text_limit: usize,
) ![]const types.ChatMessage {
    const end = checkpoint_end(messages[0..@min(history_end, messages.len)]);
    if (end == 0) return messages;
    var projected: ?[]types.ChatMessage = null;
    var budget: HistoryBudget = .{};
    var replay_start = messages.len;
    defer budget.machines.deinit(arena);
    var index = end;
    while (index > 0) {
        index -= 1;
        const source = messages[index];
        if (!has_screenshots(source)) continue;
        var loaded = false;
        var memory = source.tool_result_memory.?;
        if (memory.tool_images.len == 0) {
            if (capability) |storage| {
                memory.tool_images = result_store.loadToolImages(arena, storage, memory.tool_image_handle.?) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    // Missing provenance belongs only to the unnamed bucket.
                    // Keep the ordinary materializer's unavailable-artifact report
                    // while reserving a slot rather than promoting older images.
                    if (!try budget.retain(arena, null)) {
                        if (projected == null) projected = try arena.dupe(types.ChatMessage, messages);
                        projected.?[index] = try omit_images(arena, source, &.{}, text_limit);
                        replay_start = index + 1;
                    }
                    continue;
                };
                loaded = true;
            } else {
                if (!try budget.retain(arena, null)) {
                    if (projected == null) projected = try arena.dupe(types.ChatMessage, messages);
                    projected.?[index] = try omit_images(arena, source, &.{}, text_limit);
                    replay_start = index + 1;
                }
                continue;
            }
        }
        var kept: ?[]types.ToolImage = null;
        var kept_count: usize = 0;
        var omitted = false;
        var image_index = memory.tool_images.len;
        while (image_index > 0) {
            image_index -= 1;
            const image = memory.tool_images[image_index];
            if (!try budget.retain(arena, image.machine)) {
                if (!omitted and kept_count > 0) {
                    kept = try arena.alloc(types.ToolImage, memory.tool_images.len);
                    @memcpy(kept.?[memory.tool_images.len - kept_count ..], memory.tool_images[image_index + 1 ..]);
                }
                omitted = true;
                continue;
            }
            if (omitted and kept == null) kept = try arena.alloc(types.ToolImage, memory.tool_images.len);
            kept_count += 1;
            if (kept) |images| images[memory.tool_images.len - kept_count] = image;
        }
        if (omitted) {
            if (projected == null) projected = try arena.dupe(types.ChatMessage, messages);
            const images = if (kept) |images| images[images.len - kept_count ..] else &.{};
            projected.?[index] = try omit_images(arena, source, images, text_limit);
            replay_start = index + 1;
        } else if (loaded) {
            if (projected == null) projected = try arena.dupe(types.ChatMessage, messages);
            projected.?[index].tool_result_memory = memory;
        }
    }
    if (projected) |owned| {
        // Pruning changes the prefix of every later opaque provider replay.
        // Drop whole replay blocks in this request, never in durable history.
        var retained = replay_start;
        for (owned[replay_start..], replay_start..) |*message, message_index| {
            const had_replay = message.provider_replay != null;
            message.provider_replay = null;
            // Replay-only assistant rows have no wire content after stripping.
            if (had_replay and message.role == .assistant and message.tool_calls.len == 0 and
                (message.content == null or message.content.?.len == 0)) continue;
            if (retained != message_index) owned[retained] = message.*;
            retained += 1;
        }
        return owned[0..retained];
    }
    return messages;
}

/// Arena-owned text only when projecting a computer screenshot. Other image
/// sources retain the existing compactor rejection and pricing policy.
pub fn project_compaction_message(arena: Allocator, message: types.ChatMessage) !types.ChatMessage {
    if (!has_screenshots(message)) return message;
    return omit_images(arena, message, &.{}, null);
}

const test_image = types.ToolImage{ .data = @constCast("cG5n"), .mime_type = @constCast("image/png") };

fn test_messages(messages: []types.ChatMessage) void {
    for (0..messages.len / 2) |index| {
        messages[index * 2] = .{ .role = .user, .content = "observe", .context_origin = .user_turn };
        messages[index * 2 + 1] = .{ .role = .tool, .tool_name = "desktop", .content = "snapshot 7; scale 0.5", .tool_result_memory = .{ .tool_images = &.{test_image} } };
    }
    messages[messages.len - 1] = .{ .role = .user, .content = "current request" };
}

test "computer screenshot history prunes at 25 completed turns and preserves prefix between checkpoints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var messages: [103]types.ChatMessage = undefined;
    test_messages(&messages);
    const before = try project_history(alloc, messages[0..49], 48, null, 1024);
    try std.testing.expect(before.ptr == messages[0..].ptr);
    const at_25 = try project_history(alloc, messages[0..51], 50, null, 1024);
    for (0..25) |index| {
        const message = at_25[index * 2 + 1];
        try std.testing.expectEqual(@as(usize, if (index < 22) 0 else 1), message.tool_result_memory.?.tool_images.len);
        if (index < 22) {
            try std.testing.expect(std.mem.startsWith(u8, message.content.?, omitted_note));
            try std.testing.expect(std.mem.endsWith(u8, message.content.?, "snapshot 7; scale 0.5"));
        }
    }
    const at_49 = try project_history(alloc, messages[0..99], 98, null, 1024);
    for (at_25[0..50], at_49[0..50]) |earlier, later| {
        try std.testing.expectEqualStrings(earlier.content.?, later.content.?);
        try std.testing.expectEqual(earlier.tool_result_memory != null, later.tool_result_memory != null);
        if (earlier.tool_result_memory) |memory| try std.testing.expectEqual(memory.tool_images.len, later.tool_result_memory.?.tool_images.len);
    }
    try std.testing.expectEqual(@as(usize, 1), at_49[97].tool_result_memory.?.tool_images.len);
    const at_50 = try project_history(alloc, messages[0..101], 100, null, 1024);
    for (0..50) |index| try std.testing.expectEqual(@as(usize, if (index < 47) 0 else 1), at_50[index * 2 + 1].tool_result_memory.?.tool_images.len);
    // A screenshot in the active turn is never part of the historical prune.
    const active = try project_history(alloc, &messages, 100, null, 1024);
    try std.testing.expectEqual(@as(usize, 1), active[101].tool_result_memory.?.tool_images.len);
    // Projection never mutates the archive or its inline payloads.
    try std.testing.expectEqual(@as(usize, 1), messages[1].tool_result_memory.?.tool_images.len);
}

test "native computer screenshots share desktop retention without name inference" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var messages: [51]types.ChatMessage = undefined;
    test_messages(&messages);
    for (0..25) |index| {
        const result = &messages[index * 2 + 1];
        result.tool_name = "computer";
        result.tool_result_memory.?.native = .{ .kind = .openai_computer, .acknowledged_safety_checks_json = "[]" };
    }
    const projected = try project_history(alloc, &messages, 50, null, 1024);
    for (0..25) |index| {
        const memory = projected[index * 2 + 1].tool_result_memory.?;
        try std.testing.expectEqual(@as(usize, if (index < 22) 0 else 1), memory.tool_images.len);
        try std.testing.expectEqual(types.NativeComputerKind.openai_computer, memory.native.?.kind);
        try std.testing.expectEqualStrings("[]", memory.native.?.acknowledged_safety_checks_json.?);
    }
    const compacted = try project_compaction_message(alloc, messages[49]);
    try std.testing.expectEqual(@as(usize, 0), compacted.tool_result_memory.?.tool_images.len);
    try std.testing.expect(compacted.tool_result_memory.?.native != null);
    var unrelated = messages[1];
    unrelated.tool_result_memory.?.native = null;
    try std.testing.expect(!is_desktop_result(unrelated));
    try std.testing.expect(!is_desktop_result(.{ .role = .user, .tool_result_memory = messages[1].tool_result_memory }));
    try std.testing.expectEqual(@as(usize, 1), messages[1].tool_result_memory.?.tool_images.len);
}

test "computer screenshot history retains newest three per machine across checkpoints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var messages: [103]types.ChatMessage = undefined;
    test_messages(&messages);
    const buildbox = types.ToolImage{ .data = test_image.data, .mime_type = test_image.mime_type, .machine = @constCast("buildbox") };
    const workstation = types.ToolImage{ .data = test_image.data, .mime_type = test_image.mime_type, .machine = @constCast("workstation") };
    for (0..51) |index| messages[index * 2 + 1].tool_result_memory.?.tool_images = if (index < 4) &.{buildbox} else &.{workstation};
    const at_25 = try project_history(alloc, messages[0..51], 50, null, 1024);
    for (0..25) |index| {
        const images = at_25[index * 2 + 1].tool_result_memory.?.tool_images;
        const retained = (index >= 1 and index < 4) or index >= 22;
        try std.testing.expectEqual(@as(usize, if (retained) 1 else 0), images.len);
        if (retained) try std.testing.expectEqualStrings(if (index < 4) "buildbox" else "workstation", images[0].machine.?);
    }
    const at_49 = try project_history(alloc, messages[0..99], 98, null, 1024);
    for (at_25[0..50], at_49[0..50]) |earlier, later| {
        try std.testing.expectEqualStrings(earlier.content.?, later.content.?);
        if (earlier.tool_result_memory) |memory| try std.testing.expectEqual(memory.tool_images.len, later.tool_result_memory.?.tool_images.len);
    }
    const at_50 = try project_history(alloc, &messages, 100, null, 1024);
    for (0..50) |index| {
        const retained = (index >= 1 and index < 4) or index >= 47;
        try std.testing.expectEqual(@as(usize, if (retained) 1 else 0), at_50[index * 2 + 1].tool_result_memory.?.tool_images.len);
    }
    try std.testing.expectEqual(@as(usize, 1), at_50[101].tool_result_memory.?.tool_images.len);
    try std.testing.expectEqualStrings("buildbox", messages[1].tool_result_memory.?.tool_images[0].machine.?);
}

test "computer screenshot history filters interleaved machines without reordering images" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var messages: [51]types.ChatMessage = undefined;
    test_messages(&messages);
    for (0..24) |index| messages[index * 2 + 1].tool_name = "read_file";
    const images = [_]types.ToolImage{
        .{ .data = @constCast("a0"), .mime_type = test_image.mime_type, .machine = @constCast("buildbox") },
        .{ .data = @constCast("b0"), .mime_type = test_image.mime_type, .machine = @constCast("workstation") },
        .{ .data = @constCast("a1"), .mime_type = test_image.mime_type, .machine = @constCast("buildbox") },
        .{ .data = @constCast("b1"), .mime_type = test_image.mime_type, .machine = @constCast("workstation") },
        .{ .data = @constCast("a2"), .mime_type = test_image.mime_type, .machine = @constCast("buildbox") },
        .{ .data = @constCast("b2"), .mime_type = test_image.mime_type, .machine = @constCast("workstation") },
        .{ .data = @constCast("a3"), .mime_type = test_image.mime_type, .machine = @constCast("buildbox") },
        .{ .data = @constCast("b3"), .mime_type = test_image.mime_type, .machine = @constCast("workstation") },
    };
    messages[49].tool_result_memory = .{ .tool_images = &images, .tool_image_handle = "image-result-whole-batch" };
    const projected = try project_history(alloc, &messages, 50, null, 1024);
    const memory = projected[49].tool_result_memory.?;
    try std.testing.expectEqual(@as(usize, 6), memory.tool_images.len);
    for (images[2..], memory.tool_images) |expected, actual| {
        try std.testing.expectEqualStrings(expected.data, actual.data);
        try std.testing.expectEqualStrings(expected.machine.?, actual.machine.?);
    }
    try std.testing.expect(memory.tool_image_handle == null);
    try std.testing.expect(std.mem.startsWith(u8, projected[49].content.?, omitted_note));
    try std.testing.expectEqual(@as(usize, 8), messages[49].tool_result_memory.?.tool_images.len);
}

test "computer screenshot legacy images use one unnamed bucket distinct from paired machines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var messages: [51]types.ChatMessage = undefined;
    test_messages(&messages);
    const named = types.ToolImage{ .data = test_image.data, .mime_type = test_image.mime_type, .machine = @constCast("local") };
    for (0..25) |index| if (index % 2 == 1) {
        messages[index * 2 + 1].tool_result_memory.?.tool_images = &.{named};
    };
    const projected = try project_history(alloc, &messages, 50, null, 1024);
    for (0..25) |index| {
        const images = projected[index * 2 + 1].tool_result_memory.?.tool_images;
        try std.testing.expectEqual(@as(usize, if (index >= 19) 1 else 0), images.len);
        if (images.len > 0) {
            if (index % 2 == 0) {
                try std.testing.expect(images[0].machine == null);
            } else try std.testing.expectEqualStrings("local", images[0].machine.?);
        }
    }
}

test "computer screenshot history counts images rather than results and drops old handles without loading" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var messages: [51]types.ChatMessage = undefined;
    test_messages(&messages);
    messages[1].tool_result_memory = .{ .tool_image_handle = "image-result-not-opened" };
    const images = [_]types.ToolImage{
        .{ .data = @constCast("old"), .mime_type = @constCast("image/png") },
        .{ .data = @constCast("new-1"), .mime_type = @constCast("image/png") },
        .{ .data = @constCast("new-2"), .mime_type = @constCast("image/png") },
        .{ .data = @constCast("new-3"), .mime_type = @constCast("image/png") },
    };
    messages[49].tool_result_memory = .{ .tool_images = &images, .tool_image_handle = "image-result-whole-batch" };
    const projected = try project_history(alloc, &messages, 50, null, 1024);
    try std.testing.expect(projected[1].tool_result_memory.?.tool_image_handle == null);
    try std.testing.expectEqual(@as(usize, 0), projected[47].tool_result_memory.?.tool_images.len);
    try std.testing.expectEqual(@as(usize, 3), projected[49].tool_result_memory.?.tool_images.len);
    try std.testing.expectEqualStrings("new-1", projected[49].tool_result_memory.?.tool_images[0].data);
    try std.testing.expectEqualStrings("new-3", projected[49].tool_result_memory.?.tool_images[2].data);
    try std.testing.expect(projected[49].tool_result_memory.?.tool_image_handle == null);
    try std.testing.expect(std.mem.startsWith(u8, projected[49].content.?, omitted_note));
    try std.testing.expectEqual(@as(usize, 4), messages[49].tool_result_memory.?.tool_images.len);
}

test "computer screenshot history keeps three unchanged and ignores steering and unrelated image sources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var messages: [51]types.ChatMessage = undefined;
    test_messages(&messages);
    for (0..22) |index| messages[index * 2 + 1].tool_name = "read_file";
    const unchanged = try project_history(alloc, &messages, 50, null, 1024);
    try std.testing.expect(unchanged.ptr == messages[0..].ptr);
    messages[48].restored_steering = true;
    messages[1].tool_name = "desktop";
    const steering = try project_history(alloc, &messages, 50, null, 1024);
    try std.testing.expect(steering.ptr == messages[0..].ptr);
    messages[48].restored_steering = false;
    messages[1].role = .user;
    const unrelated = try project_history(alloc, &messages, 50, null, 1024);
    try std.testing.expect(unrelated.ptr == messages[0..].ptr);
}

test "computer screenshot compaction projects inline and stored images to notes without changing other images" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]types.ToolResultMemory{
        .{ .tool_images = &.{test_image} },
        .{ .tool_image_handle = "image-result-stored" },
        .{ .tool_images = &.{test_image}, .tool_image_handle = "image-result-stored" },
        .{ .tool_images = &.{
            .{ .data = test_image.data, .mime_type = test_image.mime_type, .machine = @constCast("buildbox") },
            .{ .data = test_image.data, .mime_type = test_image.mime_type, .machine = @constCast("workstation") },
        } },
    }) |memory| {
        const message = types.ChatMessage{ .role = .tool, .tool_name = "desktop", .content = "snapshot 7; scale 0.5", .tool_result_memory = memory };
        const projected = try project_compaction_message(alloc, message);
        try std.testing.expectEqualStrings(omitted_note ++ "snapshot 7; scale 0.5", projected.content.?);
        try std.testing.expectEqual(@as(usize, 0), projected.tool_result_memory.?.tool_images.len);
        try std.testing.expect(projected.tool_result_memory.?.tool_image_handle == null);
        const repeated = try project_compaction_message(alloc, projected);
        try std.testing.expect(repeated.content.?.ptr == projected.content.?.ptr);
        var unrelated = message;
        unrelated.tool_name = "read_file";
        const preserved = try project_compaction_message(alloc, unrelated);
        try std.testing.expect(preserved.content.?.ptr == unrelated.content.?.ptr);
        try std.testing.expectEqual(memory.tool_images.len, preserved.tool_result_memory.?.tool_images.len);
        if (memory.tool_image_handle) |handle| {
            try std.testing.expectEqualStrings(handle, preserved.tool_result_memory.?.tool_image_handle.?);
        } else try std.testing.expect(preserved.tool_result_memory.?.tool_image_handle == null);
    }
}

test "computer screenshot history retains three from stored batches and omits unavailable older artifacts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, ".");
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, dir, .tool_results, .writable);
    defer capability.deinit();
    const png = "\x89PNG\r\n\x1a\nstored-computer-screenshot";
    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    _ = std.base64.standard.Encoder.encode(encoded, png);
    const image = types.ToolImage{ .data = encoded, .mime_type = @constCast("image/png") };
    const handle = try result_store.storeToolImages(alloc, &capability, "capture", "desktop", &.{ image, image, image, image });
    var messages: [51]types.ChatMessage = undefined;
    test_messages(&messages);
    for (0..25) |index| messages[index * 2 + 1].tool_result_memory = .{ .tool_image_handle = "image-result-unavailable" };
    messages[49].tool_result_memory = .{ .tool_image_handle = handle };
    const projected = try project_history(alloc, &messages, 50, &capability, 1024);
    try std.testing.expectEqual(@as(usize, 3), projected[49].tool_result_memory.?.tool_images.len);
    for (projected[49].tool_result_memory.?.tool_images) |kept| try std.testing.expectEqualStrings(encoded, kept.data);
    try std.testing.expect(projected[49].tool_result_memory.?.tool_image_handle == null);
    try std.testing.expectEqualStrings(omitted_note ++ "snapshot 7; scale 0.5", projected[1].content.?);
    const stored = try result_store.loadToolImages(alloc, &capability, handle);
    try std.testing.expectEqual(@as(usize, 4), stored.len);
    try std.testing.expect(messages[49].tool_result_memory.?.tool_image_handle != null);
}

test "computer screenshot history discovers older machine sidecars after newer machine fills its budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, ".");
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, dir, .tool_results, .writable);
    defer capability.deinit();
    const png = "\x89PNG\r\n\x1a\nstored-computer-screenshot";
    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    _ = std.base64.standard.Encoder.encode(encoded, png);
    const buildbox = types.ToolImage{ .data = encoded, .mime_type = @constCast("image/png"), .machine = @constCast("buildbox") };
    const workstation = types.ToolImage{ .data = encoded, .mime_type = @constCast("image/png"), .machine = @constCast("workstation") };
    const earlier = try result_store.storeToolImages(alloc, &capability, "earlier", "desktop", &.{ buildbox, buildbox, buildbox, buildbox });
    const newer = try result_store.storeToolImages(alloc, &capability, "newer", "desktop", &.{ workstation, workstation, workstation, workstation });
    var messages: [51]types.ChatMessage = undefined;
    test_messages(&messages);
    for (0..25) |index| messages[index * 2 + 1].tool_name = "read_file";
    messages[1].tool_name = "desktop";
    messages[1].tool_result_memory = .{ .tool_image_handle = earlier };
    messages[49].tool_name = "desktop";
    messages[49].tool_result_memory = .{ .tool_image_handle = newer };
    const projected = try project_history(alloc, &messages, 50, &capability, 1024);
    for ([_]usize{ 1, 49 }, [_][]const u8{ "buildbox", "workstation" }) |index, machine| {
        const memory = projected[index].tool_result_memory.?;
        try std.testing.expectEqual(@as(usize, 3), memory.tool_images.len);
        for (memory.tool_images) |image| {
            try std.testing.expectEqualStrings(machine, image.machine.?);
            try std.testing.expectEqualStrings(encoded, image.data);
        }
        try std.testing.expect(memory.tool_image_handle == null);
        const archived = try result_store.loadToolImages(alloc, &capability, messages[index].tool_result_memory.?.tool_image_handle.?);
        try std.testing.expectEqual(@as(usize, 4), archived.len);
        for (archived) |image| try std.testing.expectEqualStrings(machine, image.machine.?);
    }
}

test "computer screenshot notes remain bounded valid UTF8 without changing retained metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var messages: [51]types.ChatMessage = undefined;
    test_messages(&messages);
    messages[1].content = "界" ** 100;
    messages[1].tool_result_memory.?.output_handle = "result-desktop";
    const projected = try project_history(alloc, &messages, 50, null, omitted_note.len + 4);
    try std.testing.expectEqualStrings(omitted_note ++ "界", projected[1].content.?);
    try std.testing.expect(projected[1].tool_result_memory.?.truncated);
    try std.testing.expectEqualStrings("result-desktop", projected[1].tool_result_memory.?.output_handle.?);
    try std.testing.expectEqualStrings("snapshot 7; scale 0.5", projected[49].content.?);
    try std.testing.expect(std.unicode.utf8ValidateSlice(projected[1].content.?));
}

test "computer scene history below forty returns the original slice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const content = "[{\"action\":\"observe\",\"machine\":null,\"text\":\"s7:1 button old\\n\",\"failed\":false}]";
    var messages: [39]types.ChatMessage = undefined;
    for (&messages) |*message| message.* = .{ .role = .tool, .tool_name = "desktop", .content = content };
    for ([_]usize{ 0, 1, 39 }) |count| {
        for ([_]bool{ false, true }) |drop_replay| {
            const projected = try project_scene_history(alloc, messages[0..count], drop_replay);
            try std.testing.expect(projected.ptr == messages[0..].ptr);
            try std.testing.expectEqual(count, projected.len);
        }
    }
}

test "computer scene history shares identical checkpoint prefixes from forty through seventy nine" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var messages: [80]types.ChatMessage = undefined;
    for (&messages, 0..) |*message, index| {
        message.* = .{
            .role = .tool,
            .tool_name = "desktop",
            .content = try std.fmt.allocPrint(alloc, "[{{\"action\":\"observe\",\"machine\":null,\"text\":\"observation {d}\\ns7:1 button old\\n\",\"failed\":false}}]", .{index}),
        };
    }
    const checkpoint = try project_scene_history(alloc, messages[0..40], false);
    for ([_]usize{ 40, 41, 79 }) |count| {
        const projected = try project_scene_history(alloc, messages[0..count], false);
        try std.testing.expectEqual(count, projected.len);
        for (projected, 0..) |message, index| {
            if (index < 40) try std.testing.expectEqualStrings(checkpoint[index].content.?, message.content.?);
            if (index < 32) {
                const expected = try std.fmt.allocPrint(alloc, "[{{\"action\":\"observe\",\"machine\":null,\"text\":\"observation {d}\\n[1 superseded scene lines omitted]\\n\",\"failed\":false}}]", .{index});
                try std.testing.expectEqualStrings(expected, message.content.?);
                try std.testing.expect(message.tool_result_memory.?.truncated);
            } else {
                try std.testing.expect(message.content.?.ptr == messages[index].content.?.ptr);
                try std.testing.expect(message.tool_result_memory == null);
            }
        }
    }
    const next_checkpoint = try project_scene_history(alloc, &messages, false);
    for (next_checkpoint, 0..) |message, index| {
        if (index < 72) {
            try std.testing.expect(std.mem.find(u8, message.content.?, "[1 superseded scene lines omitted]") != null);
            try std.testing.expect(message.tool_result_memory.?.truncated);
        } else {
            try std.testing.expect(message.content.?.ptr == messages[index].content.?.ptr);
            try std.testing.expect(message.tool_result_memory == null);
        }
        const original = try std.fmt.allocPrint(alloc, "[{{\"action\":\"observe\",\"machine\":null,\"text\":\"observation {d}\\ns7:1 button old\\n\",\"failed\":false}}]", .{index});
        try std.testing.expectEqualStrings(original, messages[index].content.?);
        try std.testing.expect(messages[index].tool_result_memory == null);
    }
}

test "computer scene history preserves non scene bytes failed flags and shallow metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const Result = struct { action: []const u8, machine: ?[]const u8, text: []const u8, failed: bool };
    const prefix = "click: ok\r\nmachine=buildbox window=41 size=800x600\nperception notes: keep 界\n";
    const lookalikes = "\ns:2 missing generation\ns7: missing index\ns7:2x missing space\ns7:2\twrong delimiter\n s7:2 indented\nxs7:2 embedded\nfindings stay\nasking stays\nfind\nask\nomitted=3\n";
    const original_text = prefix ++ "s7:1 button old\nfind target present=1\nask answer yes\n" ++ lookalikes ++ "s123:456 text old\ns0:0 button old\n" ++ "automatic observation failed: keep this tail";
    const expected_text = prefix ++ "[3 superseded scene lines omitted]\n" ++ lookalikes ++ "[2 superseded scene lines omitted]\n" ++ "automatic observation failed: keep this tail";
    const results = [_]Result{
        .{ .action = "click", .machine = "buildbox", .text = original_text, .failed = true },
        .{ .action = "observe", .machine = null, .text = "s8:2 text last line", .failed = false },
    };
    const expected_results = [_]Result{
        .{ .action = "click", .machine = "buildbox", .text = expected_text, .failed = true },
        .{ .action = "observe", .machine = null, .text = "[1 superseded scene lines omitted]", .failed = false },
    };
    const content = try std.json.Stringify.valueAlloc(alloc, &results, .{});
    const original_bytes = try alloc.dupe(u8, content);
    const images = [_]types.ToolImage{test_image};
    const memory = types.ToolResultMemory{
        .review_feedback = true,
        .tool_images = &images,
        .tool_image_handle = "image-result-scene",
        .output_handle = "result-scene",
        .preview = "original preview",
        .output_bytes = 987,
        .stored_output_bytes = 654,
        .model_view_covers_full_file = true,
        .code_result = "{\"retained\":true}",
    };
    var messages: [40]types.ChatMessage = undefined;
    for (&messages) |*message| message.* = .{ .role = .tool, .tool_name = "desktop", .content = content, .tool_result_memory = memory, .tool_result_status = .failure };
    const projected = try project_scene_history(alloc, &messages, false);
    try std.testing.expectEqualStrings(try std.json.Stringify.valueAlloc(alloc, &expected_results, .{}), projected[0].content.?);
    var expected_memory = memory;
    expected_memory.truncated = true;
    try std.testing.expectEqualDeep(expected_memory, projected[0].tool_result_memory.?);
    try std.testing.expectEqualDeep(messages[0].tool_result_status, projected[0].tool_result_status);
    try std.testing.expect(projected[0].tool_result_memory.?.tool_images.ptr == images[0..].ptr);
    try std.testing.expect(projected[0].tool_result_memory.?.tool_images[0].data.ptr == images[0].data.ptr);
    try std.testing.expect(projected[0].tool_result_memory.?.tool_image_handle.?.ptr == memory.tool_image_handle.?.ptr);
    try std.testing.expect(projected[0].tool_result_memory.?.output_handle.?.ptr == memory.output_handle.?.ptr);
    for (messages) |message| {
        try std.testing.expect(message.content.?.ptr == content.ptr);
        try std.testing.expectEqualStrings(original_bytes, message.content.?);
        try std.testing.expectEqualDeep(memory, message.tool_result_memory.?);
    }
}

test "computer scene history leaves invalid JSON and scene free results unchanged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const invalid = [_][]const u8{
        "[{\"action\":\"observe\",\"machine\":null,\"text\":\"s7:1 old\\n\",\"failed\":false}",
        "[{\"action\":\"observe\",\"machine\":null,\"text\":\"s7:1 old\\n\",\"failed\":false},",
        "[{\"action\":\"observe\",\"machine\":null,\"text\":\"s7:1 old\\n\",\"failed\":false}] trailing",
        "not JSON\ns7:1 old\n",
        "[",
        "",
    };
    const scene_free = "[ { \"action\": \"click\", \"machine\": null, \"text\": \"click: failed\\ns7:2x not a scene line\\n\", \"failed\": true } ]";
    const scene = "[{\"action\":\"observe\",\"machine\":null,\"text\":\"s7:1 old\\n\",\"failed\":false}]";
    var messages: [40]types.ChatMessage = undefined;
    for (&messages) |*message| message.* = .{ .role = .tool, .tool_name = "desktop", .content = scene };
    for (invalid, 0..) |content, index| messages[index].content = content;
    messages[invalid.len].content = scene_free;
    messages[invalid.len + 1].content = null;
    const projected = try project_scene_history(alloc, &messages, false);
    for (0..invalid.len + 1) |index| {
        try std.testing.expect(projected[index].content.?.ptr == messages[index].content.?.ptr);
        try std.testing.expectEqualStrings(messages[index].content.?, projected[index].content.?);
        try std.testing.expect(projected[index].tool_result_memory == null);
    }
    try std.testing.expect(projected[invalid.len + 1].content == null);
    try std.testing.expect(projected[invalid.len + 1].tool_result_memory == null);
    try std.testing.expect(projected[invalid.len + 2].tool_result_memory.?.truncated);
}

test "computer scene history counts only non native desktop tool results including active steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const scene = "[{\"action\":\"observe\",\"machine\":null,\"text\":\"s7:1 old\\n\",\"failed\":false}]";
    var messages: [44]types.ChatMessage = undefined;
    messages[0] = .{ .role = .user, .tool_name = "desktop", .content = scene };
    messages[1] = .{ .role = .tool, .tool_name = "read_file", .content = scene };
    messages[2] = .{ .role = .tool, .tool_name = "desktop", .content = scene, .tool_result_memory = .{ .native = .{ .kind = .openai_computer, .acknowledged_safety_checks_json = "[]" } } };
    messages[3] = .{ .role = .tool, .content = scene };
    for (messages[4..]) |*message| message.* = .{ .role = .tool, .tool_name = "desktop", .content = scene };
    const below = try project_scene_history(alloc, messages[0..43], true);
    try std.testing.expect(below.ptr == messages[0..].ptr);
    const projected = try project_scene_history(alloc, &messages, false);
    try std.testing.expectEqual(messages.len, projected.len);
    for (projected, 0..) |message, index| {
        if (index >= 4 and index < 36) {
            try std.testing.expect(message.tool_result_memory.?.truncated);
        } else {
            try std.testing.expect(message.content.?.ptr == messages[index].content.?.ptr);
            try std.testing.expectEqualDeep(messages[index].tool_result_memory, message.tool_result_memory);
        }
        try std.testing.expectEqualStrings(scene, messages[index].content.?);
    }
}

test "computer scene history drops only later replay and skips only replay empty assistant rows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const replay = types.ProviderReplay{
        .source = .{ .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"), .model = "scene-model" },
        .parts_json = "[]",
    };
    const scene = "[{\"action\":\"observe\",\"machine\":null,\"text\":\"s7:1 old\\n\",\"failed\":false}]";
    var messages: [48]types.ChatMessage = undefined;
    messages[0] = .{ .role = .assistant, .provider_replay = replay };
    messages[1] = .{ .role = .tool, .tool_name = "desktop", .content = "[{\"action\":\"click\",\"machine\":null,\"text\":\"click: ok\",\"failed\":false}]", .provider_replay = replay };
    messages[2] = .{ .role = .assistant, .content = "", .provider_replay = replay };
    messages[3] = .{ .role = .tool, .tool_name = "desktop", .content = scene, .provider_replay = replay };
    messages[4] = .{ .role = .assistant, .provider_replay = replay };
    messages[5] = .{ .role = .assistant, .content = "", .provider_replay = replay };
    messages[6] = .{ .role = .assistant, .content = "visible answer", .provider_replay = replay };
    messages[7] = .{ .role = .assistant };
    messages[8] = .{ .role = .assistant, .tool_calls = &.{.{ .id = "active-call", .name = "desktop", .arguments_json = "{}" }}, .provider_replay = replay };
    messages[9] = .{ .role = .user, .content = "continue", .provider_replay = replay };
    for (messages[10..]) |*message| message.* = .{ .role = .tool, .tool_name = "desktop", .content = scene, .provider_replay = replay };
    const retained = try project_scene_history(alloc, &messages, false);
    try std.testing.expectEqual(messages.len, retained.len);
    for (messages, retained) |source, projected| {
        try std.testing.expectEqualDeep(source.provider_replay, projected.provider_replay);
        if (source.provider_replay) |value| try std.testing.expect(value.parts_json.ptr == projected.provider_replay.?.parts_json.ptr);
    }
    try std.testing.expect(retained[3].tool_result_memory.?.truncated);
    const dropped = try project_scene_history(alloc, &messages, true);
    try std.testing.expectEqual(messages.len - 2, dropped.len);
    var output_index: usize = 0;
    for (messages, 0..) |source, index| {
        if (index == 4 or index == 5) continue;
        const projected = dropped[output_index];
        output_index += 1;
        try std.testing.expectEqual(source.role, projected.role);
        try std.testing.expectEqualDeep(retained[index].content, projected.content);
        try std.testing.expectEqualDeep(source.tool_calls, projected.tool_calls);
        if (index <= 3) {
            try std.testing.expectEqualDeep(source.provider_replay, projected.provider_replay);
        } else try std.testing.expect(projected.provider_replay == null);
    }
    for (messages, 0..) |source, index| {
        try std.testing.expectEqual(index != 7, source.provider_replay != null);
        try std.testing.expect(source.tool_result_memory == null);
    }
}
