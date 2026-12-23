const std = @import("std");
const session_layout = @import("../session/session_layout.zig");

pub const max_identifier_bytes = 128;
pub const max_opaque_identifier_bytes = 255;
pub const max_page_items = 100;
/// User-chosen asset/version slugs, never generated session or snapshot IDs.
pub fn validIdentifier(value: []const u8) bool {
    if (value.len == 0 or value.len > max_identifier_bytes or !std.ascii.isAlphanumeric(value[0])) return false;
    for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-') return false;
    return true;
}

/// Generated identities and pagination tokens use the native session path
/// rules. URL-safe random IDs may start with '-' or '_'.
pub fn validOpaqueId(value: []const u8) bool {
    session_layout.validateSessionId(value) catch return false;
    return true;
}

pub const Origin = struct {
    snapshot_id: []const u8,
    source_child_id: []const u8,
    asset: ?[]const u8 = null,
    version: ?[]const u8 = null,
};
pub const SnapshotSummary = struct {
    snapshot_id: []const u8,
    child_id: []const u8,
    agent: ?[]const u8 = null,
    label: ?[]const u8 = null,
    created_at_ms: i64,
};
pub const AssetSummary = struct {
    asset: []const u8,
    version: []const u8,
    description: ?[]const u8 = null,
    source_workspace: []const u8,
    snapshot_id: []const u8,
    created_at_ms: i64,
};
pub const Comment = struct {
    comment_id: []const u8,
    sender: []const u8,
    agent: []const u8,
    message: []const u8,
    snapshot_id: ?[]const u8 = null,
    created_at_ms: i64,
};
pub const AssetComment = struct {
    comment_id: []const u8,
    sender: []const u8,
    asset: []const u8,
    version: []const u8,
    message: []const u8,
    created_at_ms: i64,
};
pub const SnapshotPage = struct { items: []const SnapshotSummary, next_cursor: ?[]const u8 = null };
pub const AssetPage = struct { items: []const AssetSummary, next_cursor: ?[]const u8 = null };
pub const CommentPage = struct { items: []const Comment, next_after: ?[]const u8 = null };
pub const AssetCommentPage = struct { items: []const AssetComment, next_after: ?[]const u8 = null };
pub const Data = union(enum) {
    snapshots: SnapshotPage,
    assets: AssetPage,
    comments: CommentPage,
    asset_comments: AssetCommentPage,
};

/// Pages own one short-lived arena; no session worker or artifact bytes are retained.
pub fn OwnedPage(comptime Page: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: Page,
        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };
}
pub const OwnedSnapshotPage = OwnedPage(SnapshotPage);
pub const OwnedAssetPage = OwnedPage(AssetPage);
pub const OwnedAssetCommentPage = OwnedPage(AssetCommentPage);

test "resource identifiers reject traversal and hidden names, and opaque identities accept leading URL-safe symbols" {
    for ([_][]const u8{ "", ".", "..", "../a", "a/b", "a\\b", ".hidden", "x\x00y", "é" }) |value| try std.testing.expect(!validIdentifier(value));
    for ([_][]const u8{ "agent", "1.2.3", "reviewer-v2", "case_name" }) |value| try std.testing.expect(validIdentifier(value));
    for ([_][]const u8{ "_snapshot", "-snapshot", "_child", "-comment", ".legacy-session", "id.with.dots" }) |value| {
        try std.testing.expect(validOpaqueId(value));
    }
    for ([_][]const u8{ "_asset", "-asset", ".asset" }) |value| try std.testing.expect(!validIdentifier(value));
    for ([_][]const u8{ "", ".", "..", "../x", "a/b", "a\\b", "x\x00y", "é" }) |value| try std.testing.expect(!validOpaqueId(value));
    const maximum = [_]u8{'a'} ** 255;
    try std.testing.expect(validOpaqueId(&maximum));
    const oversized = [_]u8{'a'} ** 256;
    try std.testing.expect(!validOpaqueId(&oversized));
}
