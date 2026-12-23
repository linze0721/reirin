const std = @import("std");
const test_tier = @import("test_tier");
const io = @import("../shared/io.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const session_store = @import("../session/session_store.zig");
const codec = @import("../session/session_codec.zig");
const contract = @import("resource_contract.zig");
const Allocator = std.mem.Allocator;
const max_bundle_bytes = 64 * 1024 * 1024;
const max_manifest_bytes = 1024 * 1024;

pub const Manifest = struct {
    schema_version: u8,
    snapshot_id: []const u8,
    child_id: []const u8,
    agent: ?[]const u8 = null,
    instructions: ?[]const u8 = null,
    label: ?[]const u8 = null,
    source_workspace: []const u8,
    created_at_ms: i64,
    asset: ?[]const u8 = null,
    version: ?[]const u8 = null,
    description: ?[]const u8 = null,
    digest: []const u8 = "",
};

/// Owns only native projection state, manifest strings and a pinned directory.
/// No source-session handle or worker is retained; artifacts remain on disk.
pub const Bundle = struct {
    manifest_storage: std.json.Parsed(Manifest),
    manifest: Manifest,
    state: codec.DurableSessionState,
    dir: io.VerifiedDir,

    pub fn deinit(self: *Bundle, alloc: Allocator) void {
        self.state.deinit(alloc);
        self.manifest_storage.deinit();
        self.dir.close();
        self.* = undefined;
    }
    pub fn materialize(self: *Bundle, alloc: Allocator, sessions: *session_store.Store, parent_id: []const u8) ![]u8 {
        return sessions.materializeOwnedChildContext(alloc, parent_id, self.state, &self.dir);
    }
};

pub const Store = struct {
    sessions: *session_store.Store,
    parent_id: []const u8,

    fn openRoot(self: Store, create: bool) !io.VerifiedDir {
        if (create and self.sessions.canonical_root.mode != .writable) return error.SessionStoreReadOnly;
        try session_store.validateSessionId(self.parent_id);
        const sessions = &(self.sessions.canonical_root.sessions orelse return error.SessionStoreUnavailable);
        var parent = try openDirectory(sessions, self.parent_id, false);
        defer parent.close();
        var controls = try openDirectory(&parent, "subagent", create);
        defer controls.close();
        return openDirectory(&controls, "snapshots", create);
    }

    /// Caller owns every string in the returned summary; use freeSummary.
    pub fn capture(self: Store, alloc: Allocator, child_id: []const u8, agent: ?[]const u8, instructions: ?[]const u8, label: ?[]const u8) !contract.SnapshotSummary {
        try validateOptionalText(label, 1024);
        try validateOptionalText(instructions, 64 * 1024);
        var root = try self.openRoot(true);
        defer root.close();
        var lock = try io.acquireTimedAdvisoryLock(&root, "snapshots.lock", 2000);
        defer lock.release();
        try cleanupStages(&root);
        const id = try session_store.generateSessionId(alloc);
        defer alloc.free(id);
        const staging_name = try std.fmt.allocPrint(alloc, ".stage-{s}", .{id});
        defer alloc.free(staging_name);
        try root.dir.createDir(io.getIo(), staging_name, io.private_dir_permissions);
        var promoted = false;
        defer if (!promoted) root.dir.deleteTree(io.getIo(), staging_name) catch {};
        var staging = try openDirectory(&root, staging_name, false);
        defer staging.close();
        const source_workspace = context: {
            var state = try self.sessions.exportOwnedChildContext(alloc, self.parent_id, child_id, &staging);
            defer state.deinit(alloc);
            try writeState(alloc, &staging, state);
            break :context try alloc.dupe(u8, state.workspace_root);
        };
        defer alloc.free(source_workspace);
        const manifest: Manifest = .{
            .schema_version = 1,
            .snapshot_id = id,
            .child_id = child_id,
            .agent = agent,
            .instructions = instructions,
            .label = label,
            .source_workspace = source_workspace,
            .created_at_ms = io.milliTimestamp(),
        };
        try writeManifest(alloc, &staging, manifest);
        var validated = try loadDirectory(alloc, try duplicateDirectory(&staging));
        defer validated.deinit(alloc);
        const summary = try duplicateSummary(alloc, summaryFor(validated.manifest));
        errdefer freeSummary(alloc, summary);
        try io.syncVerifiedDir(staging.dir);
        try root.dir.rename(staging_name, root.dir, id, io.getIo());
        promoted = true;
        io.syncVerifiedDir(root.dir) catch return error.SessionPersistenceUncertain;
        return summary;
    }

    pub fn load(self: Store, alloc: Allocator, snapshot_id: []const u8) !Bundle {
        if (!contract.validOpaqueId(snapshot_id)) return error.InvalidSnapshotId;
        var root = self.openRoot(false) catch |err| switch (err) {
            error.FileNotFound => return error.SnapshotUnavailable,
            else => return err,
        };
        defer root.close();
        const dir = openDirectory(&root, snapshot_id, false) catch |err| switch (err) {
            error.FileNotFound => return error.SnapshotUnavailable,
            else => return err,
        };
        var bundle = try loadDirectory(alloc, dir);
        errdefer bundle.deinit(alloc);
        if (!std.mem.eql(u8, bundle.manifest.snapshot_id, snapshot_id) or bundle.manifest.asset != null or bundle.manifest.version != null) return error.InvalidSnapshot;
        return bundle;
    }

    /// Catalog summaries validate manifest structure only. Context and artifact
    /// integrity are checked when the selected bundle is loaded for an action.
    pub fn list(self: Store, alloc: Allocator, agent: ?[]const u8, limit: u32, cursor: ?[]const u8) !contract.OwnedSnapshotPage {
        try validatePage(limit, cursor);
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        var root = self.openRoot(false) catch |err| switch (err) {
            error.FileNotFound => return .{ .arena = arena, .value = .{ .items = &.{} } },
            else => return err,
        };
        defer root.close();
        const names = try listNamesMatching(a, &root, true);
        var items: std.ArrayList(contract.SnapshotSummary) = .empty;
        var next: ?[]const u8 = null;
        for (names) |name| {
            if (cursor) |after| if (std.mem.order(u8, name, after) != .gt) continue;
            if (agent == null and items.items.len == limit) {
                next = items.items[items.items.len - 1].snapshot_id;
                break;
            }
            var directory = try openDirectory(&root, name, false);
            defer directory.close();
            var metadata = try readManifest(alloc, &directory);
            defer metadata.deinit();
            const manifest = metadata.value;
            if (!std.mem.eql(u8, manifest.snapshot_id, name) or manifest.asset != null or manifest.version != null) return error.InvalidSnapshot;
            if (agent) |filter| {
                if (!std.mem.eql(u8, filter, manifest.child_id) and !(manifest.agent != null and std.mem.eql(u8, filter, manifest.agent.?))) continue;
            }
            if (items.items.len == limit) {
                next = items.items[items.items.len - 1].snapshot_id;
                break;
            }
            try items.append(a, try duplicateSummary(a, summaryFor(manifest)));
        }
        return .{ .arena = arena, .value = .{ .items = try items.toOwnedSlice(a), .next_cursor = next } };
    }
};

fn summaryFor(manifest: Manifest) contract.SnapshotSummary {
    return .{ .snapshot_id = manifest.snapshot_id, .child_id = manifest.child_id, .agent = manifest.agent, .label = manifest.label, .created_at_ms = manifest.created_at_ms };
}
fn duplicateSummary(alloc: Allocator, value: contract.SnapshotSummary) !contract.SnapshotSummary {
    const id = try alloc.dupe(u8, value.snapshot_id);
    errdefer alloc.free(id);
    const child = try alloc.dupe(u8, value.child_id);
    errdefer alloc.free(child);
    const agent = if (value.agent) |text| try alloc.dupe(u8, text) else null;
    errdefer if (agent) |text| alloc.free(text);
    const label = if (value.label) |text| try alloc.dupe(u8, text) else null;
    return .{ .snapshot_id = id, .child_id = child, .agent = agent, .label = label, .created_at_ms = value.created_at_ms };
}
pub fn freeSummary(alloc: Allocator, value: contract.SnapshotSummary) void {
    alloc.free(value.snapshot_id);
    alloc.free(value.child_id);
    if (value.agent) |text| alloc.free(text);
    if (value.label) |text| alloc.free(text);
}

pub fn validateOptionalText(value: ?[]const u8, max: usize) !void {
    if (value) |text| if (text.len > max or !std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidResourceText;
}
pub fn validatePage(limit: u32, cursor: ?[]const u8) !void {
    if (limit == 0 or limit > contract.max_page_items) return error.InvalidPageLimit;
    if (cursor) |text| if (!contract.validOpaqueId(text)) return error.InvalidPageCursor;
}

pub fn openDirectory(parent: *const io.VerifiedDir, name: []const u8, create: bool) !io.VerifiedDir {
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\") != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.SessionPathUnsafe;
    if (create) {
        var mutable = parent.*;
        return io.openOrCreateVerifiedPrivateDir(&mutable, name);
    }
    var dir = try parent.dir.openDir(io.getIo(), name, .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io.getIo());
    const stat = try dir.stat(io.getIo());
    if (stat.kind != .directory) return error.SessionPathUnsafe;
    if (@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o700) return error.SessionPathUnsafe;
    return .{ .dir = dir };
}
pub fn duplicateDirectory(dir: *const io.VerifiedDir) !io.VerifiedDir {
    return .{ .dir = try dir.dir.openDir(io.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
}
pub fn readFile(alloc: Allocator, dir: *const io.VerifiedDir, name: []const u8, max: usize) ![]u8 {
    var file = try io.openExistingRegularFile(dir.dir, name, .read_only);
    defer file.close(io.getIo());
    return io.readFileToEnd(alloc, &file, max);
}
pub fn writeState(alloc: Allocator, dir: *io.VerifiedDir, state: codec.DurableSessionState) !void {
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    _ = try codec.encodeState(state, &output.writer);
    if (output.written().len > max_bundle_bytes) return error.ContextTooLarge;
    try io.durableReplaceVerified(alloc, dir, "state.json", output.written());
}
pub fn writeManifest(alloc: Allocator, dir: *io.VerifiedDir, source: Manifest) !void {
    var manifest = source;
    const digest = try bundleDigest(alloc, dir, manifest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    manifest.digest = &hex;
    const bytes = try std.json.Stringify.valueAlloc(alloc, manifest, .{});
    defer alloc.free(bytes);
    if (bytes.len > max_manifest_bytes) return error.ContextTooLarge;
    try io.durableReplaceVerified(alloc, dir, "manifest.json", bytes);
}

/// Parses only bounded metadata, never state/history or artifact bytes. Caller
/// owns the parsed manifest. This does not attest bundle-content integrity.
pub fn readManifest(alloc: Allocator, dir: *const io.VerifiedDir) !std.json.Parsed(Manifest) {
    const bytes = try readFile(alloc, dir, "manifest.json", max_manifest_bytes);
    defer alloc.free(bytes);
    var parsed = std.json.parseFromSlice(Manifest, alloc, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidSnapshot,
    };
    errdefer parsed.deinit();
    const m = parsed.value;
    if (m.schema_version != 1 or !contract.validOpaqueId(m.snapshot_id) or !contract.validOpaqueId(m.child_id) or m.digest.len != 64 or m.created_at_ms < 0) return error.InvalidSnapshot;
    for (m.digest) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return error.InvalidSnapshot;
    if ((m.asset == null) != (m.version == null)) return error.InvalidSnapshot;
    if (m.asset) |asset| if (!contract.validIdentifier(asset) or !contract.validIdentifier(m.version.?)) return error.InvalidSnapshot;
    try validateOptionalText(m.agent, 128);
    try validateOptionalText(m.instructions, 64 * 1024);
    try validateOptionalText(m.label, 1024);
    try validateOptionalText(m.description, 16 * 1024);
    try validateOptionalText(m.source_workspace, std.Io.Dir.max_path_bytes);
    if (!std.fs.path.isAbsolute(m.source_workspace)) return error.InvalidSnapshot;
    return parsed;
}

/// Consumes dir on every return. Validates all included bytes, not only metadata.
pub fn loadDirectory(alloc: Allocator, directory: io.VerifiedDir) !Bundle {
    return loadDirectoryInner(alloc, directory) catch |err| switch (err) {
        error.OutOfMemory, error.InvalidSnapshot, error.ContextIncompatible => return err,
        error.InvalidResourceText, error.ContextTooLarge => return error.ContextIncompatible,
        else => return error.ArtifactUnavailable,
    };
}

fn loadDirectoryInner(alloc: Allocator, directory: io.VerifiedDir) !Bundle {
    var dir = directory;
    errdefer dir.close();
    var parsed = try readManifest(alloc, &dir);
    errdefer parsed.deinit();
    const m = parsed.value;
    const digest = try bundleDigest(alloc, &dir, m);
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, m.digest, &hex)) return error.ArtifactUnavailable;
    const state_bytes = try readFile(alloc, &dir, "state.json", max_bundle_bytes);
    defer alloc.free(state_bytes);
    var reader = std.Io.Reader.fixed(state_bytes);
    var state = codec.decodeState(alloc, &reader, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.ContextIncompatible,
    };
    errdefer state.deinit(alloc);
    if (!state.subagent_child or state.recovery_checkpoint != null or state.last_subagent_work_id != null or state.usage != null or state.total_input_tokens != 0 or state.total_output_tokens != 0 or state.permission_state.rules.items.len != 0) return error.InvalidSnapshot;
    if (!std.mem.eql(u8, state.id, m.child_id)) return error.InvalidSnapshot;
    for (state.history) |turn| if (@import("../session/session.zig").historyTurnWorkId(turn) != null) return error.InvalidSnapshot;
    return .{ .manifest_storage = parsed, .manifest = m, .state = state, .dir = dir };
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
pub fn listNames(alloc: Allocator, root: *const io.VerifiedDir) ![][]const u8 {
    return listNamesMatching(alloc, root, false);
}

fn listNamesMatching(alloc: Allocator, root: *const io.VerifiedDir, comptime opaque_ids: bool) ![][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    var iterator = root.dir.iterate();
    while (try iterator.next(io.getIo())) |entry| {
        if (comptime opaque_ids) {
            if (!contract.validOpaqueId(entry.name) or entry.name[0] == '.') continue;
        } else if (!contract.validIdentifier(entry.name)) continue;
        if (entry.kind != .directory) continue;
        if (names.items.len >= 100_000) return error.ResourceLibraryTooLarge;
        const name = try alloc.dupe(u8, entry.name);
        errdefer alloc.free(name);
        try names.append(alloc, name);
    }
    sort_utils.sort([]const u8, names.items, {}, lessThan);
    return names.toOwnedSlice(alloc);
}

fn bundleDigest(alloc: Allocator, root: *io.VerifiedDir, source: Manifest) ![32]u8 {
    var manifest = source;
    manifest.digest = "";
    const bytes = try std.json.Stringify.valueAlloc(alloc, manifest, .{});
    defer alloc.free(bytes);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("reirin.subagent.bundle.v1\x00");
    hasher.update(bytes);
    hasher.update("\x00");
    var budget: u64 = 1024 * 1024 * 1024;
    try digestDirectory(alloc, root, "", &hasher, &budget, 0);
    return hasher.finalResult();
}
fn digestDirectory(alloc: Allocator, dir: *io.VerifiedDir, prefix: []const u8, hasher: *std.crypto.hash.sha2.Sha256, budget: *u64, depth: usize) !void {
    if (depth > 2) return error.InvalidSnapshot;
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    var iterator = dir.dir.iterate();
    while (try iterator.next(io.getIo())) |entry| {
        if (depth == 0 and std.mem.eql(u8, entry.name, "manifest.json")) continue;
        if (names.items.len >= 100_000) return error.ContextTooLarge;
        const name = try alloc.dupe(u8, entry.name);
        errdefer alloc.free(name);
        try names.append(alloc, name);
    }
    sort_utils.sort([]const u8, names.items, {}, lessThan);
    for (names.items) |name| {
        if (budget.* == 0) return error.ContextTooLarge;
        budget.* -= 1;
        const path = try std.fmt.allocPrint(alloc, "{s}{s}", .{ prefix, name });
        defer alloc.free(path);
        const stat = try dir.dir.statFile(io.getIo(), name, .{ .follow_symlinks = false });
        if (stat.kind == .directory) {
            if (!std.mem.eql(u8, path, "images") and !std.mem.eql(u8, path, "tool-results") and !std.mem.eql(u8, path, "logs") and !std.mem.eql(u8, path, "logs/commands")) return error.InvalidSnapshot;
            var child = try openDirectory(dir, name, false);
            defer child.close();
            const child_prefix = try std.fmt.allocPrint(alloc, "{s}/", .{path});
            defer alloc.free(child_prefix);
            try digestDirectory(alloc, &child, child_prefix, hasher, budget, depth + 1);
        } else {
            if (stat.kind != .file or (depth == 0 and !std.mem.eql(u8, name, "state.json")) or (std.mem.eql(u8, prefix, "logs/"))) return error.InvalidSnapshot;
            if (name.len == 0 or name.len > 255 or std.mem.indexOfAny(u8, name, "/\\") != null or name[0] == '.' or stat.size > budget.*) return error.ArtifactUnavailable;
            budget.* -= stat.size;
            var file = try io.openExistingRegularFile(dir.dir, name, .read_only);
            defer file.close(io.getIo());
            hasher.update(path);
            hasher.update("\x00");
            var size_bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, &size_bytes, stat.size, .big);
            hasher.update(&size_bytes);
            var buffer: [64 * 1024]u8 = undefined;
            var offset: u64 = 0;
            while (offset < stat.size) {
                const count: usize = @intCast(@min(buffer.len, stat.size - offset));
                const n = try file.readPositionalAll(io.getIo(), buffer[0..count], offset);
                if (n != count) return error.ArtifactUnavailable;
                hasher.update(buffer[0..n]);
                offset += n;
            }
            if (try file.length(io.getIo()) != stat.size) return error.ArtifactUnavailable;
            hasher.update("\x00");
        }
    }
}

/// Called only while holding the publication lock. Interrupted unpublished
/// copies are reclaimed on the next write; committed bundles are never GC'd.
pub fn cleanupStages(root: *io.VerifiedDir) !void {
    var iterator = root.dir.iterate();
    var changed = false;
    while (try iterator.next(io.getIo())) |entry| {
        if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, ".stage-")) continue;
        if (!contract.validOpaqueId(entry.name[7..])) continue;
        try root.dir.deleteTree(io.getIo(), entry.name);
        changed = true;
    }
    if (changed) try io.syncVerifiedDir(root.dir);
}

const TestFixture = struct {
    sessions: session_store.Store,
    home: []u8,
    workspace: []u8,

    fn init(alloc: Allocator, tmp: *std.testing.TmpDir) !TestFixture {
        try tmp.dir.createDirPath(io.getIo(), "home");
        try tmp.dir.createDirPath(io.getIo(), "workspace");
        const home = try io.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        var sessions = try session_store.Store.initFromHome(alloc, home, workspace);
        errdefer sessions.deinit(alloc);
        var parent = try startTestSession(alloc, &sessions, "parent", false);
        parent.deinit(alloc);
        return .{ .sessions = sessions, .home = home, .workspace = workspace };
    }
    fn deinit(self: *TestFixture, alloc: Allocator) void {
        self.sessions.deinit(alloc);
        alloc.free(self.home);
        alloc.free(self.workspace);
    }
};

fn startTestSession(alloc: Allocator, sessions: *session_store.Store, id: []const u8, child: bool) !session_store.LoadedWritableSession {
    var state: codec.DurableSessionState = .{
        .id = try alloc.dupe(u8, id),
        .origin_workspace_root = try alloc.dupe(u8, sessions.workspace_root),
        .workspace_root = try alloc.dupe(u8, sessions.workspace_root),
        .created_at_ms = 10,
        .updated_at_ms = 10,
        .conversation_language = .literal("en"),
        .preferences = .{ .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"), .model = try alloc.dupe(u8, "test/model"), .effort = .literal("high"), .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .subagent_child = child,
    };
    defer state.deinit(alloc);
    var writer = try sessions.startWritableSession(alloc, state);
    errdefer writer.deinit(alloc);
    if (child) {
        var owner = try (try writer.childCapability()).createExclusiveFile(alloc, .subagent_control, "owner.json");
        defer owner.deinit();
        try owner.writeAll("{\"schema_version\":1,\"parent_id\":\"parent\"}");
        try owner.sync();
    }
    return writer;
}

fn appendTestTurn(alloc: Allocator, writer: *session_store.LoadedWritableSession, text: []const u8, tokens: u64) !void {
    _ = try writer.appendEvent(alloc, .{ .history_turn_committed = .{
        .conversation_language = .literal("en"),
        .total_input_tokens = tokens,
        .total_output_tokens = tokens,
        .turn = .{ .assistant = .{ .user = .{ .text = @constCast(text) }, .assistant = @constCast("saved response") } },
    } }, 20);
}

test "subagent owned context snapshot and immutable resource own referenced artifacts after source deletion" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestFixture.init(alloc, &tmp);
    defer fixture.deinit(alloc);
    var source = try startTestSession(alloc, &fixture.sessions, "source", true);
    var source_open = true;
    defer if (source_open) source.deinit(alloc);
    const results = @import("../session/result_store.zig");
    const handle = try results.storeLargeResultManaged(alloc, try source.childCapability(), "selected-call", "read_file", "owned complete result\x00\xff");
    defer alloc.free(handle);
    const private_handle = try results.storeLargeResultManaged(alloc, try source.childCapability(), "other-branch-call", "read_file", "private unselected bytes");
    defer alloc.free(private_handle);
    const permissions = @import("../permissions/session_permission_state.zig");
    var rules = [_]permissions.Rule{.{ .id = .{ .value = 1 }, .key = try permissions.RuleKey.init(.command, "source-only-command"), .display_identity = @constCast("source-only-command"), .decision = .allow, .generation = 1 }};
    try source.replacePermissionState(alloc, .{ .next_generation = 2, .rules = std.ArrayList(permissions.Rule).fromOwnedSlice(&rules) }, 20);
    const events = @import("../session/session_event.zig");
    const frames = [_]events.ConversationEvent{
        .{ .user = .{ .text = "selected fact", .work_id = "old-work" } },
        .{ .tool_call = .{ .call_id = "selected-call", .tool_name = "read_file", .arguments_json = "{}" } },
        .{ .tool_result = .{ .call_id = "selected-call", .tool_name = "read_file", .status = .success, .artifact_ref = handle, .stored_bytes = 23, .output_bytes = 23, .completeness = .complete, .preview = "owned result" } },
        .{ .assistant = .{ .text = "saved response" } },
        .{ .turn_completed = .{} },
    };
    for (frames) |event| _ = try source.conversation_writer.append(alloc, 20, event);
    source.deinit(alloc);
    source_open = false;
    const snapshots: Store = .{ .sessions = &fixture.sessions, .parent_id = "parent" };
    const summary = try snapshots.capture(alloc, "source", "reviewer", "saved instructions", "before future");
    defer freeSummary(alloc, summary);
    var bundle = try snapshots.load(alloc, summary.snapshot_id);
    defer bundle.deinit(alloc);
    try std.testing.expect(bundle.state.last_subagent_work_id == null);
    try std.testing.expect(@import("../session/session.zig").historyTurnWorkId(bundle.state.history[0]) == null);
    var artifacts = try @import("../session/session_child_store.zig").SessionChildCapability.init(alloc, bundle.dir.dir, "", .read_only);
    defer artifacts.deinit();
    try std.testing.expectError(error.FileNotFound, artifacts.openFileReadOnly(alloc, .tool_results, private_handle));
    const resources: @import("resource_store.zig").Store = .{ .sessions = &fixture.sessions };
    const published = try resources.publish(alloc, &bundle, "reviewer", "v1", "private local resource");
    defer @import("resource_store.zig").freeSummary(alloc, published);
    try std.testing.expectError(error.VersionExists, resources.publish(alloc, &bundle, "reviewer", "v1", null));
    const replica = try bundle.materialize(alloc, &fixture.sessions, "parent");
    defer alloc.free(replica);
    var visible = try @import("resume_admission.zig").listVisiblePage(
        fixture.sessions,
        alloc,
        .all_workspaces,
        null,
        session_store.session_list_max_limit,
    );
    defer visible.deinit(alloc);
    try std.testing.expect(!visible.has_more);
    for (visible.summaries.items) |item| try std.testing.expect(!std.mem.eql(u8, item.id, replica));
    try (fixture.sessions.canonical_root.sessions.?).dir.deleteTree(io.getIo(), "source");
    var detached = try resources.load(alloc, "reviewer", "v1");
    defer detached.deinit(alloc);
    const instance = try detached.materialize(alloc, &fixture.sessions, "parent");
    defer alloc.free(instance);
    var installed = try fixture.sessions.resumeForWrite(alloc, instance);
    defer installed.deinit(alloc);
    try std.testing.expect(installed.state.subagent_child);
    try std.testing.expect(installed.state.last_subagent_work_id == null);
    try std.testing.expectEqual(@as(usize, 0), installed.state.permission_state.rules.items.len);
    try std.testing.expectError(error.SessionTreeChildSession, fixture.sessions.forkSession(alloc, &installed, null));
    var owned = try (try installed.childCapability()).openFileReadOnly(alloc, .tool_results, handle);
    defer owned.deinit();
    const bytes = try owned.readToEnd(alloc, 1024);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("owned complete result\x00\xff", bytes);
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(a: Allocator, store: Store, id: []const u8) !void {
            var value = try store.load(a, id);
            defer value.deinit(a);
        }
    }.check, .{ snapshots, summary.snapshot_id });
    var other_parent = try startTestSession(alloc, &fixture.sessions, "other-parent", false);
    other_parent.deinit(alloc);
    try (fixture.sessions.canonical_root.sessions.?).dir.deleteTree(io.getIo(), "parent");
    var source_absent = try resources.load(alloc, "reviewer", "v1");
    defer source_absent.deinit(alloc);
    const independent = try source_absent.materialize(alloc, &fixture.sessions, "other-parent");
    defer alloc.free(independent);
    var control = try fixture.sessions.openSubagentControlCapabilityReadOnly(alloc, independent, .{});
    defer control.deinit();
    var marker = try control.openFileReadOnly(alloc, .subagent_control, "owner.json");
    defer marker.deinit();
    const marker_bytes = try marker.readToEnd(alloc, 4096);
    defer alloc.free(marker_bytes);
    var owner = try std.json.parseFromSlice(struct { schema_version: u8, parent_id: []const u8 }, alloc, marker_bytes, .{});
    defer owner.deinit();
    try std.testing.expectEqualStrings("other-parent", owner.value.parent_id);
    const note = try resources.addComment(alloc, "reviewer", "v1", "explicit resource metadata only");
    defer @import("resource_store.zig").freeComment(alloc, note);
    var notes = try resources.listComments(alloc, "reviewer", "v1", null, 1);
    defer notes.deinit();
    try std.testing.expectEqual(@as(usize, 1), notes.value.items.len);
    try std.testing.expectEqualStrings(note.comment_id, notes.value.items[0].comment_id);
    try std.testing.expectEqualStrings("saved instructions", source_absent.manifest.instructions.?);
    try io.durableReplaceVerified(alloc, &source_absent.dir, "state.json", "corrupted native projection");
    try std.testing.expectError(error.ArtifactUnavailable, resources.load(alloc, "reviewer", "v1"));
}

test "subagent owned context missing or corrupt snapcompact page rejects snapshot without publication" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |corrupt| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var fixture = try TestFixture.init(alloc, &tmp);
        defer fixture.deinit(alloc);
        var source = try startTestSession(alloc, &fixture.sessions, "source", true);
        var source_open = true;
        defer if (source_open) source.deinit(alloc);
        try appendTestTurn(alloc, &source, "before compaction", 3);
        const images = @import("../images/image_attachments.zig");
        const frame = try images.captureInlineImageBytesInMemory(alloc, 9, "image/png", "\x89PNG\r\n\x1a\nvalid snapcompact page");
        defer @import("../shared/types.zig").freeImageAttachment(alloc, frame);
        var frames = [_]@import("../shared/types.zig").ImageAttachment{frame};
        _ = try source.commitContextCompaction(alloc, .{ .summary = @constCast("saved compacted context"), .removed_turn_count = 1, .compaction_count = 1, .frames = &frames }, null, null, 30);
        const name = try std.fmt.allocPrint(alloc, "image-9-{s}.bin", .{frame.snapshot_sha256.?[0..16]});
        defer alloc.free(name);
        var pages = try openDirectory(&source.log.dir, "images", false);
        defer pages.close();
        if (corrupt) try io.durableReplaceVerified(alloc, &pages, name, "\x89PNG\r\n\x1a\ncorrupted bytes") else try pages.dir.deleteFile(io.getIo(), name);
        source.deinit(alloc);
        source_open = false;
        const snapshots: Store = .{ .sessions = &fixture.sessions, .parent_id = "parent" };
        try std.testing.expectError(error.ArtifactUnavailable, snapshots.capture(alloc, "source", "reviewer", null, null));
        var listed = try snapshots.list(alloc, null, 100, null);
        defer listed.deinit();
        try std.testing.expectEqual(@as(usize, 0), listed.value.items.len);
        const resources: @import("resource_store.zig").Store = .{ .sessions = &fixture.sessions };
        var versions = try resources.list(alloc, null, 100, null);
        defer versions.deinit();
        try std.testing.expectEqual(@as(usize, 0), versions.value.items.len);
    }
}

test "subagent owned context foreign parent capture fails closed without reparenting" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestFixture.init(alloc, &tmp);
    defer fixture.deinit(alloc);
    var source = try startTestSession(alloc, &fixture.sessions, "source", true);
    try appendTestTurn(alloc, &source, "private context", 3);
    source.deinit(alloc);
    var other = try startTestSession(alloc, &fixture.sessions, "other-parent", false);
    other.deinit(alloc);
    const foreign: Store = .{ .sessions = &fixture.sessions, .parent_id = "other-parent" };
    try std.testing.expectError(error.SnapshotOwnerMismatch, foreign.capture(alloc, "source", "reviewer", null, null));
    var empty = try foreign.list(alloc, null, 100, null);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.value.items.len);
    const rightful: Store = .{ .sessions = &fixture.sessions, .parent_id = "parent" };
    const saved = try rightful.capture(alloc, "source", "reviewer", null, null);
    defer freeSummary(alloc, saved);
    var bundle = try rightful.load(alloc, saved.snapshot_id);
    defer bundle.deinit(alloc);
    try std.testing.expectEqualStrings("private context", bundle.state.history[0].assistant.user.text);
}

test "subagent owned context catalogs read metadata without hydrating or checking artifact bodies" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestFixture.init(alloc, &tmp);
    defer fixture.deinit(alloc);
    var source = try startTestSession(alloc, &fixture.sessions, "source", true);
    try appendTestTurn(alloc, &source, "saved context", 3);
    source.deinit(alloc);
    const snapshots: Store = .{ .sessions = &fixture.sessions, .parent_id = "parent" };
    const saved = try snapshots.capture(alloc, "source", "reviewer", null, null);
    defer freeSummary(alloc, saved);
    var bundle = try snapshots.load(alloc, saved.snapshot_id);
    defer bundle.deinit(alloc);
    const resources: @import("resource_store.zig").Store = .{ .sessions = &fixture.sessions };
    const first = try resources.publish(alloc, &bundle, "reviewer", "v1", null);
    defer @import("resource_store.zig").freeSummary(alloc, first);
    const second = try resources.publish(alloc, &bundle, "reviewer", "v2", null);
    defer @import("resource_store.zig").freeSummary(alloc, second);
    var version = try resources.load(alloc, "reviewer", "v1");
    defer version.deinit(alloc);
    try version.dir.dir.deleteFile(io.getIo(), "state.json");
    try bundle.dir.dir.deleteFile(io.getIo(), "state.json");
    var snapshot_page = try snapshots.list(alloc, null, 1, null);
    defer snapshot_page.deinit();
    try std.testing.expectEqual(@as(usize, 1), snapshot_page.value.items.len);
    try std.testing.expectEqualStrings(saved.snapshot_id, snapshot_page.value.items[0].snapshot_id);
    var page = try resources.list(alloc, null, 1, null);
    defer page.deinit();
    try std.testing.expectEqual(@as(usize, 1), page.value.items.len);
    try std.testing.expectEqualStrings("v1", page.value.items[0].version);
    try std.testing.expect(page.value.next_cursor != null);
    try std.testing.expectError(error.ArtifactUnavailable, snapshots.load(alloc, saved.snapshot_id));
    try std.testing.expectError(error.ArtifactUnavailable, resources.load(alloc, "reviewer", "v1"));
    // A cursor is located by immutable directory identity. Previous pages'
    // manifests are not reopened or interpreted just to reach the next page.
    try version.dir.dir.deleteFile(io.getIo(), "manifest.json");
    var next = try resources.list(alloc, null, 1, page.value.next_cursor);
    defer next.deinit();
    try std.testing.expectEqual(@as(usize, 1), next.value.items.len);
    try std.testing.expectEqualStrings("v2", next.value.items[0].version);
}

test "subagent owned context captures child workspace provenance after parent workspace resume" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestFixture.init(alloc, &tmp);
    defer fixture.deinit(alloc);
    var source = try startTestSession(alloc, &fixture.sessions, "source", true);
    try appendTestTurn(alloc, &source, "context from source workspace", 3);
    source.deinit(alloc);

    try tmp.dir.createDirPath(io.getIo(), "destination");
    const destination = try io.dirRealpathAlloc(alloc, tmp.dir, "destination");
    defer alloc.free(destination);
    var destination_store = try session_store.Store.initFromHome(alloc, fixture.home, destination);
    defer destination_store.deinit(alloc);
    var parent = try destination_store.resumeForWrite(alloc, "parent");
    parent.deinit(alloc);

    const snapshots: Store = .{ .sessions = &destination_store, .parent_id = "parent" };
    const saved = try snapshots.capture(alloc, "source", "reviewer", "saved instructions", null);
    defer freeSummary(alloc, saved);
    var bundle = try snapshots.load(alloc, saved.snapshot_id);
    defer bundle.deinit(alloc);
    try std.testing.expectEqualStrings(fixture.workspace, bundle.manifest.source_workspace);
    try std.testing.expectEqualStrings(fixture.workspace, bundle.state.workspace_root);
    var unchanged_source = try destination_store.loadReadOnly(alloc, "source");
    defer unchanged_source.deinit(alloc);
    try std.testing.expectEqualStrings(fixture.workspace, unchanged_source.workspace_root);

    const resources: @import("resource_store.zig").Store = .{ .sessions = &destination_store };
    const published = try resources.publish(alloc, &bundle, "workspace-provenance", "v1", null);
    defer @import("resource_store.zig").freeSummary(alloc, published);
    try std.testing.expectEqualStrings(fixture.workspace, published.source_workspace);
    var version = try resources.load(alloc, "workspace-provenance", "v1");
    defer version.deinit(alloc);
    const instance = try version.materialize(alloc, &destination_store, "parent");
    defer alloc.free(instance);
    var materialized = try destination_store.loadReadOnly(alloc, instance);
    defer materialized.deinit(alloc);
    try std.testing.expectEqualStrings(destination, materialized.workspace_root);
    try std.testing.expectEqualStrings(fixture.workspace, version.manifest.source_workspace);
}

test "subagent owned context snapshot resource and comment IDs preserve leading URL-safe symbols" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const cases = [_]struct { child: []const u8, snapshot: []const u8, comment: []const u8 }{
        .{ .child = "_child", .snapshot = "_snapshot", .comment = "_comment" },
        .{ .child = "-child", .snapshot = "-snapshot", .comment = "-comment" },
    };
    for (cases) |scenario| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var fixture = try TestFixture.init(alloc, &tmp);
        defer fixture.deinit(alloc);
        var source = try startTestSession(alloc, &fixture.sessions, scenario.child, true);
        try appendTestTurn(alloc, &source, "saved opaque child context", 3);
        source.deinit(alloc);
        const snapshots: Store = .{ .sessions = &fixture.sessions, .parent_id = "parent" };
        const saved = try snapshots.capture(alloc, scenario.child, "reviewer", null, null);
        defer freeSummary(alloc, saved);

        // Pin a legal opaque snapshot identity deterministically at the
        // persistence boundary rather than depending on random first bytes.
        var original = try snapshots.load(alloc, saved.snapshot_id);
        defer original.deinit(alloc);
        var manifest = original.manifest;
        manifest.snapshot_id = scenario.snapshot;
        try writeManifest(alloc, &original.dir, manifest);
        var snapshot_root = try snapshots.openRoot(false);
        defer snapshot_root.close();
        try snapshot_root.dir.rename(saved.snapshot_id, snapshot_root.dir, scenario.snapshot, io.getIo());

        var bundle = try snapshots.load(alloc, scenario.snapshot);
        defer bundle.deinit(alloc);
        try std.testing.expectEqualStrings(scenario.child, bundle.manifest.child_id);
        var page = try snapshots.list(alloc, scenario.child, 1, null);
        defer page.deinit();
        try std.testing.expectEqual(@as(usize, 1), page.value.items.len);
        try std.testing.expectEqualStrings(scenario.snapshot, page.value.items[0].snapshot_id);
        var after_snapshot = try snapshots.list(alloc, null, 1, scenario.snapshot);
        defer after_snapshot.deinit();
        try std.testing.expectEqual(@as(usize, 0), after_snapshot.value.items.len);

        const resources: @import("resource_store.zig").Store = .{ .sessions = &fixture.sessions };
        try std.testing.expectError(error.InvalidAsset, resources.publish(alloc, &bundle, "_asset", "v1", null));
        try std.testing.expectError(error.InvalidVersion, resources.publish(alloc, &bundle, "reviewer", "-version", null));
        const published = try resources.publish(alloc, &bundle, "reviewer", "v1", null);
        defer @import("resource_store.zig").freeSummary(alloc, published);
        var version = try resources.load(alloc, "reviewer", "v1");
        defer version.deinit(alloc);
        try std.testing.expectEqualStrings(scenario.snapshot, version.manifest.snapshot_id);
        const instance = try version.materialize(alloc, &fixture.sessions, "parent");
        defer alloc.free(instance);

        const note = try resources.addComment(alloc, "reviewer", "v1", "saved metadata");
        defer @import("resource_store.zig").freeComment(alloc, note);
        var forced_note = note;
        forced_note.comment_id = scenario.comment;
        const encoded = try std.json.Stringify.valueAlloc(alloc, .{ .schema_version = @as(u8, 1), .items = &.{forced_note} }, .{});
        defer alloc.free(encoded);
        const library_path = try @import("../shared/profile_paths.zig").subagentResourcesDir(alloc, fixture.home);
        defer alloc.free(library_path);
        var library = io.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io.getIo(), library_path, .{ .iterate = true, .follow_symlinks = false }) };
        defer library.close();
        var comments = try openDirectory(&library, ".comments", false);
        defer comments.close();
        var asset_comments = try openDirectory(&comments, "reviewer", false);
        defer asset_comments.close();
        try io.durableReplaceVerified(alloc, &asset_comments, "v1.json", encoded);
        var notes = try resources.listComments(alloc, "reviewer", "v1", null, 1);
        defer notes.deinit();
        try std.testing.expectEqualStrings(scenario.comment, notes.value.items[0].comment_id);
        const followup = try resources.addComment(alloc, "reviewer", "v1", "later metadata");
        defer @import("resource_store.zig").freeComment(alloc, followup);
        var after_comment = try resources.listComments(alloc, "reviewer", "v1", scenario.comment, 1);
        defer after_comment.deinit();
        try std.testing.expectEqual(@as(usize, 1), after_comment.value.items.len);
        try std.testing.expectEqualStrings(followup.comment_id, after_comment.value.items[0].comment_id);
    }
}
