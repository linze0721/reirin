//! Cache-safe delivery of context that changes after a conversation's prefix
//! is pinned: project context, the skill catalog, and the runtime overlay
//! (interactive guidance, access directories, permission mode). The request
//! bytes before history keep their first-request values; each later change is
//! recorded as a host reminder carrying only what changed, so it joins the
//! request tail and is repeated byte-identically afterwards.

const std = @import("std");
const types = @import("../../shared/types.zig");
const io_mod = @import("../../shared/io.zig");
const runtime_agent = @import("agent.zig");
const text_utils = @import("../../shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;

const project_context_key = "project_context";
const skill_catalog_key = "skill_catalog";
const runtime_overlay_key = "runtime_overlay";

/// Separates overlay messages inside one pinned part. Runtime context
/// statements are text and never contain NUL.
const overlay_separator = "\x00";

/// Overlay statements are keyed by their leading bytes, which name the topic
/// ("Runtime context: permission mode is ") before the value that changes.
const overlay_key_bytes: usize = 36;

const max_removed_line_bytes: usize = 240;

pub const Instruction = struct {
    key: []const u8,
    text: []const u8,
    kind: types.HostReminderKind = .setting_change,
    change_header: ?[]const u8 = null,
};

/// Settings use the same pinned/last-delivered boundary as project context,
/// skills and runtime overlays. This also detects edits made while offline.
pub fn recordInstructionDeltas(agent: *runtime_agent.Agent, arena: Allocator, instructions: []const Instruction) !void {
    for (instructions) |instruction| _ = try stabilizeInstruction(agent, arena, instruction);
}

/// Keeps separately constructed system instructions byte-identical to their
/// first request while recording replacements for delivery at the tail.
/// The returned bytes borrow the pin and must be copied by request owners.
pub fn stabilizeInstruction(agent: *runtime_agent.Agent, arena: Allocator, instruction: Instruction) ![]const u8 {
    if (!agent.prefixIsPinned()) return instruction.text;
    const observed = try agent.observePinnedPart(arena, instruction.key, instruction.text);
    if (observed.previous) |previous| {
        // Explicit host settings changes already carry the complete replacement.
        // Still advance the observed bytes, but do not announce them twice.
        if (pendingInstructionReplacement(agent, instruction.text)) return observed.pinned;
        const text = if (instruction.change_header) |header|
            try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ header, instruction.text })
        else if (instruction.text.len == 0)
            try std.fmt.allocPrint(arena, "Instructions changed ({s}). These earlier instructions no longer apply:\n\n{s}", .{ instruction.key, previous })
        else
            try std.fmt.allocPrint(arena, "Instructions changed ({s}). These instructions replace the earlier ones from the same source:\n\n{s}", .{ instruction.key, instruction.text });
        try record(agent, arena, instruction.kind, instruction.key, text);
    }
    return observed.pinned;
}

fn pendingInstructionReplacement(agent: *runtime_agent.Agent, instruction: []const u8) bool {
    // Absence/removal cannot be established by a substring match.
    if (instruction.len == 0) return false;
    agent.reminder_lock.lockUncancelable(io_mod.getIo());
    defer agent.reminder_lock.unlock(io_mod.getIo());
    for (agent.pending_reminders.items) |reminder| {
        switch (reminder.kind) {
            .setting_change => {},
            else => continue,
        }
        if (std.mem.find(u8, types.hostReminderBody(reminder.text), instruction) != null) return true;
    }
    return false;
}

/// Records project-context and skill-catalog reminders for changes since the
/// previous request of this pinned conversation. A no-op before pinning.
/// Null project context leaves its last observation intact while still
/// processing skill changes, as required when project context is disabled.
pub fn recordStableDeltas(
    agent: *runtime_agent.Agent,
    arena: Allocator,
    project_context: ?[]const u8,
    skill_catalog: []const u8,
) !void {
    if (!agent.prefixIsPinned()) return;
    if (project_context) |current| {
        const project = try agent.observePinnedPart(arena, project_context_key, current);
        if (project.previous) |previous| {
            const changes = try diff(arena, .sections, previous, current);
            if (try renderDelta(
                arena,
                changes,
                "Project context changed. Updated or newly applicable instructions; each replaces the earlier version from the same source:",
                "These earlier project instructions no longer apply:",
            )) |text| try record(agent, arena, .project_context, project_context_key, text);
        }
    }
    const catalog = try agent.observePinnedPart(arena, skill_catalog_key, skill_catalog);
    if (catalog.previous) |previous| {
        const changes = try diff(arena, .lines, previous, skill_catalog);
        if (try renderDelta(
            arena,
            changes,
            "Skill catalog changed. New or updated entries; their locations replace earlier ones:",
            "These earlier skill catalog entries are no longer available:",
        )) |text| try record(agent, arena, .skill, skill_catalog_key, text);
    }
}

/// Commits a discovered rule reminder after its complete tool exchange. Update
/// the observed section set with it, so later reconstruction can replace or
/// remove these instructions without rewriting the already delivered message.
pub fn appendDiscoveredProjectContext(
    agent: *runtime_agent.Agent,
    arena: Allocator,
    suffix: *std.ArrayList(ChatMessage),
    reminder: ChatMessage,
) !void {
    try suffix.ensureUnusedCapacity(arena, 1);
    if (agent.prefixIsPinned()) {
        const previous = for (agent.pinned_parts.items) |part| {
            if (std.mem.eql(u8, part.key, project_context_key)) break part.last;
        } else "";
        const old_sections = try Unit.sections.split(arena, previous);
        const added_sections = try Unit.sections.split(arena, types.hostReminderBody(reminder.content.?));
        var merged: std.Io.Writer.Allocating = .init(arena);
        defer merged.deinit();
        old: for (old_sections) |section| {
            for (added_sections) |added| {
                if (std.mem.eql(u8, Unit.sections.key(section), Unit.sections.key(added))) continue :old;
            }
            if (merged.written().len > 0) try merged.writer.writeAll("\n\n");
            try merged.writer.writeAll(section);
        }
        for (added_sections) |section| {
            if (merged.written().len > 0) try merged.writer.writeAll("\n\n");
            try merged.writer.writeAll(section);
        }
        // All fallible suffix work is complete before advancing durable
        // observation metadata; appending the paired message cannot fail.
        _ = try agent.observePinnedPart(arena, project_context_key, merged.written());
    }
    suffix.appendAssumeCapacity(reminder);
}

/// Records explicitly invoked skill content as a skill reminder at the tail of
/// the turn's first request instead of a system message before history.
pub fn recordExplicitSkills(agent: *runtime_agent.Agent, arena: Allocator, turn_id: u64, text: []const u8) !void {
    if (text.len == 0) return;
    const id = try std.fmt.allocPrint(arena, "skill:explicit:{d}:{d}:{x}", .{ turn_id, io_mod.milliTimestamp(), std.hash.Wyhash.hash(0, text) });
    _ = try agent.recordHostReminder(.skill, text, id);
}

/// Replaces `overlay` with the overlay pinned at the conversation's first
/// request and records a runtime-access reminder when the freshly built one
/// differs from the last delivered value. A no-op before pinning.
pub fn stabilizeRuntimeOverlay(
    agent: *runtime_agent.Agent,
    arena: Allocator,
    overlay: *std.ArrayList(ChatMessage),
) !void {
    if (!agent.prefixIsPinned()) return;
    var joined: std.Io.Writer.Allocating = .init(arena);
    for (overlay.items, 0..) |message, index| {
        std.debug.assert(message.role == .system);
        if (index > 0) try joined.writer.writeAll(overlay_separator);
        try joined.writer.writeAll(message.content orelse "");
    }
    const current = joined.written();
    const observed = try agent.observePinnedPart(arena, runtime_overlay_key, current);
    if (observed.previous) |previous| {
        const changes = try diff(arena, .messages, previous, current);
        if (try renderDelta(
            arena,
            changes,
            "Runtime context changed. These statements replace the earlier ones on the same topic:",
            "These earlier runtime context statements no longer apply:",
        )) |text| try record(agent, arena, .runtime_access, runtime_overlay_key, text);
    }
    overlay.clearRetainingCapacity();
    const pinned = try arena.dupe(u8, observed.pinned);
    var pieces = std.mem.splitSequence(u8, pinned, overlay_separator);
    while (pieces.next()) |piece| {
        if (piece.len == 0) continue;
        try overlay.append(arena, .{ .role = .system, .content = piece });
    }
}

fn record(agent: *runtime_agent.Agent, arena: Allocator, kind: types.HostReminderKind, key: []const u8, text: []const u8) !void {
    const id = try std.fmt.allocPrint(arena, "{s}:{d}:{x}", .{ key, io_mod.milliTimestamp(), std.hash.Wyhash.hash(0, text) });
    _ = try agent.recordHostReminder(kind, text, id);
}

const Unit = enum {
    /// Project context: `<tag ...>` sections separated by blank lines, keyed
    /// by their opening line (tag and source).
    sections,
    /// Skill catalog: one entry per line, keyed by the text before `: `.
    lines,
    /// Runtime overlay: one statement per message, keyed by its topic prefix.
    messages,

    fn split(unit: Unit, arena: Allocator, text: []const u8) ![]const []const u8 {
        var items: std.ArrayList([]const u8) = .empty;
        switch (unit) {
            .sections => {
                var start: usize = 0;
                while (std.mem.indexOfPos(u8, text, start, "\n\n<")) |boundary| {
                    try items.append(arena, text[start..boundary]);
                    start = boundary + 2;
                }
                try items.append(arena, text[start..]);
            },
            .lines => {
                var lines = std.mem.splitScalar(u8, text, '\n');
                while (lines.next()) |line| try items.append(arena, line);
            },
            .messages => {
                var pieces = std.mem.splitSequence(u8, text, overlay_separator);
                while (pieces.next()) |piece| try items.append(arena, piece);
            },
        }
        var kept: usize = 0;
        for (items.items) |item| {
            if (item.len == 0) continue;
            items.items[kept] = item;
            kept += 1;
        }
        return items.items[0..kept];
    }

    fn key(unit: Unit, item: []const u8) []const u8 {
        return switch (unit) {
            .sections => item[0 .. std.mem.indexOfScalar(u8, item, '\n') orelse item.len],
            .lines => item[0 .. std.mem.find(u8, item, ": ") orelse item.len],
            .messages => item[0..@min(item.len, overlay_key_bytes)],
        };
    }
};

const Changes = struct {
    /// New or changed items, in their current order.
    added: []const []const u8,
    /// Earlier items whose key no longer appears at all.
    removed: []const []const u8,
};

fn contains(items: []const []const u8, value: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, value)) return true;
    return false;
}

fn diff(arena: Allocator, unit: Unit, old: []const u8, new: []const u8) !Changes {
    const old_items = try unit.split(arena, old);
    const new_items = try unit.split(arena, new);
    var added: std.ArrayList([]const u8) = .empty;
    for (new_items) |item| {
        if (!contains(old_items, item)) try added.append(arena, item);
    }
    var removed: std.ArrayList([]const u8) = .empty;
    old: for (old_items) |item| {
        if (contains(new_items, item)) continue;
        const item_key = unit.key(item);
        for (new_items) |current| {
            if (std.mem.eql(u8, unit.key(current), item_key)) continue :old;
        }
        try removed.append(arena, item);
    }
    return .{ .added = added.items, .removed = removed.items };
}

fn renderDelta(arena: Allocator, changes: Changes, added_header: []const u8, removed_header: []const u8) !?[]const u8 {
    if (changes.added.len == 0 and changes.removed.len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    if (changes.added.len > 0) {
        try out.writer.writeAll(added_header);
        for (changes.added) |item| {
            try out.writer.writeAll("\n\n");
            try out.writer.writeAll(item);
        }
    }
    if (changes.removed.len > 0) {
        if (changes.added.len > 0) try out.writer.writeAll("\n\n");
        try out.writer.writeAll(removed_header);
        for (changes.removed) |item| {
            const line = item[0 .. std.mem.indexOfScalar(u8, item, '\n') orelse item.len];
            try out.writer.writeAll("\n- ");
            if (line.len > max_removed_line_bytes) {
                try out.writer.writeAll(text_utils.utf8PrefixByBytes(line, max_removed_line_bytes));
                try out.writer.writeAll("…");
            } else {
                try out.writer.writeAll(line);
            }
        }
    }
    return out.written();
}

test "section diff carries only the changed source and names removed ones" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const old = "<guidance>\ng\n</guidance>\n\n<project-rules from=\"/w/AGENTS.md\">\nold rule\n</project-rules>\n\n<scoped-rules from=\"/w/a/AGENTS.md\" scope=\"/w/a\">\nscoped\n</scoped-rules>";
    const new = "<guidance>\ng\n</guidance>\n\n<project-rules from=\"/w/AGENTS.md\">\nnew rule\n</project-rules>";
    const changes = try diff(arena, .sections, old, new);
    try std.testing.expectEqual(@as(usize, 1), changes.added.len);
    try std.testing.expectEqualStrings("<project-rules from=\"/w/AGENTS.md\">\nnew rule\n</project-rules>", changes.added[0]);
    try std.testing.expectEqual(@as(usize, 1), changes.removed.len);
    const text = (try renderDelta(arena, changes, "A:", "R:")).?;
    try std.testing.expectEqualStrings("A:\n\n<project-rules from=\"/w/AGENTS.md\">\nnew rule\n</project-rules>\n\nR:\n- <scoped-rules from=\"/w/a/AGENTS.md\" scope=\"/w/a\">", text);
    try std.testing.expect(try renderDelta(arena, try diff(arena, .sections, old, old), "A:", "R:") == null);
}

test "restored instruction and runtime parts preserve first bytes and announce only new changes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const saved: types.ConversationPins = .{
        .prefix = .{ .provider = "provider", .model = "model", .messages = &.{"old stable system"} },
        .parts = &.{
            .{ .key = "output_style", .pinned = "first style", .last = "last style" },
            .{ .key = "git_style", .pinned = "old git", .last = "old git" },
            .{ .key = "runtime_overlay", .pinned = "Runtime context: registry first", .last = "Runtime context: registry last" },
        },
    };
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try agent.restorePersistedConversationState(saved);
    try recordInstructionDeltas(&agent, arena, &.{
        .{ .key = "output_style", .kind = .setting_change, .text = "new style" },
        .{ .key = "git_style", .kind = .setting_change, .text = "" },
    });
    var overlay: std.ArrayList(ChatMessage) = .empty;
    try overlay.append(arena, .{ .role = .system, .content = "Runtime context: registry current" });
    try stabilizeRuntimeOverlay(&agent, arena, &overlay);
    try std.testing.expectEqualStrings("Runtime context: registry first", overlay.items[0].content.?);
    var reminders: std.ArrayList(ChatMessage) = .empty;
    try std.testing.expectEqual(@as(usize, 3), try agent.drainHostReminders(arena, &reminders));
    try std.testing.expect(std.mem.find(u8, reminders.items[0].content.?, "new style") != null);
    try std.testing.expect(std.mem.find(u8, reminders.items[2].content.?, "registry current") != null);
    try recordInstructionDeltas(&agent, arena, &.{.{ .key = "output_style", .kind = .setting_change, .text = "new style" }});
    overlay.clearRetainingCapacity();
    try overlay.append(arena, .{ .role = .system, .content = "Runtime context: registry current" });
    try stabilizeRuntimeOverlay(&agent, arena, &overlay);
    try std.testing.expectEqual(@as(usize, 0), try agent.drainHostReminders(arena, &reminders));
}

test "separately constructed code prompts retain exact bytes across snapshots" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var first: runtime_agent.Agent = .{};
    defer first.deinit(alloc);
    _ = try first.pinStablePrefix(alloc, "provider", "model", &.{.{ .role = .system, .content = "stable" }});
    const original = "Code-mode JavaScript\nTools:\n{\"name\":\"echo\",\"schema\":{\"value\":\"string\"}}\n";
    try std.testing.expectEqualStrings(original, try stabilizeInstruction(&first, arena, .{ .key = "code_mode_prompt", .text = original }));
    const before = (try first.snapshotPersistedConversationState(alloc)).?;
    defer before.deinit(alloc);
    var resumed: runtime_agent.Agent = .{};
    defer resumed.deinit(alloc);
    try resumed.restorePersistedConversationState(before);
    const updated = "Code-mode Lua\nTools:\n{\"name\":\"echo\",\"schema\":{\"value\":\"number\"}}\n";
    try std.testing.expectEqualStrings(original, try stabilizeInstruction(&resumed, arena, .{ .key = "code_mode_prompt", .text = updated }));
    var reminders: std.ArrayList(ChatMessage) = .empty;
    try std.testing.expectEqual(@as(usize, 1), try resumed.drainHostReminders(arena, &reminders));
    try std.testing.expect(std.mem.find(u8, reminders.items[0].content.?, updated) != null);
    const after = (try resumed.snapshotPersistedConversationState(alloc)).?;
    defer after.deinit(alloc);
    var again: runtime_agent.Agent = .{};
    defer again.deinit(alloc);
    try again.restorePersistedConversationState(after);
    try std.testing.expectEqualStrings(original, try stabilizeInstruction(&again, arena, .{ .key = "code_mode_prompt", .text = updated }));
    try std.testing.expectEqual(@as(usize, 0), try again.drainHostReminders(arena, &reminders));
}
