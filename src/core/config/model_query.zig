//! The same model query ranking is used by slash commands and child routing.
//! Results borrow the supplied catalog; callers copy only when retaining a model.
const std = @import("std");
const containsIgnoreCase = @import("../shared/text_utils.zig").containsIgnoreCase;

/// Exact case-insensitive IDs win. Otherwise preserve catalog order on equal
/// fuzzy scores, matching interactive model selection.
pub fn resolve(ids: []const []const u8, query: []const u8) ?[]const u8 {
    for (ids) |id| if (std.ascii.eqlIgnoreCase(id, query)) return id;
    var best_score: i32 = 0;
    var best_id: ?[]const u8 = null;
    for (ids) |id| {
        const candidate = score(id, query);
        if (candidate > best_score) {
            best_score = candidate;
            best_id = id;
        }
    }
    return best_id;
}

/// Prefix and substring matches outrank token, subsequence, and partial matches.
/// Higher scores rank first; zero means no match.
pub fn score(id: []const u8, query: []const u8) i32 {
    if (query.len == 0) return 0;
    if (containsIgnoreCase(id, query)) {
        const bonus: i32 = @intCast(@min(query.len, 50));
        if (std.mem.startsWith(u8, id, query) or
            (id.len > query.len and id[id.len - query.len - 1] == '/' and
                std.ascii.eqlIgnoreCase(id[id.len - query.len ..], query)))
        {
            return 120 + bonus;
        }
        return 100 + bonus;
    }
    var tokens_buf: [16][]const u8 = undefined;
    const token_count = splitQueryTokens(query, &tokens_buf);
    if (token_count > 1) {
        var all_present = true;
        for (tokens_buf[0..token_count]) |token| {
            if (!containsIgnoreCase(id, token)) {
                all_present = false;
                break;
            }
        }
        if (all_present) return 80 + @as(i32, @intCast(token_count)) * 5;
    }
    var qi: usize = 0;
    for (id) |c| {
        if (qi < query.len and std.ascii.toLower(c) == std.ascii.toLower(query[qi])) qi += 1;
    }
    if (qi == query.len) return 40 + @as(i32, @intCast(@min(qi, 20)));
    for (tokens_buf[0..token_count]) |token| {
        if (containsIgnoreCase(id, token)) return 20;
    }
    return 0;
}

fn splitQueryTokens(query: []const u8, out: *[16][]const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < query.len and count < 16) {
        while (i < query.len and isSplitter(query[i])) : (i += 1) {}
        const start = i;
        while (i < query.len and !isSplitter(query[i])) : (i += 1) {}
        if (i > start) {
            out[count] = query[start..i];
            count += 1;
        }
    }
    return count;
}

fn isSplitter(c: u8) bool {
    return c == ' ' or c == '-' or c == '/' or c == '_';
}

test "model queries preserve exact IDs catalog ordering and private model misses" {
    const ids = [_][]const u8{ "provider/claude-sonnet-4", "provider/claude-opus-4", "claude" };
    try std.testing.expectEqualStrings("claude", resolve(&ids, "CLAUDE").?);
    try std.testing.expectEqualStrings(ids[1], resolve(&ids, "opus").?);
    try std.testing.expectEqualStrings(ids[0], resolve(&ids, "sonnet provider").?);
    try std.testing.expectEqualStrings(ids[0], resolve(&ids, "provider claude").?);
    try std.testing.expect(resolve(&ids, "unknown-private-model-987") == null);
    try std.testing.expect(resolve(&ids, "") == null);
}

test "model query ranking preserves substring token subsequence and partial bands" {
    try std.testing.expect(score("claude-sonnet", "claude") > score("vendor/claude-sonnet", "claude"));
    try std.testing.expect(score("vendor/claude-sonnet", "claude") > score("vendor/claude-sonnet", "sonnet vendor"));
    try std.testing.expect(score("vendor/claude-sonnet", "sonnet vendor") > score("vendor/claude-sonnet", "vcs"));
    try std.testing.expect(score("vendor/claude-sonnet", "vcs") > score("vendor/claude-sonnet", "claude missing"));
    try std.testing.expectEqual(@as(i32, 0), score("model", "xyz"));
}
