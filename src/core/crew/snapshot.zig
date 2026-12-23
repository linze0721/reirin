//! Owned request-scoped crew picture and durable cemetery page. Both output
//! formats borrow the same assembled snapshot, including explicit read health.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const i18n = @import("../i18n/i18n.zig");
const output_contracts = @import("../output/output_contracts.zig");
const model = @import("model.zig");
const collector = @import("collector.zig");
const live = @import("live.zig");
const store = @import("store.zig");
const memorial_store = @import("memorial_store.zig");
const host_target = @import("../hosts/target.zig");

pub const PageOptions = struct {
    offset: usize = 0,
    limit: usize = memorial_store.max_page_entries,
};

pub const Snapshot = struct {
    picture: model.Picture,
    page: ?memorial_store.Page = null,
    cemetery: output_contracts.CrewSnapshot.Cemetery = .{},

    pub fn deinit(self: *Snapshot, alloc: std.mem.Allocator) void {
        if (self.page) |*page| page.deinit(alloc);
        self.* = undefined;
    }

    /// The result borrows self and workspace_root through rendering.
    pub fn output(self: *const Snapshot, workspace_root: []const u8, locale: i18n.Locale) output_contracts.CrewSnapshot {
        return .{ .workspace_root = workspace_root, .locale = locale, .standing = &self.picture.standing, .picture = &self.picture, .cemetery = self.cemetery };
    }
};

/// Reads the durable ledger even when there is no session runtime. A canonical
/// main/side roster remains present; absent services are truthfully off duty.
pub fn durable(alloc: std.mem.Allocator, home_dir: []const u8, workspace_root: []const u8, options: PageOptions) !Snapshot {
    if (!std.fs.path.isAbsolute(workspace_root)) return error.InvalidParams;
    var loaded = try store.load(alloc, home_dir, workspace_root);
    defer loaded.deinit(alloc);
    var facts: collector.Snapshot = .{};
    loaded.ledger.standing(&facts.standing);
    if (loaded.recovered_from) |path| facts.standing.recovered_from.set(path);
    var subagents: [live.max_subagents]@import("roster.zig").SubagentInput = undefined;
    const picture = live.project(&.{}, .{ .facts = &facts, .now_wall_ms = io_mod.milliTimestamp() }, &subagents, &.{}, &.{}, &.{});
    return withPicture(alloc, home_dir, workspace_root, picture, options, null);
}

/// Cemetery read failures are data, not an empty-success result. Reconciliation
/// failures preserve a readable page but mark its provenance incomplete.
pub fn withPicture(alloc: std.mem.Allocator, home_dir: ?[]const u8, workspace_root: []const u8, picture: model.Picture, options: PageOptions, source_error: ?anyerror) !Snapshot {
    if (!std.fs.path.isAbsolute(workspace_root)) return error.InvalidParams;
    var result: Snapshot = .{ .picture = picture, .cemetery = .{ .offset = options.offset } };
    if (comptime host_target.is_wasm) {
        result.cemetery.source_error = "CemeteryUnavailable";
        return result;
    }
    const home = home_dir orelse {
        result.cemetery.source_error = "HomeUnavailable";
        return result;
    };
    result.page = memorial_store.page(alloc, home, workspace_root, options.offset, options.limit) catch |err| {
        if (err == error.OutOfMemory) return err;
        result.cemetery.source_error = @errorName(err);
        return result;
    };
    const page = result.page.?;
    result.cemetery = .{
        .available = true,
        .source_error = if (source_error) |err| @errorName(err) else null,
        .incomplete = source_error != null,
        .offset = options.offset,
        .total = page.total,
        .next_offset = page.next_offset,
        .revision = page.revision,
        .records = page.entries,
    };
    return result;
}

test "durable crew snapshot keeps canonical roster and explicit cemetery page" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(path);
    var snapshot = try durable(alloc, path, path, .{ .offset = 19, .limit = 4 });
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(@as(u8, 2), snapshot.picture.roster.len);
    try std.testing.expectEqualStrings("main", snapshot.picture.roster.items[0].key.slice());
    try std.testing.expect(snapshot.cemetery.available);
    try std.testing.expectEqual(@as(usize, 19), snapshot.cemetery.offset);
    try std.testing.expectEqual(@as(usize, 0), snapshot.cemetery.total);
}

test "cemetery unavailable and reconciliation incomplete are explicit" {
    const alloc = std.testing.allocator;
    var unavailable = try withPicture(alloc, null, "/workspace", .{}, .{}, null);
    defer unavailable.deinit(alloc);
    try std.testing.expect(!unavailable.cemetery.available);
    try std.testing.expectEqualStrings("HomeUnavailable", unavailable.cemetery.source_error.?);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var incomplete = try withPicture(alloc, home, home, .{}, .{}, error.CemeteryConflict);
    defer incomplete.deinit(alloc);
    try std.testing.expect(incomplete.cemetery.available);
    try std.testing.expect(incomplete.cemetery.incomplete);
    try std.testing.expectEqualStrings("CemeteryConflict", incomplete.cemetery.source_error.?);
}
