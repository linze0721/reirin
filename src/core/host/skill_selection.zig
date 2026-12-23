//! Immutable prompt admission provenance. Names come from the shared draft;
//! explicit references use the existing skill grammar once, before correction.
const std = @import("std");
const skill_runtime = @import("../skills/skill_runtime.zig");
const codec = @import("../session/session_codec.zig");
const SkillPath = @import("drafts.zig").SkillPath;

/// All slices belong to the caller's admission/root arena, never the catalog.
pub const Selection = struct {
    names: []const []const u8 = &.{},
    bindings: []codec.RecoverySkillBinding = &.{},
    ambiguities: []const []const u8 = &.{},

    pub fn dupe(self: Selection, alloc: std.mem.Allocator) !Selection {
        const names = try alloc.alloc([]const u8, self.names.len);
        for (names, self.names) |*copy, name| copy.* = try alloc.dupe(u8, name);
        const bindings = try alloc.alloc(codec.RecoverySkillBinding, self.bindings.len);
        for (bindings, self.bindings) |*copy, binding| copy.* = .{
            .name = try alloc.dupe(u8, binding.name),
            .path = try alloc.dupe(u8, binding.path),
        };
        const ambiguities = try alloc.alloc([]const u8, self.ambiguities.len);
        for (ambiguities, self.ambiguities) |*copy, name| copy.* = try alloc.dupe(u8, name);
        return .{ .names = names, .bindings = bindings, .ambiguities = ambiguities };
    }
};

/// Captures identities, not rendered tokens or skill tool output. A ban wins for
/// model loading, but the selected chip remains editable/presentable. Unknown or
/// ambiguous names never choose a catalog location by order. Caller uses an arena.
pub fn capture(alloc: std.mem.Allocator, catalog: []const skill_runtime.Skill, prompt: []const u8, selected: []const []const u8, selected_paths: ?[]const SkillPath) !Selection {
    const paths = selected_paths orelse &.{};
    if (selected.len > codec.max_recovery_skill_bindings or paths.len > codec.max_recovery_skill_bindings) return error.InvalidSkillSelection;
    for (paths) |binding| {
        if (!contains(selected, binding.name) or !std.fs.path.isAbsolute(binding.path)) return error.InvalidSkillSelection;
    }
    for (selected) |name| if (@import("../skills/skill_contract.zig").invalidSkillNameCause(name) != null) return error.InvalidSkillSelection;
    var references = try skill_runtime.collectExplicitSkillReferences(alloc, prompt, catalog);
    defer references.deinit(alloc);
    var names: std.ArrayList([]const u8) = .empty;
    var bindings: std.ArrayList(codec.RecoverySkillBinding) = .empty;
    var ambiguities: std.ArrayList([]const u8) = .empty;
    for (selected) |name| {
        if (!contains(names.items, name)) try names.append(alloc, try alloc.dupe(u8, name));
    }
    // Explicit menu locations are an ordered authority, not a hint for resolving
    // duplicate names. Unknown locations cannot fall back to a different file.
    for (paths) |binding| {
        if (references.isBanned(binding.name)) continue;
        for (catalog) |skill| {
            if (std.ascii.eqlIgnoreCase(skill.name, binding.name) and std.mem.eql(u8, skill.path, binding.path)) {
                try appendBinding(alloc, &bindings, skill);
                break;
            }
        }
    }
    for (names.items) |name| {
        if (references.isBanned(name) or hasPathName(paths, name)) continue;
        var found: ?skill_runtime.Skill = null;
        var matches: usize = 0;
        for (catalog) |skill| if (std.ascii.eqlIgnoreCase(skill.name, name)) {
            found = skill;
            matches += 1;
        };
        if (matches == 1) {
            try appendBinding(alloc, &bindings, found.?);
        } else if (matches > 1 and !contains(ambiguities.items, name)) {
            try ambiguities.append(alloc, try alloc.dupe(u8, name));
        }
    }
    for (references.selections) |reference| switch (reference) {
        .skill => |index| if (!hasPathName(paths, catalog[index].name)) {
            try appendBinding(alloc, &bindings, catalog[index]);
        },
        .ambiguous => |name| if (!hasPathName(paths, name) and !contains(ambiguities.items, name)) {
            try ambiguities.append(alloc, try alloc.dupe(u8, name));
        },
    };
    if (bindings.items.len > codec.max_recovery_skill_bindings or ambiguities.items.len > codec.max_recovery_skill_bindings) return error.InvalidSkillSelection;
    return .{ .names = names.items, .bindings = bindings.items, .ambiguities = ambiguities.items };
}

fn hasPathName(paths: []const SkillPath, name: []const u8) bool {
    for (paths) |binding| if (std.ascii.eqlIgnoreCase(binding.name, name)) return true;
    return false;
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |existing| if (std.ascii.eqlIgnoreCase(existing, name)) return true;
    return false;
}

fn appendBinding(alloc: std.mem.Allocator, bindings: *std.ArrayList(codec.RecoverySkillBinding), skill: skill_runtime.Skill) !void {
    for (bindings.items) |existing| if (std.ascii.eqlIgnoreCase(existing.name, skill.name) and std.mem.eql(u8, existing.path, skill.path)) return;
    try bindings.append(alloc, .{ .name = try alloc.dupe(u8, skill.name), .path = try alloc.dupe(u8, skill.path) });
}

test "admitted skill selection owns names and exact locations without lookalike badges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const catalog = [_]skill_runtime.Skill{
        .{ .name = @constCast("review"), .description = @constCast("review"), .path = @constCast("/skills/review"), .source = .workspace_shared },
        .{ .name = @constCast("release"), .description = @constCast("release"), .path = @constCast("/skills/release"), .source = .workspace_shared },
    };
    const selection = try capture(alloc, &catalog, "$review $review \\$release `$release` <skill_content name=\"release\">", &.{ "review", "review" }, null);
    try std.testing.expectEqual(@as(usize, 1), selection.names.len);
    try std.testing.expectEqual(@as(usize, 1), selection.bindings.len);
    try std.testing.expectEqualStrings("review", selection.names[0]);
    try std.testing.expectEqualStrings("/skills/review", selection.bindings[0].path);
    const plain = try capture(alloc, &catalog, "\\$review `$review` <skill_content name=\"review\">", &.{}, null);
    try std.testing.expectEqual(@as(usize, 0), plain.names.len);
    try std.testing.expectEqual(@as(usize, 0), plain.bindings.len);
    const banned = try capture(alloc, &catalog, "$review !$REVIEW", &.{"review"}, null);
    try std.testing.expectEqual(@as(usize, 1), banned.names.len);
    try std.testing.expectEqual(@as(usize, 0), banned.bindings.len);
    const explicit = try capture(alloc, &catalog, "/release then $review", &.{}, null);
    try std.testing.expectEqual(@as(usize, 0), explicit.names.len);
    try std.testing.expectEqual(@as(usize, 2), explicit.bindings.len);
    try std.testing.expectEqualStrings("release", explicit.bindings[0].name);
    try std.testing.expectEqualStrings("review", explicit.bindings[1].name);
    const copy = try selection.dupe(alloc);
    try std.testing.expect(copy.names[0].ptr != selection.names[0].ptr);
    try std.testing.expect(copy.bindings[0].path.ptr != selection.bindings[0].path.ptr);
}

test "admitted skill paths select duplicate locations exactly and never fall back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const catalog = [_]skill_runtime.Skill{
        .{ .name = @constCast("review"), .description = @constCast("A"), .path = @constCast("/skills/A/review"), .source = .workspace_shared },
        .{ .name = @constCast("review"), .description = @constCast("B"), .path = @constCast("/skills/B/review"), .source = .workspace_reirin },
        .{ .name = @constCast("release"), .description = @constCast("release"), .path = @constCast("/skills/release"), .source = .workspace_shared },
    };
    const selected = try capture(alloc, &catalog, "$review", &.{"REVIEW"}, &.{.{ .name = "Review", .path = "/skills/B/review" }});
    try std.testing.expectEqual(@as(usize, 1), selected.bindings.len);
    try std.testing.expectEqualStrings("/skills/B/review", selected.bindings[0].path);
    try std.testing.expectEqual(@as(usize, 0), selected.ambiguities.len);
    const missing = try capture(alloc, &catalog, "$release", &.{"release"}, &.{.{ .name = "release", .path = "/skills/missing" }});
    try std.testing.expectEqual(@as(usize, 0), missing.bindings.len);
    try std.testing.expectEqual(@as(usize, 0), missing.ambiguities.len);
    const restored = try capture(alloc, &catalog, "$review $release", &.{ "review", "release" }, &.{
        .{ .name = "review", .path = "/skills/B/review" },
        .{ .name = "release", .path = "/skills/release" },
        .{ .name = "REVIEW", .path = "/skills/A/review" },
        .{ .name = "review", .path = "/skills/B/review" },
    });
    try std.testing.expectEqual(@as(usize, 3), restored.bindings.len);
    try std.testing.expectEqualStrings("/skills/B/review", restored.bindings[0].path);
    try std.testing.expectEqualStrings("/skills/release", restored.bindings[1].path);
    try std.testing.expectEqualStrings("/skills/A/review", restored.bindings[2].path);
    const banned = try capture(alloc, &catalog, "!$review", &.{"review"}, &.{.{ .name = "review", .path = "/skills/B/review" }});
    try std.testing.expectEqual(@as(usize, 0), banned.bindings.len);
    try std.testing.expectError(error.InvalidSkillSelection, capture(alloc, &catalog, "", &.{"review"}, &.{.{ .name = "release", .path = "/skills/release" }}));
}
