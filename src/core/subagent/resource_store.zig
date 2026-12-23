const std = @import("std");
const io = @import("../shared/io.zig");
const session_store = @import("../session/session_store.zig");
const snapshot = @import("snapshot_store.zig");
const contract = @import("resource_contract.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const Allocator = std.mem.Allocator;
const CommentFile = struct { schema_version: u8, items: []const contract.AssetComment };

pub const Store = struct {
    sessions: *session_store.Store,

    fn openRoot(self: Store, create: bool) !io.VerifiedDir {
        if (create and self.sessions.canonical_root.mode != .writable) return error.SessionStoreReadOnly;
        const sessions = &(self.sessions.canonical_root.sessions orelse return error.SessionStoreUnavailable);
        var profile = io.VerifiedDir{ .dir = try sessions.dir.openDir(io.getIo(), "..", .{ .iterate = true, .follow_symlinks = false }) };
        defer profile.close();
        return snapshot.openDirectory(&profile, profile_paths.subagent_resources_dir_name, create);
    }

    /// Caller owns the returned summary strings; release with freeSummary.
    /// The profile lock serializes exact-version create-only publication across
    /// parent sessions. A sync-uncertain rename is retained, never overwritten.
    pub fn publish(self: Store, alloc: Allocator, bundle: *snapshot.Bundle, asset: []const u8, version: []const u8, description: ?[]const u8) !contract.AssetSummary {
        try validateVersion(asset, version);
        try snapshot.validateOptionalText(description, 16 * 1024);
        var root = try self.openRoot(true);
        defer root.close();
        var lock = try io.acquireTimedAdvisoryLock(&root, ".library.lock", 2000);
        defer lock.release();
        var asset_dir = try snapshot.openDirectory(&root, asset, true);
        defer asset_dir.close();
        try snapshot.cleanupStages(&asset_dir);
        if (asset_dir.dir.statFile(io.getIo(), version, .{ .follow_symlinks = false })) |_| {
            return error.VersionExists;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        const id = try session_store.generateSessionId(alloc);
        defer alloc.free(id);
        const staging_name = try std.fmt.allocPrint(alloc, ".stage-{s}", .{id});
        defer alloc.free(staging_name);
        try asset_dir.dir.createDir(io.getIo(), staging_name, io.private_dir_permissions);
        var promoted = false;
        defer if (!promoted) asset_dir.dir.deleteTree(io.getIo(), staging_name) catch {};
        var staging = try snapshot.openDirectory(&asset_dir, staging_name, false);
        defer staging.close();
        {
            var state = try bundle.state.dupe(alloc);
            defer state.deinit(alloc);
            try session_store.copyOwnedContextArtifacts(alloc, &state, &bundle.dir, &staging);
            try snapshot.writeState(alloc, &staging, state);
        }
        var manifest = bundle.manifest;
        manifest.asset = asset;
        manifest.version = version;
        manifest.description = description;
        manifest.created_at_ms = io.milliTimestamp();
        try snapshot.writeManifest(alloc, &staging, manifest);
        var validated = try snapshot.loadDirectory(alloc, try snapshot.duplicateDirectory(&staging));
        defer validated.deinit(alloc);
        const summary = try duplicateSummary(alloc, summaryFor(validated.manifest));
        errdefer freeSummary(alloc, summary);
        try io.syncVerifiedDir(staging.dir);
        try asset_dir.dir.rename(staging_name, asset_dir.dir, version, io.getIo());
        promoted = true;
        io.syncVerifiedDir(asset_dir.dir) catch return error.SessionPersistenceUncertain;
        return summary;
    }

    pub fn load(self: Store, alloc: Allocator, asset: []const u8, version: []const u8) !snapshot.Bundle {
        try validateVersion(asset, version);
        var root = self.openRoot(false) catch |err| switch (err) {
            error.FileNotFound => return error.VersionUnavailable,
            else => return err,
        };
        defer root.close();
        var asset_dir = snapshot.openDirectory(&root, asset, false) catch |err| switch (err) {
            error.FileNotFound => return error.VersionUnavailable,
            else => return err,
        };
        defer asset_dir.close();
        const dir = snapshot.openDirectory(&asset_dir, version, false) catch |err| switch (err) {
            error.FileNotFound => return error.VersionUnavailable,
            else => return err,
        };
        var bundle = try snapshot.loadDirectory(alloc, dir);
        errdefer bundle.deinit(alloc);
        if (bundle.manifest.asset == null or !std.mem.eql(u8, bundle.manifest.asset.?, asset) or !std.mem.eql(u8, bundle.manifest.version.?, version)) return error.InvalidResourceVersion;
        return bundle;
    }

    /// Catalog inspection reads bounded manifests only, not history/artifacts.
    /// Explicit use/publish still require full bundle integrity checks.
    pub fn list(self: Store, alloc: Allocator, asset: ?[]const u8, limit: u32, cursor: ?[]const u8) !contract.OwnedAssetPage {
        try snapshot.validatePage(limit, cursor);
        if (asset) |name| if (!contract.validIdentifier(name)) return error.InvalidAsset;
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        var root = self.openRoot(false) catch |err| switch (err) {
            error.FileNotFound => return .{ .arena = arena, .value = .{ .items = &.{} } },
            else => return err,
        };
        defer root.close();
        const assets = try snapshot.listNames(a, &root);
        var items: std.ArrayList(contract.AssetSummary) = .empty;
        var started = cursor == null;
        var next: ?[]const u8 = null;
        outer: for (assets) |name| {
            if (asset) |filter| if (!std.mem.eql(u8, name, filter)) continue;
            var asset_dir = try snapshot.openDirectory(&root, name, false);
            defer asset_dir.close();
            const versions = try snapshot.listNames(a, &asset_dir);
            for (versions) |version| {
                const key = versionCursor(name, version);
                if (!started) {
                    if (std.mem.eql(u8, &key, cursor.?)) started = true;
                    continue;
                }
                if (items.items.len == limit) {
                    const last = items.items[items.items.len - 1];
                    const last_key = versionCursor(last.asset, last.version);
                    next = try a.dupe(u8, &last_key);
                    break :outer;
                }
                var directory = try snapshot.openDirectory(&asset_dir, version, false);
                defer directory.close();
                var metadata = try snapshot.readManifest(alloc, &directory);
                defer metadata.deinit();
                const manifest = metadata.value;
                if (manifest.asset == null or !std.mem.eql(u8, manifest.asset.?, name) or !std.mem.eql(u8, manifest.version.?, version)) return error.InvalidResourceVersion;
                try items.append(a, try duplicateSummary(a, summaryFor(manifest)));
            }
        }
        if (!started) return error.InvalidPageCursor;
        return .{ .arena = arena, .value = .{ .items = try items.toOwnedSlice(a), .next_cursor = next } };
    }

    /// Resource comments are explicit metadata outside immutable context bundles.
    /// They never enter a snapshot, instantiated session or provider input.
    pub fn addComment(self: Store, alloc: Allocator, asset: []const u8, version: []const u8, message: []const u8) !contract.AssetComment {
        try snapshot.validateOptionalText(message, 64 * 1024);
        if (message.len == 0) return error.InvalidComment;
        var bundle = try self.load(alloc, asset, version);
        defer bundle.deinit(alloc);
        var root = try self.openRoot(true);
        defer root.close();
        var lock = try io.acquireTimedAdvisoryLock(&root, ".library.lock", 2000);
        defer lock.release();
        var comments = try snapshot.openDirectory(&root, ".comments", true);
        defer comments.close();
        var asset_dir = try snapshot.openDirectory(&comments, asset, true);
        defer asset_dir.close();
        const filename = try std.fmt.allocPrint(alloc, "{s}.json", .{version});
        defer alloc.free(filename);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const current = try readComments(a, &asset_dir, filename, asset, version);
        if (current.items.len >= 4096) return error.CommentStoreFull;
        const id = try session_store.generateSessionId(a);
        const comment: contract.AssetComment = .{ .comment_id = id, .sender = "root", .asset = asset, .version = version, .message = message, .created_at_ms = io.milliTimestamp() };
        const items = try a.alloc(contract.AssetComment, current.items.len + 1);
        @memcpy(items[0..current.items.len], current.items);
        items[current.items.len] = comment;
        const result = try duplicateComment(alloc, comment);
        errdefer freeComment(alloc, result);
        const bytes = try std.json.Stringify.valueAlloc(a, CommentFile{ .schema_version = 1, .items = items }, .{});
        if (bytes.len > 64 * 1024 * 1024) return error.CommentStoreFull;
        try io.durableReplaceVerified(alloc, &asset_dir, filename, bytes);
        return result;
    }

    pub fn listComments(self: Store, alloc: Allocator, asset: []const u8, version: []const u8, after: ?[]const u8, limit: u32) !contract.OwnedAssetCommentPage {
        try snapshot.validatePage(limit, after);
        var bundle = try self.load(alloc, asset, version);
        defer bundle.deinit(alloc);
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        var root = try self.openRoot(false);
        defer root.close();
        var comments = snapshot.openDirectory(&root, ".comments", false) catch |err| switch (err) {
            error.FileNotFound => return .{ .arena = arena, .value = .{ .items = &.{} } },
            else => return err,
        };
        defer comments.close();
        var asset_dir = snapshot.openDirectory(&comments, asset, false) catch |err| switch (err) {
            error.FileNotFound => return .{ .arena = arena, .value = .{ .items = &.{} } },
            else => return err,
        };
        defer asset_dir.close();
        const filename = try std.fmt.allocPrint(a, "{s}.json", .{version});
        const current = try readComments(a, &asset_dir, filename, asset, version);
        var start: usize = 0;
        if (after) |id| {
            var found = false;
            for (current.items, 0..) |item, index| if (std.mem.eql(u8, item.comment_id, id)) {
                start = index + 1;
                found = true;
                break;
            };
            if (!found) return error.InvalidPageCursor;
        }
        const end = @min(current.items.len, start + limit);
        return .{ .arena = arena, .value = .{ .items = current.items[start..end], .next_after = if (end < current.items.len) current.items[end - 1].comment_id else null } };
    }
};

fn validateVersion(asset: []const u8, version: []const u8) !void {
    if (!contract.validIdentifier(asset)) return error.InvalidAsset;
    if (!contract.validIdentifier(version)) return error.InvalidVersion;
}
fn versionCursor(asset: []const u8, version: []const u8) [64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(asset);
    hash.update("\x00");
    hash.update(version);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}
fn summaryFor(manifest: snapshot.Manifest) contract.AssetSummary {
    return .{ .asset = manifest.asset.?, .version = manifest.version.?, .description = manifest.description, .source_workspace = manifest.source_workspace, .snapshot_id = manifest.snapshot_id, .created_at_ms = manifest.created_at_ms };
}
fn duplicateSummary(alloc: Allocator, value: contract.AssetSummary) !contract.AssetSummary {
    const asset = try alloc.dupe(u8, value.asset);
    errdefer alloc.free(asset);
    const version = try alloc.dupe(u8, value.version);
    errdefer alloc.free(version);
    const description = if (value.description) |text| try alloc.dupe(u8, text) else null;
    errdefer if (description) |text| alloc.free(text);
    const workspace = try alloc.dupe(u8, value.source_workspace);
    errdefer alloc.free(workspace);
    const id = try alloc.dupe(u8, value.snapshot_id);
    return .{ .asset = asset, .version = version, .description = description, .source_workspace = workspace, .snapshot_id = id, .created_at_ms = value.created_at_ms };
}
pub fn freeSummary(alloc: Allocator, value: contract.AssetSummary) void {
    alloc.free(value.asset);
    alloc.free(value.version);
    alloc.free(value.source_workspace);
    alloc.free(value.snapshot_id);
    if (value.description) |text| alloc.free(text);
}
fn readComments(alloc: Allocator, dir: *io.VerifiedDir, filename: []const u8, asset: []const u8, version: []const u8) !CommentFile {
    const bytes = snapshot.readFile(alloc, dir, filename, 64 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => return .{ .schema_version = 1, .items = &.{} },
        else => return err,
    };
    const parsed = try std.json.parseFromSliceLeaky(CommentFile, alloc, bytes, .{ .allocate = .alloc_always });
    if (parsed.schema_version != 1 or parsed.items.len > 4096) return error.InvalidCommentStore;
    for (parsed.items, 0..) |item, index| {
        if (!contract.validOpaqueId(item.comment_id) or !std.mem.eql(u8, item.sender, "root") or !std.mem.eql(u8, item.asset, asset) or !std.mem.eql(u8, item.version, version) or item.created_at_ms < 0 or item.message.len == 0) return error.InvalidCommentStore;
        try snapshot.validateOptionalText(item.message, 64 * 1024);
        for (parsed.items[0..index]) |earlier| if (std.mem.eql(u8, earlier.comment_id, item.comment_id)) return error.InvalidCommentStore;
    }
    return parsed;
}
fn duplicateComment(alloc: Allocator, value: contract.AssetComment) !contract.AssetComment {
    const id = try alloc.dupe(u8, value.comment_id);
    errdefer alloc.free(id);
    const sender = try alloc.dupe(u8, value.sender);
    errdefer alloc.free(sender);
    const asset = try alloc.dupe(u8, value.asset);
    errdefer alloc.free(asset);
    const version = try alloc.dupe(u8, value.version);
    errdefer alloc.free(version);
    const message = try alloc.dupe(u8, value.message);
    return .{ .comment_id = id, .sender = sender, .asset = asset, .version = version, .message = message, .created_at_ms = value.created_at_ms };
}
pub fn freeComment(alloc: Allocator, value: contract.AssetComment) void {
    alloc.free(value.comment_id);
    alloc.free(value.sender);
    alloc.free(value.asset);
    alloc.free(value.version);
    alloc.free(value.message);
}
