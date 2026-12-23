//! Permission adapter for workspace checkpoint I/O, not an authorization flag.
//!
//! The checkpoint engine must call require_read BEFORE listing a directory,
//! reading metadata/link text/file bytes (including Git redirect metadata), and
//! reading a target blob on behalf of a workspace path. It must preflight ALL
//! affected mutations with require_mutation before the first workspace write.
//! Include root/directory modes, removals, replacements and staging paths.
//! Preparation is not authority: repeat against current rules at restore time.
//!
//! Borrow the current engine and saved state under their owner's authority lock
//! for every check: either hold those locks for the whole operation, or supply
//! a `guard` that takes them around each individual check (long captures).
//! No confirmation boolean or cached allow is accepted.
//! Unresolved asks are refused. A host can use the established permission system
//! to obtain grants, then retry with fresh policy; RESTORE text is not a grant.
const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const permissions = @import("../permissions/permissions.zig");
const saved = @import("../permissions/session_permission_state.zig");

pub const Policy = struct {
    engine: *const permissions.PermissionEngine,
    session: *const saved.State,
    workspace_root: []const u8,
    /// Optional per-check lock owner. When set, every path check runs between
    /// `enter` and `leave`, which take and release the owners' authority locks.
    guard: ?*const Guard = null,

    pub const Guard = struct {
        ctx: *anyopaque,
        enter: *const fn (ctx: *anyopaque) void,
        leave: *const fn (ctx: *anyopaque) void,
    };

    /// Relative no-follow entry path; "." denotes the workspace root.
    pub fn require_read(self: Policy, alloc: std.mem.Allocator, relative: []const u8) !void {
        const path = try self.absolute(alloc, relative);
        defer mem_utils.free(alloc, path);
        try self.require_path(alloc, path, false);
    }

    /// A canonical user-selected path may be outside the workspace. It still
    /// obeys configured and saved-session read rules before the host opens it.
    pub fn require_read_path(self: Policy, alloc: std.mem.Allocator, path: []const u8) !void {
        if (!std.fs.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null) return error.InvalidCheckpointPolicyPath;
        try self.require_path(alloc, path, false);
    }

    /// Checks both the entry and ancestor directories affected by creating,
    /// removing or replacing it. This deliberately errs on the side of refusal
    /// for mode-only changes: checkpoint restore is not a normal edit_file call.
    pub fn require_mutation(self: Policy, alloc: std.mem.Allocator, relative: []const u8) !void {
        const path = try self.absolute(alloc, relative);
        defer mem_utils.free(alloc, path);
        var current: []const u8 = path;
        while (true) {
            try self.require_path(alloc, current, true);
            if (std.mem.eql(u8, current, self.workspace_root)) break;
            current = std.fs.path.dirname(current) orelse return error.InvalidCheckpointPolicyPath;
        }
    }

    fn absolute(self: Policy, alloc: std.mem.Allocator, relative: []const u8) ![]u8 {
        if (!std.fs.path.isAbsolute(self.workspace_root) or std.mem.findScalar(u8, self.workspace_root, 0) != null) return error.InvalidCheckpointPolicyPath;
        if (!std.mem.eql(u8, self.workspace_root, "/")) {
            var root_parts = std.mem.splitScalar(u8, self.workspace_root[1..], '/');
            while (root_parts.next()) |part| {
                if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidCheckpointPolicyPath;
            }
        }
        if (std.mem.eql(u8, relative, ".")) return mem_utils.dupe(alloc, self.workspace_root);
        if (relative.len == 0 or std.fs.path.isAbsolute(relative) or std.mem.findScalar(u8, relative, 0) != null) return error.InvalidCheckpointPolicyPath;
        var components = std.mem.splitScalar(u8, relative, '/');
        while (components.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidCheckpointPolicyPath;
        }
        // Never realpath a leaf: checkpoints operate on the symlink itself.
        return std.fs.path.join(alloc, &.{ self.workspace_root, relative });
    }

    fn require_path(self: Policy, alloc: std.mem.Allocator, path: []const u8, mutation: bool) !void {
        if (self.guard) |guard| guard.enter(guard.ctx);
        defer if (self.guard) |guard| guard.leave(guard.ctx);
        // Full access retains its established meaning: policy is disabled.
        if (self.engine.mode == .full_access) return;
        if (try saved.checkpointPathDenied(self.session.*, path, mutation)) return error.CheckpointPermissionDenied;
        // Both aliases are evaluated so changing the mechanism from an edit to
        // a staged replacement cannot evade a configured tool-specific deny.
        const tools: []const []const u8 = if (mutation) &.{ "write_file", "edit_file" } else &.{"read_file"};
        var unresolved = false;
        for (tools) |tool| {
            const rule = try self.engine.configuredRuleDecision(alloc, self.workspace_root, tool, path, .path_existing);
            if (rule == .deny) return error.CheckpointPermissionDenied;
            if (rule == .allow) continue;
            if (permissions.sessionGrantAllowed(self.engine.grants.items, tool, path)) continue;
            // Ordinary in-workspace reads are already permitted by the system.
            // Automatic checkpoints do not invoke auto security review to grant
            // writes, and an explicit read ask remains unresolved in auto mode.
            if (rule == .ask or mutation) unresolved = true;
        }
        if (unresolved) return error.CheckpointPermissionRequired;
    }
};

test "checkpoint policy capture respects configured read denies and unresolved asks" {
    const a = std.testing.allocator;
    var engine: permissions.PermissionEngine = .{};
    var state: saved.State = .{};
    const policy: Policy = .{ .engine = &engine, .session = &state, .workspace_root = "/workspace" };
    var rules = [_]@import("../shared/types.zig").PermissionRule{
        .{ .permission = @constCast("read"), .pattern = @constCast("private/**"), .action = .deny },
    };
    engine.rules = .{ .rules = &rules };
    try policy.require_read(a, "public.txt");
    try std.testing.expectError(error.CheckpointPermissionDenied, policy.require_read(a, "private/key"));
    rules[0].action = .ask;
    for ([_]permissions.PermissionMode{ .ask, .auto }) |mode| {
        engine.mode = mode;
        try std.testing.expectError(error.CheckpointPermissionRequired, policy.require_read(a, "private/key"));
    }
    try engine.allow(a, "read", "/workspace/private/**");
    defer {
        engine.clear(a);
        engine.grants.deinit(a);
    }
    try policy.require_read(a, "private/key");
    rules[0].action = .deny;
    try std.testing.expectError(error.CheckpointPermissionDenied, policy.require_read(a, "private/key"));
}

test "checkpoint policy restore checks current rules aliases and mutation parents" {
    const a = std.testing.allocator;
    var engine: permissions.PermissionEngine = .{};
    defer {
        engine.clear(a);
        engine.grants.deinit(a);
    }
    var state: saved.State = .{};
    const policy: Policy = .{ .engine = &engine, .session = &state, .workspace_root = "/workspace" };
    try std.testing.expectError(error.CheckpointPermissionRequired, policy.require_mutation(a, "src/file"));
    try engine.allow(a, "edit", "/workspace/**");
    try policy.require_mutation(a, "src/file");
    var rules = [_]@import("../shared/types.zig").PermissionRule{
        .{ .permission = @constCast("edit_file"), .pattern = @constCast("src"), .action = .deny },
    };
    engine.rules = .{ .rules = &rules };
    try std.testing.expectError(error.CheckpointPermissionDenied, policy.require_mutation(a, "src/file"));
    rules[0].permission = @constCast("write_file");
    rules[0].pattern = @constCast("src/file");
    try std.testing.expectError(error.CheckpointPermissionDenied, policy.require_mutation(a, "src/file"));
    engine.mode = .full_access;
    try policy.require_mutation(a, "src/file");
}

test "checkpoint policy saved filesystem denies veto capture and restore despite grants" {
    const a = std.testing.allocator;
    var engine: permissions.PermissionEngine = .{};
    defer engine.deinit(a);
    try engine.allow(a, "*", "/workspace/**");
    var state: saved.State = .{};
    defer state.deinit(a);
    var canonical: std.Io.Writer.Allocating = .init(a);
    defer canonical.deinit();
    for ([_][]const u8{ "reirin-permission-state-v1", "read_file", "{\"path\":\"secret\",\"line_count\":1}", "target", "/workspace/secret" }) |field| try saved.writeIdentityField(&canonical.writer, field);
    try state.rules.append(a, .{
        .id = .{ .value = 1 },
        .generation = 1,
        .key = try saved.RuleKey.init(.structured_tool, try a.dupe(u8, canonical.written())),
        .display_identity = try a.dupe(u8, "read secret"),
        .decision = .deny,
    });
    const policy: Policy = .{ .engine = &engine, .session = &state, .workspace_root = "/workspace" };
    try std.testing.expectError(error.CheckpointPermissionDenied, policy.require_read(a, "secret"));
    try policy.require_read(a, "secret-other");
    canonical.clearRetainingCapacity();
    for ([_][]const u8{ "reirin-permission-state-file-v1", "write_file", "argument hash", "/workspace/secret", "write", "preimage-absent", "after hash" }) |field| try saved.writeIdentityField(&canonical.writer, field);
    try state.rules.append(a, .{
        .id = .{ .value = 2 },
        .generation = 2,
        .key = try saved.RuleKey.init(.file_mutation, try a.dupe(u8, canonical.written())),
        .display_identity = try a.dupe(u8, "write secret"),
        .decision = .deny,
    });
    try std.testing.expectError(error.CheckpointPermissionDenied, policy.require_mutation(a, "secret"));
    try policy.require_mutation(a, "secret-other");
    state.rules.items[1].decision = .allow;
    engine.clear(a);
    // An exact allow for a different action is not a blanket restore grant.
    try std.testing.expectError(error.CheckpointPermissionRequired, policy.require_mutation(a, "secret"));
}

test "checkpoint policy saved deny projection covers search scopes and fails closed on unknown encodings" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "glob_files", "grep_files" }) |tool| {
        var encoded: std.Io.Writer.Allocating = .init(a);
        defer encoded.deinit();
        for ([_][]const u8{ "reirin-permission-state-v1", tool, "{}", "target", "/workspace/private" }) |field| try saved.writeIdentityField(&encoded.writer, field);
        var rules = [_]saved.Rule{.{
            .id = .{ .value = 1 },
            .generation = 1,
            .key = try saved.RuleKey.init(.structured_tool, encoded.written()),
            .display_identity = @constCast("search private"),
            .decision = .deny,
        }};
        const state: saved.State = .{ .rules = .{ .items = &rules, .capacity = 1 } };
        try std.testing.expect(try saved.checkpointPathDenied(state, "/workspace/private/key", false));
        try std.testing.expect(!try saved.checkpointPathDenied(state, "/workspace/private-other/key", false));
        try std.testing.expect(!try saved.checkpointPathDenied(state, "/workspace/private/key", true));
        rules[0].key = try saved.RuleKey.init(.structured_tool, "unknown encoding");
        try std.testing.expectError(error.InvalidPermissionIdentity, saved.checkpointPathDenied(state, "/workspace/private/key", false));
        rules[0].decision = .allow;
        try std.testing.expect(!try saved.checkpointPathDenied(state, "/workspace/private/key", false));
        rules[0].decision = .deny;
        rules[0].key.kind = .command;
        try std.testing.expect(!try saved.checkpointPathDenied(state, "/workspace/private/key", false));
    }
}

test "checkpoint policy rejects escaping paths before permission evaluation" {
    var engine: permissions.PermissionEngine = .{ .mode = .full_access };
    var state: saved.State = .{};
    const policy: Policy = .{ .engine = &engine, .session = &state, .workspace_root = "/workspace" };
    for ([_][]const u8{ "../secret", "x/../secret", "/secret", "", "x//y", "x/./y", "x\x00y" }) |path| {
        try std.testing.expectError(error.InvalidCheckpointPolicyPath, policy.require_read(std.testing.allocator, path));
    }
}
