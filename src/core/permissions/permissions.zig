const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const command_environment = @import("../execution/command_environment.zig");

const io_mod = @import("../shared/io.zig");
const pathing = @import("../workspace/pathing.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const text_utils = @import("../shared/text_utils.zig");
const file_mutation_contract = @import("../tooling/file_mutation_contract.zig");
const look_contracts = @import("../agent/runtime/look_contracts.zig");
const tool_args = @import("../tooling/tool_args.zig");
const computer_machines = @import("../computer/machines.zig");
const output_contracts = @import("../output/output_contracts.zig");
const types = @import("../shared/types.zig");
const i18n = @import("../i18n/i18n.zig");
const localized_text = @import("../i18n/localized_text.zig");

test {
    _ = @import("../workspace/checkpoint_policy.zig");
    _ = @import("../workspace/workspace_coordination.zig");
}

pub const PermissionMode = types.PermissionMode;
pub const ToolPermissionDecision = types.ToolPermissionDecision;

pub const PermissionCallTarget = struct {
    role: []const u8,
    path: []u8,
};

pub const PermissionCallTargets = struct {
    items: []PermissionCallTarget,

    pub fn deinit(self: *PermissionCallTargets, alloc: std.mem.Allocator) void {
        for (self.items) |target| mem_utils.free(alloc, target.path);
        mem_utils.free(alloc, self.items);
        self.* = .{ .items = &.{} };
    }
};

const ResolvedPermissionCallTarget = struct {
    role: []const u8,
    path: []const u8,
};

pub const PermissionEngine = struct {
    mode: types.PermissionMode = .ask,
    grants: std.ArrayList(types.PermissionGrant) = .empty,
    rules: types.PermissionRuleSet = .{},

    pub fn deinit(self: *PermissionEngine, alloc: std.mem.Allocator) void {
        clearAllowedTools(alloc, &self.grants);
        self.grants.deinit(alloc);
        self.rules.deinit(alloc);
    }

    pub fn clear(self: *PermissionEngine, alloc: std.mem.Allocator) void {
        clearAllowedTools(alloc, &self.grants);
    }

    pub fn allow(self: *PermissionEngine, alloc: std.mem.Allocator, tool_name: []const u8, target_path: []const u8) !void {
        try allowToolForSession(alloc, &self.grants, tool_name, target_path);
    }

    pub fn replaceRules(self: *PermissionEngine, alloc: std.mem.Allocator, next_rules: types.PermissionRuleSet) void {
        self.rules.deinit(alloc);
        self.rules = next_rules;
    }

    pub fn configuredRuleDecision(self: PermissionEngine, alloc: std.mem.Allocator, workspace_root: []const u8, tool_name: []const u8, target_path: []const u8, target_kind: PermissionTargetKind) !RuleDecision {
        return ruleDecisionFor(alloc, self.rules, workspace_root, tool_name, target_path, target_kind);
    }

    pub fn semanticPermissionsNoticeBody(self: PermissionEngine, alloc: std.mem.Allocator, workspace_root: []const u8) !localized_text.LocalizedText {
        return (output_contracts.PermissionsSnapshot{
            .workspace_root = workspace_root,
            .mode = self.mode,
            .grants = self.grants.items,
            .rules = self.rules,
        }).semanticInteractiveBody(alloc);
    }
};

pub const RuleDecision = types.RuleDecision;

pub const PermissionTargetKind = enum {
    none,
    path_existing,
    path_optional_existing,
    path_create_parent,
    path_existing_parent,
    command_cwd,
    url,
    desktop,
};

pub const web_search_permission = "web_search";
pub const web_fetch_permission = "web_fetch";

pub fn desktopPermissionNameForAction(action: []const u8) []const u8 {
    for ([_][]const u8{ "observe", "windows", "cursor", "view", "machines", "use" }) |observation| {
        if (std.mem.eql(u8, action, observation)) return "desktop(observe)";
    }
    return "desktop(input)";
}

/// Caller owns the returned policy identity. `app` is already the authenticated
/// `<machine>/<app>` target resolved by the runtime, never model arguments.
/// Keep the app suffix opaque; window titles are evidence, not grant patterns.
pub fn desktopPermissionTarget(alloc: std.mem.Allocator, app: []const u8) ![]u8 {
    const separator = std.mem.indexOfScalar(u8, app, '/') orelse return error.InvalidDesktopPermissionTarget;
    if (!computer_machines.validName(app[0..separator]) or separator + 1 == app.len) return error.InvalidDesktopPermissionTarget;
    return mem_utils.dupe(alloc, app);
}

/// Caller owns both targets. Only the exact machine-qualified app target
/// participates in rule and session-grant matching; the title is evidence.
pub fn desktopPermissionTargets(alloc: std.mem.Allocator, app: []const u8, window_title: []const u8) !PermissionCallTargets {
    const target = try desktopPermissionTarget(alloc, app);
    errdefer mem_utils.free(alloc, target);
    const title = try mem_utils.dupe(alloc, window_title);
    errdefer mem_utils.free(alloc, title);
    const items = try alloc.alloc(PermissionCallTarget, 2);
    items[0] = .{ .role = "app", .path = target };
    items[1] = .{ .role = "window_title", .path = title };
    return .{ .items = items };
}

pub fn yoloWarningText(locale: i18n.Locale) []const u8 {
    return i18n.permissions.text(locale, .full_access_warning);
}

pub fn isWebSearchToolName(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, web_search_permission);
}

pub fn isWebFetchToolName(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, web_fetch_permission);
}

pub fn permissionModeLabel(mode: PermissionMode) []const u8 {
    return mode.id();
}

/// Human-readable name; permissionModeLabel retains the persisted and wire value.
pub fn permissionModeDisplayLabel(mode: PermissionMode, locale: i18n.Locale) []const u8 {
    return switch (mode) {
        .ask => i18n.permissions.text(locale, .mode_ask),
        .auto => i18n.permissions.text(locale, .mode_auto),
        .full_access => i18n.permissions.text(locale, .mode_full_access),
    };
}

pub fn permissionDecisionFromIndex(index: u8) ToolPermissionDecision {
    return switch (index) {
        0 => .once,
        1 => .always,
        else => .deny,
    };
}

pub fn clearAllowedTools(alloc: std.mem.Allocator, grants: *std.ArrayList(types.PermissionGrant)) void {
    for (grants.items) |grant| {
        mem_utils.free(alloc, grant.tool_name);
        mem_utils.free(alloc, grant.target_path);
    }
    grants.clearRetainingCapacity();
}

pub fn isToolAllowed(grants: []const types.PermissionGrant, tool_name: []const u8, target_path: []const u8) bool {
    for (grants) |entry| {
        if (std.mem.eql(u8, entry.tool_name, tool_name) and std.mem.eql(u8, entry.target_path, target_path)) {
            return true;
        }
    }
    return false;
}

pub fn allowToolForSession(
    alloc: std.mem.Allocator,
    grants: *std.ArrayList(types.PermissionGrant),
    permission_name: []const u8,
    pattern: []const u8,
) !void {
    if (isToolAllowed(grants.items, permission_name, pattern)) return;
    try appendOwnedGrant(alloc, grants, permission_name, pattern);
}

pub fn permissionTargetForCall(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    call: types.ToolCall,
    target_kind: PermissionTargetKind,
) ![]const u8 {
    if (target_kind == .desktop) return error.DesktopActionTargetRequired;
    if (isFilesystemMutationTool(call.name)) {
        return error.TypedFileMutationTargetRequired;
    }

    if (std.mem.eql(u8, call.name, "install_skill")) {
        const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
        const source = try tool_args.requiredStringArg(args, "source");
        if (tool_args.optionalStringArg(args, "skill")) |skill| {
            return std.fmt.allocPrint(arena, "{s}#{s}", .{ source, skill });
        }
        return mem_utils.dupe(arena, source);
    }

    if (std.mem.eql(u8, call.name, "skill")) {
        if (call.resolved_skill) |prepared| return mem_utils.dupe(arena, prepared.skill.name);
        const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
        return mem_utils.dupe(arena, try tool_args.requiredStringArg(args, "name"));
    }

    if (isWebSearchToolName(call.name)) {
        return mem_utils.dupe(arena, web_search_permission);
    }

    if (isWebFetchToolName(call.name)) {
        const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
        return webFetchDomainTargetForUrl(arena, try tool_args.requiredStringArg(args, "url"));
    }

    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);

    return switch (target_kind) {
        .command_cwd => blk: {
            const command = try tool_args.requiredStringArg(args, "command");
            const cwd = try resolveCommandCwdFromArgs(arena, workspace_root, args);
            break :blk std.fmt.allocPrint(arena, "{s}::{s}", .{ cwd, command });
        },
        .url => mem_utils.dupe(arena, try tool_args.requiredStringArg(args, "url")),
        .desktop => error.DesktopActionTargetRequired,
        .path_optional_existing => blk: {
            const path_arg = tool_args.optionalStringArg(args, "path") orelse ".";
            break :blk if (path_arg.len == 0 or std.mem.eql(u8, path_arg, "."))
                mem_utils.dupe(arena, workspace_root)
            else
                try resolveFileToolPath(arena, workspace_root, call.name, path_arg, .existing);
        },
        .path_create_parent => blk: {
            const path_arg = try tool_args.requiredStringArg(args, "path");
            const target_path = try resolveFileToolPath(arena, workspace_root, call.name, path_arg, .create);
            break :blk std.fs.path.dirname(target_path) orelse target_path;
        },
        .path_existing_parent => blk: {
            const path_arg = try tool_args.requiredStringArg(args, "path");
            const target_path = try resolveFileToolPath(arena, workspace_root, call.name, path_arg, .existing);
            break :blk std.fs.path.dirname(target_path) orelse target_path;
        },
        .path_existing => blk: {
            // Query mode is an outer retrieval request, not a path alias or
            // permission to read descendants. Inner file calls are admitted
            // independently with their own exact arguments and targets.
            if (std.mem.eql(u8, call.name, "read_file") and args.contains("query")) {
                if (args.count() != 1) return error.InvalidToolArguments;
                const query = try tool_args.requiredStringArg(args, "query");
                if (std.mem.trim(u8, query, " \t\r\n").len == 0 or query.len > 16 * 1024 or !std.unicode.utf8ValidateSlice(query)) return error.InvalidToolArguments;
                break :blk mem_utils.dupe(arena, workspace_root);
            }
            const path_arg = try tool_args.requiredStringArg(args, "path");
            break :blk try resolveFileToolPath(arena, workspace_root, call.name, path_arg, .existing);
        },
        .none => try mem_utils.dupe(arena, call.name),
    };
}

pub fn resolveCommandCwdForCallInScope(
    alloc: std.mem.Allocator,
    scope: workspace_access.AccessScope,
    call: types.ToolCall,
) ![]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    const args = try tool_args.parseToolArgsObject(scratch, call.arguments_json);
    const cwd = try resolveCommandCwdFromArgsInScope(scratch, scope, args);
    return mem_utils.dupe(alloc, cwd);
}

fn resolveCommandCwdFromArgs(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    args: std.json.ObjectMap,
) ![]const u8 {
    const cwd_input = tool_args.nullablePlaceholderStringArg(args, "cwd") orelse ".";
    if (std.mem.eql(u8, cwd_input, ".")) return mem_utils.dupe(arena, workspace_root);
    return pathing.resolveWorkspaceOrExternalPath(arena, workspace_root, cwd_input);
}

fn resolveCommandCwdFromArgsInScope(
    arena: std.mem.Allocator,
    scope: workspace_access.AccessScope,
    args: std.json.ObjectMap,
) ![]const u8 {
    const cwd_input = tool_args.nullablePlaceholderStringArg(args, "cwd") orelse ".";
    if (std.mem.eql(u8, cwd_input, ".")) return mem_utils.dupe(arena, scope.primary_directory);
    return pathing.resolveWorkspaceOrExternalPath(arena, scope.primary_directory, cwd_input);
}

pub fn permissionTargetsForCall(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    call: types.ToolCall,
    target_kind: PermissionTargetKind,
) !PermissionCallTargets {
    if (target_kind == .desktop) return error.DesktopActionTargetRequired;
    if (isFilesystemMutationTool(call.name)) {
        return error.TypedFileMutationTargetRequired;
    }

    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    if (std.mem.eql(u8, call.name, "look")) {
        const request = look_contracts.parse_look_request(
            scratch,
            call.arguments_json,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidToolArguments,
        };
        defer request.deinit(scratch);
        if (request.paths()) |paths| {
            const targets = try scratch.alloc(ResolvedPermissionCallTarget, paths.len);
            for (paths, 0..) |path, index| {
                const resolved = try pathing.resolveWorkspaceOrExternalPath(
                    scratch,
                    workspace_root,
                    path,
                );
                for (targets[0..index]) |previous| {
                    if (std.mem.eql(u8, previous.path, resolved)) {
                        return error.InvalidToolArguments;
                    }
                }
                targets[index] = .{ .role = "image", .path = resolved };
            }
            return ownedPermissionCallTargets(alloc, targets);
        }
    }

    const target = try permissionTargetForCall(scratch, workspace_root, call, target_kind);
    return ownedPermissionCallTargets(alloc, &.{.{ .role = "target", .path = target }});
}

pub fn permissionTargetsForCallInScope(
    alloc: std.mem.Allocator,
    scope: workspace_access.AccessScope,
    call: types.ToolCall,
    target_kind: PermissionTargetKind,
) !PermissionCallTargets {
    if (target_kind != .command_cwd) {
        return permissionTargetsForCall(alloc, scope.primary_directory, call, target_kind);
    }
    const target = try permissionTargetForCallInScope(alloc, scope, call, target_kind);
    defer mem_utils.free(alloc, @constCast(target));
    return ownedPermissionCallTargets(alloc, &.{.{ .role = "target", .path = target }});
}

pub fn permissionTargetForCallInScope(
    arena: std.mem.Allocator,
    scope: workspace_access.AccessScope,
    call: types.ToolCall,
    target_kind: PermissionTargetKind,
) ![]const u8 {
    if (target_kind != .command_cwd) {
        return permissionTargetForCall(arena, scope.primary_directory, call, target_kind);
    }
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const command = try tool_args.requiredStringArg(args, "command");
    const cwd = try resolveCommandCwdFromArgsInScope(arena, scope, args);
    return std.fmt.allocPrint(arena, "{s}::{s}", .{ cwd, command });
}

/// Resolves the canonical requested path without requiring it to exist.
/// Callers must first establish that the tool's ordinary target contract is
/// an existing `path` argument.
pub fn missingPathTargetForCallInScope(
    arena: std.mem.Allocator,
    scope: workspace_access.AccessScope,
    call: types.ToolCall,
) ![]const u8 {
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const path_arg = try tool_args.requiredStringArg(args, "path");
    return resolveFileToolPath(
        arena,
        scope.primary_directory,
        call.name,
        path_arg,
        .create,
    );
}

/// Returns a normalized scope-checked identity for an existing-path request
/// whose filesystem lookup failed before the tool could report that failure.
/// This does not establish that the path exists or authorize execution.
pub fn unresolvedPathTargetForCallInScope(
    arena: std.mem.Allocator,
    scope: workspace_access.AccessScope,
    call: types.ToolCall,
) ![]const u8 {
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const raw = std.mem.trim(
        u8,
        try tool_args.requiredStringArg(args, "path"),
        " \t\r\n",
    );
    if (raw.len == 0 or raw.len > std.fs.max_path_bytes or
        !std.unicode.utf8ValidateSlice(raw) or
        std.mem.findScalar(u8, raw, 0) != null or
        std.mem.startsWith(u8, raw, "~"))
    {
        return error.InvalidPath;
    }
    const resolved = if (std.fs.path.isAbsolute(raw))
        try std.fs.path.resolve(arena, &.{raw})
    else
        try std.fs.path.resolve(arena, &.{ scope.primary_directory, raw });
    if (!scope.contains(resolved)) return error.PathOutsideWorkspace;
    return resolved;
}

const FileTargetEvaluationError = error{
    OutOfMemory,
    Canceled,
    Unexpected,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
};

const FileTargetResolverError = @typeInfo(@typeInfo(@TypeOf(pathing.resolveFileMutationTargetBounded)).@"fn".return_type.?).error_union.error_set;

const FileTargetDraft = struct {
    kind: file_mutation_contract.PermissionTargetKind,
    disposition: file_mutation_contract.FileTargetDisposition,
    path_end: usize,
    expected_identity: ?file_mutation_contract.FileIdentity,
    rule: types.RuleDecision = .none,
    session_grant_allowed: bool = false,
};

const FileTargetWalk = struct {
    anchor_identity: file_mutation_contract.FileIdentity,
    target_identity: ?file_mutation_contract.FileIdentity,
};

const FileTargetWalkResult = union(enum) {
    failure: file_mutation_contract.FileTargetResolutionFailure,
    ok: FileTargetWalk,
};

const FileTargetPolicyDecision = union(enum) {
    denied_target_index: usize,
    prompt_required: bool,
};

pub fn prepareFileMutationTargets(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    input: file_mutation_contract.FileMutationInput,
) FileTargetEvaluationError!file_mutation_contract.FileTargetPreparationResult {
    const mode: types.ResolveMode = switch (input) {
        .write => .create,
        .edit => .existing,
    };

    var primary_path_scratch: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary_path_scratch: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var bounded_component_scratch: [file_mutation_contract.max_file_target_components]pathing.BoundedFileTargetComponent = undefined;
    const bounded = pathing.resolveFileMutationTargetBounded(
        workspace_root,
        input.path(),
        mode,
        &primary_path_scratch,
        &secondary_path_scratch,
        &bounded_component_scratch,
    ) catch |err| {
        const failure = normalizeFileTargetResolverError(err) catch |operational| return operational;
        return .{ .target_resolution_failure = failure };
    };

    if (!boundedResolutionValid(bounded)) {
        return .{ .target_resolution_failure = .invalid_path };
    }

    const component_count = bounded.relative_components.len;
    const traversal_count = component_count - 1;
    const worst_case_item_count = @max(component_count, 2);
    const proof_charge = file_mutation_contract.proofCharge(
        bounded.canonical_target_path.len,
        component_count,
        traversal_count,
        worst_case_item_count,
    ) orelse return .{ .target_resolution_failure = .policy_proof_too_large };
    if (proof_charge > file_mutation_contract.max_file_target_proof_bytes) {
        return .{ .target_resolution_failure = .policy_proof_too_large };
    }

    var traversal_scratch: [file_mutation_contract.max_file_target_components]file_mutation_contract.TraversalDirectory = undefined;
    const traversal = traversal_scratch[0..traversal_count];
    const walk = switch (try walkFileTargetDirectories(bounded, mode, traversal)) {
        .failure => |failure| return .{ .target_resolution_failure = failure },
        .ok => |value| value,
    };

    var draft_scratch: [file_mutation_contract.max_file_target_components + 1]FileTargetDraft = undefined;
    const item_count = assembleFileTargetDrafts(bounded, walk, traversal, &draft_scratch);
    const drafts = draft_scratch[0..item_count];

    return .{ .prepared = try ownedResolvedFileTargets(
        alloc,
        bounded,
        walk.anchor_identity,
        traversal,
        drafts,
    ) };
}

pub fn evaluatePreparedFileMutationTargetsInScope(
    alloc: std.mem.Allocator,
    access_scope: workspace_access.AccessScope,
    kind: file_mutation_contract.Kind,
    prepared: *file_mutation_contract.ResolvedFileMutationTargets,
    _: types.PermissionMode,
    rules: types.PermissionRuleSet,
    session_grants: []const types.PermissionGrant,
    local_grants: []const types.PermissionGrant,
) FileTargetEvaluationError!file_mutation_contract.FileTargetPolicyResult {
    const workspace_root = access_scope.primary_directory;
    var resolved = prepared.*;
    prepared.relinquish();
    defer resolved.deinit(alloc);
    if (!resolved.proofValid()) {
        return .{ .target_resolution_failure = .invalid_path };
    }

    var draft_scratch: [file_mutation_contract.max_file_target_components + 1]FileTargetDraft = undefined;
    const drafts = draft_scratch[0..resolved.items.len];
    for (resolved.items, drafts) |item, *draft| {
        draft.* = .{
            .kind = item.kind,
            .disposition = item.disposition,
            .path_end = item.path_end,
            .expected_identity = item.expected_identity,
        };
    }

    const tool_name = switch (kind) {
        .write => "write_file",
        .edit => "edit_file",
    };
    const prompt_required = switch (decideFileTargetPolicy(
        resolved.canonical_target_path,
        workspace_root,
        tool_name,
        rules,
        session_grants,
        local_grants,
        drafts,
    )) {
        .denied_target_index => |target_index| return .{ .policy_denied = .{ .target_index = target_index } },
        .prompt_required => |prompt| prompt,
    };

    const evaluated = try policyEvaluatedTargetsFromResolved(
        alloc,
        &resolved,
        drafts,
        prompt_required,
    );
    return .{ .evaluated = evaluated };
}

/// Consumes a structurally validated target proof and projects policy-neutral
/// execution targets for full-access admission.
pub fn authorizePreparedFileMutationTargets(
    alloc: std.mem.Allocator,
    prepared: *file_mutation_contract.ResolvedFileMutationTargets,
) error{OutOfMemory}!file_mutation_contract.FileTargetPolicyResult {
    var resolved = prepared.*;
    prepared.relinquish();
    defer resolved.deinit(alloc);
    if (!resolved.proofValid()) {
        return .{ .target_resolution_failure = .invalid_path };
    }

    var draft_scratch: [file_mutation_contract.max_file_target_components + 1]FileTargetDraft = undefined;
    const drafts = draft_scratch[0..resolved.items.len];
    for (resolved.items, drafts) |item, *draft| {
        draft.* = .{
            .kind = item.kind,
            .disposition = item.disposition,
            .path_end = item.path_end,
            .expected_identity = item.expected_identity,
            .rule = .allow,
        };
    }

    return .{ .evaluated = try policyEvaluatedTargetsFromResolved(
        alloc,
        &resolved,
        drafts,
        false,
    ) };
}

pub fn evaluateFileMutationTargets(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    input: file_mutation_contract.FileMutationInput,
    permission_mode: types.PermissionMode,
    rules: types.PermissionRuleSet,
    session_grants: []const types.PermissionGrant,
    local_grants: []const types.PermissionGrant,
) FileTargetEvaluationError!file_mutation_contract.FileTargetPolicyResult {
    var prepared = switch (try prepareFileMutationTargets(
        alloc,
        workspace_root,
        input,
    )) {
        .target_resolution_failure => |failure| return .{ .target_resolution_failure = failure },
        .prepared => |value| value,
    };
    return evaluatePreparedFileMutationTargetsInScope(
        alloc,
        workspace_access.AccessScope.primaryOnly(workspace_root),
        std.meta.activeTag(input),
        &prepared,
        permission_mode,
        rules,
        session_grants,
        local_grants,
    );
}

fn walkFileTargetDirectories(
    bounded: pathing.BoundedFileTargetResolution,
    mode: types.ResolveMode,
    traversal: []file_mutation_contract.TraversalDirectory,
) FileTargetEvaluationError!FileTargetWalkResult {
    const zio = io_mod.getIo();
    var current_dir = std.Io.Dir.openDirAbsolute(
        zio,
        bounded.canonical_target_path[0..bounded.anchor_path_end],
        .{ .follow_symlinks = false },
    ) catch |err| {
        const failure = normalizeDirOpenError(err) catch |operational| return operational;
        return .{ .failure = failure };
    };
    defer current_dir.close(zio);

    const anchor_stat = current_dir.statFile(zio, ".", .{ .follow_symlinks = false }) catch |err| {
        const failure = normalizeStatFileError(err) catch |operational| return operational;
        return .{ .failure = failure };
    };
    if (anchor_stat.kind != .directory) {
        return .{ .failure = .not_directory };
    }
    const anchor_identity = pathing.fileIdentity(
        try pathing.descriptorDevice(current_dir.handle),
        anchor_stat,
    );

    var missing_parent_seen = false;
    for (bounded.relative_components[0..traversal.len], 0..) |component, component_index| {
        const path_end = component.end;
        if (missing_parent_seen) {
            traversal[component_index] = .{
                .component_index = component_index,
                .path_end = path_end,
                .state = .{ .create = .{ .permission_target_index = undefined } },
            };
            continue;
        }

        const component_name = bounded.canonical_target_path[component.start..component.end];
        const next_dir = current_dir.openDir(zio, component_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                if (mode == .existing) {
                    return .{ .failure = .file_not_found };
                }
                missing_parent_seen = true;
                traversal[component_index] = .{
                    .component_index = component_index,
                    .path_end = path_end,
                    .state = .{ .create = .{ .permission_target_index = undefined } },
                };
                continue;
            },
            else => {
                const failure = normalizeDirOpenError(err) catch |operational| return operational;
                return .{ .failure = failure };
            },
        };

        const child_stat = next_dir.statFile(zio, ".", .{ .follow_symlinks = false }) catch |err| {
            next_dir.close(zio);
            const failure = normalizeStatFileError(err) catch |operational| return operational;
            return .{ .failure = failure };
        };
        if (child_stat.kind != .directory) {
            next_dir.close(zio);
            return .{ .failure = .not_directory };
        }
        const child_device = pathing.descriptorDevice(next_dir.handle) catch |err| {
            next_dir.close(zio);
            return err;
        };
        const child_identity = pathing.fileIdentity(child_device, child_stat);
        traversal[component_index] = .{
            .component_index = component_index,
            .path_end = path_end,
            .state = .{ .existing = child_identity },
        };

        current_dir.close(zio);
        current_dir = next_dir;
    }

    const target_component = bounded.relative_components[bounded.relative_components.len - 1];
    const target_name = bounded.canonical_target_path[target_component.start..target_component.end];
    var target_identity: ?file_mutation_contract.FileIdentity = null;
    if (!missing_parent_seen) {
        const target_stat = current_dir.statFile(zio, target_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => if (mode == .existing) {
                return .{ .failure = .file_not_found };
            } else null,
            else => {
                const failure = normalizeStatFileError(err) catch |operational| return operational;
                return .{ .failure = failure };
            },
        };
        if (target_stat) |stat| {
            target_identity = pathing.fileIdentity(
                try pathing.directoryEntryDevice(current_dir, target_name),
                stat,
            );
        }
    }

    return .{ .ok = .{
        .anchor_identity = anchor_identity,
        .target_identity = target_identity,
    } };
}

fn assembleFileTargetDrafts(
    bounded: pathing.BoundedFileTargetResolution,
    walk: FileTargetWalk,
    traversal: []file_mutation_contract.TraversalDirectory,
    drafts: []FileTargetDraft,
) usize {
    var item_count: usize = 0;
    drafts[item_count] = .{
        .kind = .target,
        .disposition = .target_entry,
        .path_end = bounded.canonical_target_path.len,
        .expected_identity = walk.target_identity,
    };
    item_count += 1;

    if (traversal.len == 0) {
        drafts[item_count] = .{
            .kind = .parent,
            .disposition = .existing_parent,
            .path_end = bounded.anchor_path_end,
            .expected_identity = walk.anchor_identity,
        };
    } else {
        const parent_index = traversal.len - 1;
        drafts[item_count] = switch (traversal[parent_index].state) {
            .existing => |identity| .{
                .kind = .parent,
                .disposition = .existing_parent,
                .path_end = traversal[parent_index].path_end,
                .expected_identity = identity,
            },
            .create => .{
                .kind = .parent,
                .disposition = .create_parent,
                .path_end = traversal[parent_index].path_end,
                .expected_identity = null,
            },
        };
        switch (traversal[parent_index].state) {
            .existing => {},
            .create => traversal[parent_index].state.create.permission_target_index = item_count,
        }
    }
    item_count += 1;

    var parent_index = if (traversal.len > 1) traversal.len - 1 else 0;
    while (parent_index > 0) {
        parent_index -= 1;
        switch (traversal[parent_index].state) {
            .existing => {},
            .create => {
                traversal[parent_index].state.create.permission_target_index = item_count;
                drafts[item_count] = .{
                    .kind = .parent,
                    .disposition = .create_parent,
                    .path_end = traversal[parent_index].path_end,
                    .expected_identity = null,
                };
                item_count += 1;
            },
        }
    }
    return item_count;
}

fn decideFileTargetPolicy(
    canonical_target_path: []const u8,
    workspace_root: []const u8,
    tool_name: []const u8,
    rules: types.PermissionRuleSet,
    session_grants: []const types.PermissionGrant,
    local_grants: []const types.PermissionGrant,
    drafts: []FileTargetDraft,
) FileTargetPolicyDecision {
    var first_denied_index: ?usize = null;
    for (drafts, 0..) |*draft, index| {
        const target_path = canonical_target_path[0..draft.path_end];
        draft.rule = fileTargetRuleDecision(rules, workspace_root, tool_name, target_path);
        draft.session_grant_allowed =
            sessionGrantAllowed(session_grants, tool_name, target_path) or
            sessionGrantAllowed(local_grants, tool_name, target_path);
        if (draft.rule == .deny and first_denied_index == null) {
            first_denied_index = index;
        }
    }
    if (first_denied_index) |target_index| {
        return .{ .denied_target_index = target_index };
    }

    var prompt_required = false;
    for (drafts) |draft| {
        if (draft.session_grant_allowed) continue;
        switch (draft.rule) {
            .allow => {},
            .ask => prompt_required = true,
            .none => prompt_required = true,
            .deny => unreachable,
        }
    }
    return .{ .prompt_required = prompt_required };
}

fn ownedResolvedFileTargets(
    alloc: std.mem.Allocator,
    bounded: pathing.BoundedFileTargetResolution,
    anchor_identity: file_mutation_contract.FileIdentity,
    traversal: []const file_mutation_contract.TraversalDirectory,
    drafts: []const FileTargetDraft,
) error{OutOfMemory}!file_mutation_contract.ResolvedFileMutationTargets {
    const canonical_target_path = try mem_utils.dupe(alloc, bounded.canonical_target_path);
    errdefer mem_utils.free(alloc, canonical_target_path);
    const relative_components = try alloc.alloc(file_mutation_contract.PathSpan, bounded.relative_components.len);
    errdefer mem_utils.free(alloc, relative_components);
    const traversal_directories = try alloc.alloc(file_mutation_contract.TraversalDirectory, traversal.len);
    errdefer mem_utils.free(alloc, traversal_directories);
    const items = try alloc.alloc(file_mutation_contract.ResolvedPermissionTarget, drafts.len);
    errdefer mem_utils.free(alloc, items);

    for (bounded.relative_components, relative_components) |source, *destination| {
        destination.* = .{ .start = source.start, .end = source.end };
    }
    @memcpy(traversal_directories, traversal);
    for (drafts, items) |draft, *item| {
        item.* = .{
            .kind = draft.kind,
            .disposition = draft.disposition,
            .path_end = draft.path_end,
            .expected_identity = draft.expected_identity,
        };
    }

    return .{
        .canonical_target_path = canonical_target_path,
        .anchor = .{
            .scope = if (bounded.anchor_is_external) .external else .workspace,
            .path_end = bounded.anchor_path_end,
            .identity = anchor_identity,
            .relative_components = relative_components,
        },
        .traversal_directories = traversal_directories,
        .items = items,
    };
}

fn policyEvaluatedTargetsFromResolved(
    alloc: std.mem.Allocator,
    resolved: *file_mutation_contract.ResolvedFileMutationTargets,
    drafts: []const FileTargetDraft,
    prompt_required: bool,
) error{OutOfMemory}!file_mutation_contract.PolicyEvaluatedFileTargets {
    const items = try alloc.alloc(file_mutation_contract.EvaluatedPermissionTarget, drafts.len);
    errdefer mem_utils.free(alloc, items);
    for (drafts, items) |draft, *item| {
        item.* = .{
            .kind = draft.kind,
            .disposition = draft.disposition,
            .path_end = draft.path_end,
            .expected_identity = draft.expected_identity,
            .rule = draft.rule,
            .session_grant_allowed = draft.session_grant_allowed,
        };
    }

    mem_utils.free(alloc, @constCast(resolved.items));
    const evaluated: file_mutation_contract.PolicyEvaluatedFileTargets = .{
        .canonical_target_path = resolved.canonical_target_path,
        .anchor = resolved.anchor,
        .traversal_directories = resolved.traversal_directories,
        .items = items,
        .prompt_required = prompt_required,
    };
    resolved.relinquish();
    return evaluated;
}

fn boundedResolutionValid(resolution: pathing.BoundedFileTargetResolution) bool {
    if (resolution.canonical_target_path.len == 0) return false;
    if (!std.fs.path.isAbsolute(resolution.canonical_target_path)) return false;
    if (resolution.anchor_path_end == 0 or resolution.anchor_path_end > resolution.canonical_target_path.len) return false;
    if (resolution.relative_components.len == 0) return false;
    if (resolution.relative_components.len > file_mutation_contract.max_file_target_components) return false;

    var expected_start = if (resolution.anchor_path_end == 1)
        resolution.anchor_path_end
    else
        resolution.anchor_path_end + 1;
    for (resolution.relative_components) |component| {
        if (component.start != expected_start) return false;
        if (component.end <= component.start or component.end > resolution.canonical_target_path.len) return false;
        expected_start = component.end + 1;
    }
    return resolution.relative_components[resolution.relative_components.len - 1].end == resolution.canonical_target_path.len;
}

fn fileTargetRuleDecision(
    rules: types.PermissionRuleSet,
    workspace_root: []const u8,
    tool_name: []const u8,
    target_path: []const u8,
) types.RuleDecision {
    const pattern = if (pathing.pathInside(workspace_root, target_path))
        workspaceRelativePermissionPath(workspace_root, target_path)
    else
        target_path;
    return evaluateRulesetForTool(rules.rules, permissionNameForTool(tool_name), tool_name, pattern) orelse .none;
}

fn workspaceRelativePermissionPath(workspace_root: []const u8, target_path: []const u8) []const u8 {
    if (std.mem.eql(u8, workspace_root, target_path)) return ".";
    if (std.mem.eql(u8, workspace_root, "/")) return target_path[1..];
    return target_path[workspace_root.len + 1 ..];
}

fn normalizeFileTargetResolverError(err: FileTargetResolverError) FileTargetEvaluationError!file_mutation_contract.FileTargetResolutionFailure {
    return switch (err) {
        error.PathOutsideWorkspace => .path_outside_workspace,
        error.FileNotFound => .file_not_found,
        error.HomeNotSet => .home_not_set,
        error.InvalidPath => .invalid_path,
        error.WorkspaceUnavailable => .workspace_unavailable,
        error.TooManyPathComponents => .too_many_path_components,
        error.AccessDenied, error.PermissionDenied => .access_denied,
        error.NotDir => .not_directory,
        error.SymLinkLoop => .symlink_loop,
        error.NameTooLong => .name_too_long,
        error.BadPathName => .bad_path_name,
        error.NotLink, error.IsDir, error.PathAlreadyExists => .path_state_changed,
        error.OperationUnsupported, error.UnsupportedReparsePointType => .unsupported_path_operation,
        error.NoDevice,
        error.NetworkNotFound,
        error.UnrecognizedVolume,
        error.InputOutput,
        error.FileSystem,
        error.FileTooBig,
        error.NoSpaceLeft,
        error.ReadOnlyFileSystem,
        error.DeviceBusy,
        error.FileBusy,
        error.PipeBusy,
        error.FileLocksUnsupported,
        error.WouldBlock,
        error.AntivirusInterference,
        error.Streaming,
        => .filesystem_unavailable,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
    };
}

fn normalizeDirOpenError(err: std.Io.Dir.OpenError) FileTargetEvaluationError!file_mutation_contract.FileTargetResolutionFailure {
    return switch (err) {
        error.FileNotFound => .file_not_found,
        error.NotDir => .not_directory,
        error.AccessDenied, error.PermissionDenied => .access_denied,
        error.SymLinkLoop => .symlink_loop,
        error.NoDevice, error.NetworkNotFound => .filesystem_unavailable,
        error.NameTooLong => .name_too_long,
        error.BadPathName => .bad_path_name,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
    };
}

fn normalizeStatFileError(err: std.Io.Dir.StatFileError) FileTargetEvaluationError!file_mutation_contract.FileTargetResolutionFailure {
    return switch (err) {
        error.FileNotFound => .file_not_found,
        error.AccessDenied, error.PermissionDenied => .access_denied,
        error.NotDir => .not_directory,
        error.SymLinkLoop => .symlink_loop,
        error.NameTooLong => .name_too_long,
        error.BadPathName => .bad_path_name,
        error.IsDir, error.PathAlreadyExists => .path_state_changed,
        error.PipeBusy,
        error.NoDevice,
        error.NetworkNotFound,
        error.AntivirusInterference,
        error.FileTooBig,
        error.NoSpaceLeft,
        error.ReadOnlyFileSystem,
        error.DeviceBusy,
        error.FileLocksUnsupported,
        error.FileBusy,
        error.WouldBlock,
        error.Streaming,
        => .filesystem_unavailable,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
    };
}

fn ownedPermissionCallTargets(
    alloc: std.mem.Allocator,
    source: []const ResolvedPermissionCallTarget,
) !PermissionCallTargets {
    const items = try alloc.alloc(PermissionCallTarget, source.len);
    errdefer mem_utils.free(alloc, items);

    var initialized: usize = 0;
    errdefer {
        for (items[0..initialized]) |target| mem_utils.free(alloc, target.path);
    }

    for (source, 0..) |target, index| {
        items[index] = .{
            .role = target.role,
            .path = try mem_utils.dupe(alloc, target.path),
        };
        initialized += 1;
    }
    return .{ .items = items };
}

pub fn resolveFileToolPath(
    arena: std.mem.Allocator,
    workspace_root: []const u8,
    tool_name: []const u8,
    path_arg: []const u8,
    mode: types.ResolveMode,
) ![]const u8 {
    if (!allowsExternalPath(tool_name)) {
        return pathing.resolveWorkspacePath(arena, workspace_root, path_arg, mode);
    }

    return switch (mode) {
        .existing => pathing.resolveWorkspaceOrExternalPath(arena, workspace_root, path_arg),
        .create => pathing.resolveWorkspaceOrExternalCreatePath(arena, workspace_root, path_arg),
    };
}

const external_path_tools = [_][]const u8{
    "read_file",
    "glob_files",
    "grep_files",
    "write_file",
    "edit_file",
};

pub fn allowsExternalPath(tool_name: []const u8) bool {
    for (external_path_tools) |eligible| {
        if (std.mem.eql(u8, tool_name, eligible)) return true;
    }
    return false;
}

test "allowsExternalPath preserves the exact eligible tool set" {
    try std.testing.expectEqual(@as(usize, 5), external_path_tools.len);
    for ([_][]const u8{ "read_file", "glob_files", "grep_files", "write_file", "edit_file" }) |name| {
        try std.testing.expect(allowsExternalPath(name));
    }
    for ([_][]const u8{ "run_command", "look", "missing_tool" }) |name| {
        try std.testing.expect(!allowsExternalPath(name));
    }
}

pub fn isFilesystemMutationTool(tool_name: []const u8) bool {
    return file_mutation_contract.isToolName(tool_name);
}

pub fn displayTargetForPolicy(alloc: std.mem.Allocator, workspace_root: []const u8, target_path: []const u8, target_kind: PermissionTargetKind) ![]u8 {
    return switch (target_kind) {
        .command_cwd => displayCommandTarget(alloc, workspace_root, target_path),
        .path_existing, .path_optional_existing, .path_create_parent, .path_existing_parent => displayPathTarget(alloc, workspace_root, target_path),
        else => mem_utils.dupe(alloc, target_path),
    };
}

pub fn ruleDecisionFor(alloc: std.mem.Allocator, rules: types.PermissionRuleSet, workspace_root: []const u8, tool_name: []const u8, target_path: []const u8, target_kind: PermissionTargetKind) !RuleDecision {
    const permission = permissionNameForTool(tool_name);
    const pattern = try patternForRuleMatch(alloc, workspace_root, tool_name, target_path, target_kind);
    defer mem_utils.free(alloc, pattern);

    const registered_name = if (target_kind == .desktop) "desktop" else tool_name;
    return evaluateRulesetForTool(rules.rules, permission, registered_name, pattern) orelse .none;
}

pub fn ruleDecisionForPermissionPattern(rules: types.PermissionRuleSet, permission: []const u8, pattern: []const u8, fallback: RuleDecision) RuleDecision {
    return evaluateRulesetForTool(rules.rules, permission, null, pattern) orelse fallback;
}

pub fn rulesDenyAllTargetsForPermission(rules: types.PermissionRuleSet, permission: []const u8) bool {
    return rulesDenyAllTargetsForPermissionAndTool(rules, permission, null);
}

pub fn rulesDenyAllTargetsForTool(rules: types.PermissionRuleSet, tool_name: []const u8) bool {
    if (isWebFetchToolName(tool_name)) return false;
    return rulesDenyAllTargetsForPermissionAndTool(rules, permissionNameForTool(tool_name), tool_name);
}

fn rulesDenyAllTargetsForPermissionAndTool(rules: types.PermissionRuleSet, permission: []const u8, tool_name: ?[]const u8) bool {
    var last_global_deny_index: ?usize = null;
    for (rules.rules, 0..) |rule, index| {
        if (!ruleMatchesPermission(rule.permission, permission, tool_name)) continue;
        if (!isGlobalTargetPattern(rule.pattern)) continue;
        last_global_deny_index = switch (rule.action) {
            .allow, .ask => null,
            .deny => index,
        };
    }

    const deny_index = last_global_deny_index orelse return false;
    for (rules.rules[deny_index + 1 ..]) |rule| {
        if (!ruleMatchesPermission(rule.permission, permission, tool_name)) continue;
        switch (rule.action) {
            .deny => {},
            .allow, .ask => {
                const decision = evaluateRulesetForTool(rules.rules, permission, tool_name, rule.pattern) orelse .none;
                if (decision == .allow or decision == .ask) return false;
            },
        }
    }

    return true;
}

pub fn sessionGrantAllowed(grants: []const types.PermissionGrant, tool_name: []const u8, target_path: []const u8) bool {
    const permission = permissionNameForTool(tool_name);
    const pattern = patternForSessionGrantMatch(tool_name, target_path);

    if (std.mem.eql(u8, permission, web_fetch_permission)) {
        if (!isCanonicalWebFetchDomainPattern(pattern)) return false;
        for (grants) |grant| {
            if (!std.mem.eql(u8, grant.tool_name, web_fetch_permission)) continue;
            if (!isCanonicalWebFetchDomainPattern(grant.target_path)) continue;
            if (std.mem.eql(u8, grant.target_path, pattern)) return true;
        }
        return false;
    }

    for (grants) |grant| {
        if (!ruleMatchesPermission(grant.tool_name, permission, tool_name)) continue;
        if (std.mem.eql(u8, permission, "bash")) {
            if (!std.mem.eql(u8, grant.target_path, pattern)) continue;
        } else if (!permissionPatternMatchesTarget(grant.target_path, pattern)) continue;
        return true;
    }
    return false;
}

const path_always_permissions = [_][]const u8{
    "edit",
    "read",
    "glob",
    "grep",
};

pub fn suggestedSessionGrants(alloc: std.mem.Allocator, workspace_root: []const u8, tool_name: []const u8, target_path: []const u8, target_kind: PermissionTargetKind) ![]types.PermissionGrant {
    const permission = permissionNameForTool(tool_name);
    var grants: std.ArrayList(types.PermissionGrant) = .empty;
    errdefer {
        clearAllowedTools(alloc, &grants);
        grants.deinit(alloc);
    }

    if (std.mem.eql(u8, permission, "bash")) {
        const command = patternForSessionGrantMatch(tool_name, target_path);

        try appendOwnedGrant(alloc, &grants, "bash", command);
        return grants.toOwnedSlice(alloc);
    }

    if (isPathBasedTool(target_kind) and workspace_root.len > 0 and pathing.pathInside(workspace_root, target_path)) {
        const workspace_pattern = try directoryTreePattern(alloc, workspace_root);
        defer mem_utils.free(alloc, workspace_pattern);

        for (path_always_permissions) |path_permission| {
            try appendOwnedGrant(alloc, &grants, path_permission, workspace_pattern);
        }
        return grants.toOwnedSlice(alloc);
    }

    if (isPathBasedTool(target_kind)) {
        if (externalPathGrantRoot(alloc, workspace_root, target_path)) |external_root| {
            defer mem_utils.free(alloc, external_root);
            const external_pattern = try directoryTreePattern(alloc, external_root);
            defer mem_utils.free(alloc, external_pattern);

            try appendOwnedGrant(alloc, &grants, permission, external_pattern);
            return grants.toOwnedSlice(alloc);
        }
    }

    try appendOwnedGrant(alloc, &grants, permission, patternForSessionGrantMatch(tool_name, target_path));
    return grants.toOwnedSlice(alloc);
}

pub const FileGrantOfferError = error{
    OutOfMemory,
    UnsupportedFileGrantOffer,
    ScopeProjectionTooLarge,
};

pub fn structuredFileGrantOffer(
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    tool_name: []const u8,
    targets: file_mutation_contract.PolicyEvaluatedFileTargets,
) FileGrantOfferError!file_mutation_contract.FileGrantOffer {
    if (!file_mutation_contract.isToolName(tool_name)) {
        return error.UnsupportedFileGrantOffer;
    }

    var grants: std.ArrayList(types.PermissionGrant) = .empty;
    errdefer {
        clearAllowedTools(alloc, &grants);
        grants.deinit(alloc);
    }
    for (targets.items) |target| {
        const suggestions = suggestedSessionGrants(
            alloc,
            workspace_root,
            tool_name,
            targets.permissionPath(target),
            .path_existing,
        ) catch return error.OutOfMemory;
        defer types.freePermissionGrantSlice(alloc, suggestions);
        for (suggestions) |grant| {
            if (!isStructuredFilePermission(grant.tool_name)) {
                return error.UnsupportedFileGrantOffer;
            }
            try appendNormalizedFileGrant(
                alloc,
                &grants,
                grant.tool_name,
                grant.target_path,
            );
        }
    }
    if (grants.items.len == 0) return error.UnsupportedFileGrantOffer;

    const scope: file_mutation_contract.FileApprovalScope = switch (targets.anchor.scope) {
        .workspace => blk: {
            const workspace_pattern = directoryTreePattern(
                alloc,
                workspace_root,
            ) catch return error.OutOfMemory;
            defer mem_utils.free(alloc, workspace_pattern);
            _ = literalDirectoryTreeRoot(workspace_pattern) orelse
                return error.UnsupportedFileGrantOffer;
            for (grants.items) |grant| {
                if (!std.mem.eql(u8, grant.target_path, workspace_pattern)) {
                    return error.UnsupportedFileGrantOffer;
                }
            }
            break :blk .workspace_files;
        },
        .external => blk: {
            const first_root = literalDirectoryTreeRoot(
                grants.items[0].target_path,
            ) orelse return error.UnsupportedFileGrantOffer;
            for (grants.items[1..]) |grant| {
                const root = literalDirectoryTreeRoot(grant.target_path) orelse
                    return error.UnsupportedFileGrantOffer;
                if (!std.mem.eql(u8, first_root, root)) {
                    return error.UnsupportedFileGrantOffer;
                }
            }
            const encoded_root = text_utils.encodeTerminalSafePathTail(
                alloc,
                first_root,
                file_mutation_contract.max_external_scope_tail_bytes,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.PathBasenameTooLong => return error.ScopeProjectionTooLarge,
            };
            break :blk .{ .external_tree = encoded_root.bytes };
        },
    };
    errdefer switch (scope) {
        .workspace_files => {},
        .external_tree => |root_tail| mem_utils.free(alloc, @constCast(root_tail)),
    };

    return .{
        .grants = try grants.toOwnedSlice(alloc),
        .scope = scope,
    };
}

fn isStructuredFilePermission(permission: []const u8) bool {
    for (path_always_permissions) |candidate| {
        if (std.mem.eql(u8, permission, candidate)) return true;
    }
    return false;
}

fn appendNormalizedFileGrant(
    alloc: std.mem.Allocator,
    grants: *std.ArrayList(types.PermissionGrant),
    permission: []const u8,
    pattern: []const u8,
) error{OutOfMemory}!void {
    var index: usize = 0;
    while (index < grants.items.len) {
        const current = grants.items[index];
        if (!std.mem.eql(u8, current.tool_name, permission)) {
            index += 1;
            continue;
        }
        if (std.mem.eql(u8, current.target_path, pattern) or
            directoryTreePatternContains(current.target_path, pattern))
        {
            return;
        }
        if (directoryTreePatternContains(pattern, current.target_path)) {
            const removed = grants.orderedRemove(index);
            mem_utils.free(alloc, removed.tool_name);
            mem_utils.free(alloc, removed.target_path);
            continue;
        }
        index += 1;
    }
    try appendOwnedGrant(alloc, grants, permission, pattern);
}

fn directoryTreePatternContains(
    broader_pattern: []const u8,
    narrower_pattern: []const u8,
) bool {
    const broader_root = directoryTreeRoot(broader_pattern) orelse return false;
    const narrower_root = directoryTreeRoot(narrower_pattern) orelse return false;
    return std.mem.eql(u8, broader_root, narrower_root) or
        pathing.pathInside(broader_root, narrower_root);
}

fn directoryTreeRoot(pattern: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, pattern, "/**")) return null;
    const root = pattern[0 .. pattern.len - "/**".len];
    return if (root.len == 0) "/" else root;
}

fn literalDirectoryTreeRoot(pattern: []const u8) ?[]const u8 {
    const root = directoryTreeRoot(pattern) orelse return null;
    if (std.mem.findScalar(u8, root, '*') != null) return null;
    if (std.mem.findScalar(u8, root, '?') != null) return null;
    return root;
}

fn appendOwnedGrant(
    alloc: std.mem.Allocator,
    grants: *std.ArrayList(types.PermissionGrant),
    permission_name: []const u8,
    pattern: []const u8,
) !void {
    const owned_permission = try mem_utils.dupe(alloc, permission_name);
    errdefer mem_utils.free(alloc, owned_permission);

    const owned_pattern = try mem_utils.dupe(alloc, pattern);
    errdefer mem_utils.free(alloc, owned_pattern);

    try grants.append(alloc, .{
        .tool_name = owned_permission,
        .target_path = owned_pattern,
    });
}

pub fn permissionNameForTool(tool_name: []const u8) []const u8 {
    if (std.mem.eql(u8, tool_name, "read_file")) return "read";
    if (std.mem.eql(u8, tool_name, "write_file") or std.mem.eql(u8, tool_name, "edit_file")) return "edit";
    if (std.mem.eql(u8, tool_name, "glob_files")) return "glob";
    if (std.mem.eql(u8, tool_name, "grep_files")) return "grep";
    if (std.mem.eql(u8, tool_name, "run_command")) return "bash";
    if (isWebFetchToolName(tool_name)) return web_fetch_permission;
    if (std.mem.eql(u8, tool_name, "skill") or std.mem.eql(u8, tool_name, "install_skill")) return "skill";
    return tool_name;
}

fn patternForRuleMatch(alloc: std.mem.Allocator, workspace_root: []const u8, tool_name: []const u8, target_path: []const u8, target_kind: PermissionTargetKind) ![]u8 {
    const permission = permissionNameForTool(tool_name);
    if (std.mem.eql(u8, permission, web_fetch_permission)) {
        return mem_utils.dupe(alloc, target_path);
    }
    if (std.mem.eql(u8, permission, "bash")) {
        const identity = if (command_environment.isExplicitPermissionCommandIdentity(target_path))
            target_path
        else if (std.mem.find(u8, target_path, "::")) |separator|
            target_path[separator + 2 ..]
        else
            target_path;
        return mem_utils.dupe(alloc, command_environment.commandFromPermissionIdentity(identity));
    }
    return displayTargetForPolicy(alloc, workspace_root, target_path, target_kind);
}

pub fn patternForSessionGrantMatch(tool_name: []const u8, target_path: []const u8) []const u8 {
    const permission = permissionNameForTool(tool_name);
    if (std.mem.eql(u8, permission, "bash")) {
        if (command_environment.isExplicitPermissionCommandIdentity(target_path)) {
            return target_path;
        }
        if (std.mem.find(u8, target_path, "::")) |separator| return target_path[separator + 2 ..];
    }
    return target_path;
}

fn isPathBasedTool(target_kind: PermissionTargetKind) bool {
    return switch (target_kind) {
        .path_existing, .path_optional_existing, .path_create_parent, .path_existing_parent => true,
        else => false,
    };
}

fn externalPathGrantRoot(alloc: std.mem.Allocator, workspace_root: []const u8, target_path: []const u8) ?[]u8 {
    if (!std.fs.path.isAbsolute(target_path)) return null;
    if (workspace_root.len > 0 and pathing.pathInside(workspace_root, target_path)) return null;

    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), target_path, .{}) catch null;
    if (stat) |s| {
        if (s.kind == .directory) return mem_utils.dupe(alloc, target_path) catch null;
    }

    const parent = std.fs.path.dirname(target_path) orelse return null;
    return mem_utils.dupe(alloc, parent) catch null;
}

fn directoryTreePattern(alloc: std.mem.Allocator, dir_path: []const u8) ![]u8 {
    if (std.mem.endsWith(u8, dir_path, "/")) return std.fmt.allocPrint(alloc, "{s}**", .{dir_path});
    return std.fmt.allocPrint(alloc, "{s}/**", .{dir_path});
}

fn evaluateRulesetForTool(rules: []const types.PermissionRule, permission: []const u8, tool_name: ?[]const u8, pattern: []const u8) ?RuleDecision {
    if (std.mem.eql(u8, permission, web_fetch_permission)) {
        return evaluateWebFetchRuleset(rules, pattern);
    }

    var matched: ?RuleDecision = null;
    for (rules) |rule| {
        if (!ruleMatchesPermission(rule.permission, permission, tool_name)) continue;
        const action: RuleDecision = switch (rule.action) {
            .allow => .allow,
            .ask => .ask,
            .deny => .deny,
        };
        if (!ruleTargetMatches(permission, action, rule.pattern, pattern)) continue;
        matched = action;
    }
    return matched;
}

fn evaluateWebFetchRuleset(rules: []const types.PermissionRule, pattern: []const u8) ?RuleDecision {
    if (!isCanonicalWebFetchDomainPattern(pattern)) return null;

    var matched: ?RuleDecision = null;
    for (rules) |rule| {
        if (!std.mem.eql(u8, rule.permission, web_fetch_permission)) continue;
        if (!isCanonicalWebFetchDomainPattern(rule.pattern)) continue;
        if (!std.mem.eql(u8, rule.pattern, pattern)) continue;
        matched = switch (rule.action) {
            .allow => .allow,
            .ask => .ask,
            .deny => .deny,
        };
    }
    return matched;
}

pub fn webFetchRuleWarningCount(rules: []const types.PermissionRule) usize {
    var count: usize = 0;
    for (rules) |rule| {
        if (!std.mem.eql(u8, rule.permission, web_fetch_permission)) continue;
        if (isCanonicalWebFetchDomainPattern(rule.pattern)) continue;
        count += 1;
    }
    return count;
}

fn ruleMatchesPermission(rule_permission: []const u8, permission: []const u8, tool_name: ?[]const u8) bool {
    if (wildcardMatch(rule_permission, permission)) return true;
    const name = tool_name orelse return false;
    if (wildcardMatch(rule_permission, name)) return true;
    return false;
}

fn permissionPatternMatchesTarget(pattern: []const u8, candidate: []const u8) bool {
    if (directoryTreePatternMatches(pattern, candidate)) return true;
    return wildcardMatch(pattern, candidate);
}

fn ruleTargetMatches(permission: []const u8, action: RuleDecision, pattern: []const u8, candidate: []const u8) bool {
    if (action != .allow or
        !std.mem.eql(u8, permission, "bash"))
    {
        return permissionPatternMatchesTarget(pattern, candidate);
    }

    if (!containsWildcard(pattern)) return std.mem.eql(u8, pattern, candidate);
    if (!isStaticCommand(pattern, true) or !isStaticCommand(candidate, false)) return false;
    return staticCommandWildcardMatch(pattern, candidate);
}

fn containsWildcard(pattern: []const u8) bool {
    return std.mem.findScalar(u8, pattern, '*') != null or
        std.mem.findScalar(u8, pattern, '?') != null;
}

fn isStaticCommand(command: []const u8, allow_wildcards: bool) bool {
    if (command.len == 0) return false;
    if (firstWordIsAssignment(command)) return false;

    var index: usize = 0;
    var in_word = false;
    while (index < command.len) {
        const char = command[index];
        if (char == ' ' or char == '\t') {
            if (!in_word) return false;
            while (index < command.len and (command[index] == ' ' or command[index] == '\t')) : (index += 1) {}
            if (index == command.len) return false;
            in_word = false;
            continue;
        }

        if (char == '\'') {
            const literal_start = index + 1;
            const literal_end = std.mem.findScalarPos(u8, command, literal_start, '\'') orelse return false;
            const literal = command[literal_start..literal_end];
            if (!std.unicode.utf8ValidateSlice(literal)) return false;
            if (std.mem.findScalar(u8, literal, 0) != null or
                std.mem.findScalar(u8, literal, '\r') != null or
                std.mem.findScalar(u8, literal, '\n') != null)
            {
                return false;
            }
            in_word = true;
            index = literal_end + 1;
            continue;
        }

        if (!isStaticUnquotedByte(char) and !(allow_wildcards and (char == '*' or char == '?'))) return false;
        in_word = true;
        index += 1;
    }
    return in_word;
}

fn firstWordIsAssignment(command: []const u8) bool {
    const first_word_end = std.mem.findAny(u8, command, " \t") orelse command.len;
    const first_word = command[0..first_word_end];
    const equals = std.mem.findScalar(u8, first_word, '=') orelse return false;
    const name = first_word[0..equals];
    if (name.len == 0 or (!std.ascii.isAlphabetic(name[0]) and name[0] != '_')) return false;
    for (name[1..]) |char| {
        if (!std.ascii.isAlphanumeric(char) and char != '_') return false;
    }
    return true;
}

fn isStaticUnquotedByte(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or switch (char) {
        '_', '.', '/', ',', ':', '+', '=', '%', '@', '-' => true,
        else => false,
    };
}

fn staticCommandWildcardMatch(pattern: []const u8, candidate: []const u8) bool {
    var pattern_index: usize = 0;
    var candidate_index: usize = 0;
    var in_single_quote = false;
    var star_index: ?usize = null;
    var star_candidate_index: usize = 0;

    while (candidate_index < candidate.len) {
        if (pattern_index < pattern.len) {
            const char = pattern[pattern_index];
            if (!in_single_quote and char == '*') {
                star_index = pattern_index;
                pattern_index += 1;
                star_candidate_index = candidate_index;
                continue;
            }
            if ((!in_single_quote and char == '?') or char == candidate[candidate_index]) {
                if (char == '\'') in_single_quote = !in_single_quote;
                pattern_index += 1;
                candidate_index += 1;
                continue;
            }
        }

        const star = star_index orelse return false;
        star_candidate_index += 1;
        candidate_index = star_candidate_index;
        pattern_index = star + 1;
        in_single_quote = false;
    }

    while (pattern_index < pattern.len and !in_single_quote and pattern[pattern_index] == '*') : (pattern_index += 1) {}
    return pattern_index == pattern.len;
}

fn directoryTreePatternMatches(pattern: []const u8, candidate: []const u8) bool {
    if (!std.mem.endsWith(u8, pattern, "/**")) return false;
    if (std.mem.eql(u8, pattern, "/**")) return std.mem.startsWith(u8, candidate, "/");

    const dir = pattern[0 .. pattern.len - "/**".len];
    if (std.mem.eql(u8, candidate, dir)) return true;
    return candidate.len > dir.len and
        std.mem.startsWith(u8, candidate, dir) and
        candidate[dir.len] == '/';
}

fn wildcardMatch(pattern: []const u8, candidate: []const u8) bool {
    var pattern_index: usize = 0;
    var candidate_index: usize = 0;
    var star_index: ?usize = null;
    var star_candidate_index: usize = 0;

    while (candidate_index < candidate.len) {
        if (pattern_index < pattern.len and
            (pattern[pattern_index] == '?' or pattern[pattern_index] == candidate[candidate_index]))
        {
            pattern_index += 1;
            candidate_index += 1;
            continue;
        }
        if (pattern_index < pattern.len and pattern[pattern_index] == '*') {
            star_index = pattern_index;
            pattern_index += 1;
            star_candidate_index = candidate_index;
            continue;
        }

        const star = star_index orelse return false;
        star_candidate_index += 1;
        candidate_index = star_candidate_index;
        pattern_index = star + 1;
    }

    while (pattern_index < pattern.len and pattern[pattern_index] == '*') : (pattern_index += 1) {}
    return pattern_index == pattern.len;
}

fn isGlobalTargetPattern(pattern: []const u8) bool {
    if (pattern.len == 0) return false;
    for (pattern) |char| {
        if (char != '*') return false;
    }
    return true;
}

pub fn webFetchDomainTargetForUrl(alloc: std.mem.Allocator, url: []const u8) ![]u8 {
    const scheme_end = std.mem.find(u8, url, "://") orelse return error.InvalidToolArguments;
    const authority_start = scheme_end + "://".len;
    const authority_end = authorityEnd(url, authority_start);
    if (authority_end == authority_start) return error.InvalidToolArguments;

    const authority = url[authority_start..authority_end];
    if (std.mem.findScalar(u8, authority, '@') != null) return error.InvalidToolArguments;
    const host = hostFromAuthority(authority) orelse return error.InvalidToolArguments;
    return canonicalWebFetchDomainPattern(alloc, host);
}

pub fn canonicalWebFetchDomainPattern(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    const host_raw = if (std.mem.startsWith(u8, raw, "domain:")) raw["domain:".len..] else raw;
    if (std.mem.find(u8, host_raw, "://") != null) return error.InvalidToolArguments;
    if (std.mem.findScalar(u8, host_raw, '/') != null) return error.InvalidToolArguments;
    if (std.mem.findScalar(u8, host_raw, '*') != null) return error.InvalidToolArguments;
    if (std.mem.findScalar(u8, host_raw, '?') != null) return error.InvalidToolArguments;

    const host = stripOneRootDot(host_raw);
    if (!isCanonicalizableWebFetchHost(host)) return error.InvalidToolArguments;

    const target = try alloc.alloc(u8, "domain:".len + host.len);
    errdefer mem_utils.free(alloc, target);
    @memcpy(target[0.."domain:".len], "domain:");
    for (host, 0..) |char, index| {
        target["domain:".len + index] = std.ascii.toLower(char);
    }
    return target;
}

pub fn isCanonicalWebFetchDomainPattern(pattern: []const u8) bool {
    if (!std.mem.startsWith(u8, pattern, "domain:")) return false;
    const host = pattern["domain:".len..];
    if (!isCanonicalizableWebFetchHost(host)) return false;
    if (std.mem.endsWith(u8, host, ".")) return false;
    for (host) |char| {
        if (std.ascii.isAlphabetic(char) and std.ascii.isUpper(char)) return false;
    }
    return true;
}

pub fn stripOneRootDot(host: []const u8) []const u8 {
    if (host.len > 1 and host[host.len - 1] == '.') return host[0 .. host.len - 1];
    return host;
}

fn isCanonicalizableWebFetchHost(host: []const u8) bool {
    if (host.len == 0) return false;
    if (host[0] == '[') return isCanonicalizableWebFetchIpv6Literal(host);
    if (std.mem.findScalar(u8, host, ':') != null) return false;
    var label_len: usize = 0;
    for (host) |char| {
        if (char <= 0x20 or char >= 0x7f) return false;
        if (char == '*' or char == '?' or char == '/' or char == '\\') return false;
        if (char == '.') {
            if (label_len == 0) return false;
            label_len = 0;
            continue;
        }
        if (!std.ascii.isAlphanumeric(char) and char != '-') return false;
        label_len += 1;
    }
    return label_len > 0;
}

fn isCanonicalizableWebFetchIpv6Literal(host: []const u8) bool {
    if (host.len < 3 or host[host.len - 1] != ']') return false;
    const inner = host[1 .. host.len - 1];
    if (std.mem.findScalar(u8, inner, '%') != null) return false;
    for (inner) |char| {
        if (char <= 0x20 or char >= 0x7f) return false;
        if (std.ascii.isAlphabetic(char) and std.ascii.isUpper(char)) return false;
        if (!std.ascii.isHex(char) and char != ':' and char != '.') return false;
    }
    _ = std.Io.net.Ip6Address.parse(inner, 0) catch return false;
    return true;
}

pub fn authorityEnd(url: []const u8, start: usize) usize {
    var index = start;
    while (index < url.len) : (index += 1) {
        switch (url[index]) {
            '/', '?', '#' => return index,
            else => {},
        }
    }
    return url.len;
}

fn hostFromAuthority(authority: []const u8) ?[]const u8 {
    if (authority.len == 0) return null;
    if (authority[0] == '[') {
        const end = std.mem.findScalar(u8, authority, ']') orelse return null;
        if (end == 1) return null;
        if (end + 1 < authority.len and authority[end + 1] != ':') return null;
        return authority[0 .. end + 1];
    }

    const colon = std.mem.lastIndexOfScalar(u8, authority, ':') orelse authority.len;
    if (colon == 0) return null;
    return authority[0..colon];
}

fn displayPathTarget(alloc: std.mem.Allocator, workspace_root: []const u8, target_path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(target_path) and pathing.pathInside(workspace_root, target_path)) {
        const relative = std.fs.path.relative(alloc, "/", null, workspace_root, target_path) catch return mem_utils.dupe(alloc, target_path);
        if (relative.len == 0) {
            mem_utils.free(alloc, relative);
            return mem_utils.dupe(alloc, ".");
        }
        return relative;
    }
    return mem_utils.dupe(alloc, target_path);
}

fn displayCommandTarget(alloc: std.mem.Allocator, workspace_root: []const u8, target_path: []const u8) ![]u8 {
    const separator = std.mem.find(u8, target_path, "::") orelse return mem_utils.dupe(alloc, target_path);
    const cwd = target_path[0..separator];
    const command = command_environment.commandFromPermissionIdentity(
        target_path[separator + 2 ..],
    );

    const display_cwd = try (if (std.mem.eql(u8, cwd, workspace_root))
        mem_utils.dupe(alloc, ".")
    else if (std.fs.path.isAbsolute(cwd) and pathing.pathInside(workspace_root, cwd))
        (std.fs.path.relative(alloc, "/", null, workspace_root, cwd) catch mem_utils.dupe(alloc, cwd))
    else
        mem_utils.dupe(alloc, cwd));
    defer mem_utils.free(alloc, display_cwd);

    return std.fmt.allocPrint(alloc, "{s}::{s}", .{ display_cwd, command });
}

pub fn ownedRuleSet(alloc: std.mem.Allocator, permission: []const u8, pattern: []const u8, action: types.PermissionAction) !types.PermissionRuleSet {
    var rules = types.PermissionRuleSet{
        .rules = try alloc.alloc(types.PermissionRule, 1),
    };
    errdefer mem_utils.free(alloc, rules.rules);

    const owned_permission = try mem_utils.dupe(alloc, permission);
    errdefer mem_utils.free(alloc, owned_permission);

    const owned_pattern = try mem_utils.dupe(alloc, pattern);
    rules.rules[0] = .{
        .permission = owned_permission,
        .pattern = owned_pattern,
        .action = action,
    };
    return rules;
}

fn expectGrant(grant: types.PermissionGrant, permission: []const u8, pattern: []const u8) !void {
    try std.testing.expectEqualStrings(permission, grant.tool_name);
    try std.testing.expectEqualStrings(pattern, grant.target_path);
}

fn freeGrants(alloc: std.mem.Allocator, grants: []types.PermissionGrant) void {
    for (grants) |grant| {
        mem_utils.free(alloc, grant.tool_name);
        mem_utils.free(alloc, grant.target_path);
    }
    mem_utils.free(alloc, grants);
}

fn checkAllowToolForSessionAllocFailures(alloc: std.mem.Allocator) !void {
    var grants: std.ArrayList(types.PermissionGrant) = .empty;
    defer {
        clearAllowedTools(alloc, &grants);
        grants.deinit(alloc);
    }

    try allowToolForSession(alloc, &grants, "edit", "/tmp/workspace/src/main.zig");
}

fn checkSuggestedSessionGrantsAllocFailures(alloc: std.mem.Allocator) !void {
    const command_grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "run_command", "/tmp/workspace::git status --short", .command_cwd);
    defer freeGrants(alloc, command_grants);

    const path_grants = try suggestedSessionGrants(alloc, "/tmp/workspace", "write_file", "/tmp/workspace/src/main.zig", .path_create_parent);
    defer freeGrants(alloc, path_grants);
}

test "allowToolForSession deduplicates only exact grants and clear releases them" {
    const alloc = std.testing.allocator;
    var grants: std.ArrayList(types.PermissionGrant) = .empty;
    defer {
        clearAllowedTools(alloc, &grants);
        grants.deinit(alloc);
    }

    try allowToolForSession(alloc, &grants, "edit", "/tmp/workspace/*");
    try allowToolForSession(alloc, &grants, "edit", "/tmp/workspace/*");
    try allowToolForSession(alloc, &grants, "edit", "/tmp/workspace/file.zig");
    try std.testing.expectEqual(@as(usize, 2), grants.items.len);

    try std.testing.expect(isToolAllowed(grants.items, "edit", "/tmp/workspace/*"));
    try std.testing.expect(!isToolAllowed(grants.items, "edit", "/tmp/workspace/other.zig"));
    try std.testing.expect(!isToolAllowed(grants.items, "write_file", "/tmp/workspace/*"));

    clearAllowedTools(alloc, &grants);
    try std.testing.expectEqual(@as(usize, 0), grants.items.len);
}

test "sessionGrantAllowed scopes grants by permission category and matches command grants exactly" {
    const grants = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("bash"), .target_path = @constCast("git status") },
        .{ .tool_name = @constCast("bash"), .target_path = @constCast("printf '*?'") },
        .{ .tool_name = @constCast("edit"), .target_path = @constCast("/tmp/workspace/src/*") },
        .{ .tool_name = @constCast("edit"), .target_path = @constCast("/tmp/workspace*literal/**") },
        .{ .tool_name = @constCast("skill"), .target_path = @constCast("vercel-*") },
        .{ .tool_name = @constCast("web_search"), .target_path = @constCast("web_search") },
        .{ .tool_name = @constCast("web_fetch"), .target_path = @constCast("domain:example.com") },
    };
    const cases = [_]struct { tool: []const u8, target: []const u8, allowed: bool }{
        .{ .tool = "run_command", .target = "/tmp/workspace::git status", .allowed = true },
        .{ .tool = "run_command", .target = "/tmp/workspace::git status --short", .allowed = false },
        .{ .tool = "run_command", .target = "/tmp/workspace::npm test", .allowed = false },
        .{ .tool = "run_command", .target = "/tmp/workspace::printf '*?'", .allowed = true },
        .{ .tool = "run_command", .target = "/tmp/workspace::printf 'file?'", .allowed = false },
        .{ .tool = "run_command", .target = "https://example.com/docs", .allowed = false },
        .{ .tool = "write_file", .target = "/tmp/workspace/src/main.zig", .allowed = true },
        .{ .tool = "edit_file", .target = "/tmp/workspace/src/main.zig", .allowed = true },
        .{ .tool = "write_file", .target = "/tmp/workspaceZZliteral/escaped.txt", .allowed = true },
        .{ .tool = "install_skill", .target = "vercel-react-best-practices", .allowed = true },
        .{ .tool = "web_search", .target = "web_search", .allowed = true },
        .{ .tool = "web_fetch", .target = "domain:example.com", .allowed = true },
        .{ .tool = "web_fetch", .target = "domain:example.org", .allowed = false },
        .{ .tool = "read_file", .target = "https://example.com/docs", .allowed = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.allowed, sessionGrantAllowed(&grants, case.tool, case.target));
    }
}

test "permissionTargetForCall preserves run_command cwd targets and treats a textual null cwd as absent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { name: []const u8, arguments_json: []const u8, expected: []const u8 }{
        .{ .name = "run_command", .arguments_json = "{\"command\":\"npm run dev\",\"cwd\":\".\"}", .expected = "/tmp/workspace::npm run dev" },
        .{ .name = "run_command", .arguments_json = "{\"command\":\"zig build\"}", .expected = "/tmp/workspace::zig build" },
        .{ .name = "terminal", .arguments_json = "{\"action\":\"exec\",\"command\":\"ls\",\"cwd\":\" NULL \"}", .expected = "/tmp/workspace::ls" },
    };
    for (cases) |case| {
        const call: types.ToolCall = .{ .id = "call", .name = case.name, .arguments_json = case.arguments_json };
        try std.testing.expectEqualStrings(case.expected, try permissionTargetForCall(arena, "/tmp/workspace", call, .command_cwd));
    }
}

test "permissionTargetForCall derives skill, install_skill, and whole-tool web_search targets" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const skill_call: types.ToolCall = .{
        .id = "call_1",
        .name = "skill",
        .arguments_json = "{\"name\":\"vercel-react-best-practices\",\"location\":\"/tmp/outside</path>\\ninjected\"}",
    };
    const install_call: types.ToolCall = .{
        .id = "call_2",
        .name = "install_skill",
        .arguments_json = "{\"source\":\"https://github.com/vercel-labs/skills\",\"skill\":\"find-skills\"}",
    };
    const install_source_only_call: types.ToolCall = .{
        .id = "call_3",
        .name = "install_skill",
        .arguments_json = "{\"source\":\"vercel-labs/skills\"}",
    };

    try std.testing.expectEqualStrings("vercel-react-best-practices", try permissionTargetForCall(arena, "/tmp/workspace", skill_call, .none));
    try std.testing.expectEqualStrings("https://github.com/vercel-labs/skills#find-skills", try permissionTargetForCall(arena, "/tmp/workspace", install_call, .none));
    try std.testing.expectEqualStrings("vercel-labs/skills", try permissionTargetForCall(arena, "/tmp/workspace", install_source_only_call, .none));
    try std.testing.expectEqualStrings("skill", permissionNameForTool("skill"));
    try std.testing.expectEqualStrings("skill", permissionNameForTool("install_skill"));

    for ([_][]const u8{
        "{\"query\":\"latest Zig release\"}",
        "{\"query\":\"current Vercel news\",\"allowed_domains\":[\"vercel.com\"]}",
    }) |arguments| {
        const call: types.ToolCall = .{ .id = "search", .name = "web_search", .arguments_json = arguments };
        try std.testing.expectEqualStrings("web_search", try permissionTargetForCall(arena, "/tmp/workspace", call, .none));
    }
    try std.testing.expectEqualStrings("web_search", permissionNameForTool("web_search"));
}

test "permissionTargetsForCall exposes every canonical look path and rejects duplicates" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "first.png", "second.png" }) |name| {
        var file = try tmp.dir.createFile(std.testing.io, name, .{});
        file.close(std.testing.io);
    }

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const first = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "first.png");
    defer alloc.free(first);
    const second = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "second.png");
    defer alloc.free(second);
    const arguments = try std.fmt.allocPrint(
        alloc,
        "{{\"paths\":[\"first.png\",\"{s}\"],\"focus\":\"compare\"}}",
        .{second},
    );
    defer alloc.free(arguments);

    var targets = try permissionTargetsForCall(alloc, workspace, .{
        .id = "look_paths",
        .name = "look",
        .arguments_json = arguments,
    }, .none);
    defer targets.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), targets.items.len);
    try std.testing.expectEqualStrings("image", targets.items[0].role);
    try std.testing.expectEqualStrings(first, targets.items[0].path);
    try std.testing.expectEqualStrings("image", targets.items[1].role);
    try std.testing.expectEqualStrings(second, targets.items[1].path);

    var id_targets = try permissionTargetsForCall(alloc, workspace, .{
        .id = "vision_ids",
        .name = "look",
        .arguments_json = "{\"image_ids\":[1],\"focus\":\"inspect\"}",
    }, .none);
    defer id_targets.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), id_targets.items.len);
    try std.testing.expectEqualStrings("look", id_targets.items[0].path);

    const duplicate_arguments = try std.fmt.allocPrint(
        alloc,
        "{{\"paths\":[\"first.png\",\"{s}\"],\"focus\":\"compare\"}}",
        .{first},
    );
    defer alloc.free(duplicate_arguments);
    try std.testing.expectError(
        error.InvalidToolArguments,
        permissionTargetsForCall(alloc, workspace, .{
            .id = "vision_duplicate_paths",
            .name = "look",
            .arguments_json = duplicate_arguments,
        }, .none),
    );
}

test "permissionTargetForCall covers active target kinds" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "workspace/src");
    {
        var file = try tmp.dir.createFile(std.testing.io, "workspace/src/app.zig", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "pub fn main() void {}\n");
    }

    const workspace = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const src_dir = try std.fs.path.join(alloc, &.{ workspace, "src" });
    defer alloc.free(src_dir);
    const app_file = try std.fs.path.join(alloc, &.{ workspace, "src/app.zig" });
    defer alloc.free(app_file);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct {
        call: types.ToolCall,
        target_kind: PermissionTargetKind,
        expected: []const u8,
    }{
        .{
            .call = .{ .id = "grep", .name = "grep_files", .arguments_json = "{\"pattern\":\"main\",\"path\":\"src\"}" },
            .target_kind = .path_optional_existing,
            .expected = src_dir,
        },
        .{
            .call = .{ .id = "glob_root", .name = "glob_files", .arguments_json = "{\"pattern\":\"*.zig\",\"path\":\"\"}" },
            .target_kind = .path_optional_existing,
            .expected = workspace,
        },
        .{
            .call = .{ .id = "grep_root", .name = "grep_files", .arguments_json = "{\"pattern\":\"main\"}" },
            .target_kind = .path_optional_existing,
            .expected = workspace,
        },
        .{
            .call = .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"src/app.zig\"}" },
            .target_kind = .path_existing,
            .expected = app_file,
        },
        .{
            .call = .{ .id = "ask", .name = "ask_user_question", .arguments_json = "{}" },
            .target_kind = .none,
            .expected = "ask_user_question",
        },
    };

    for (cases) |case| {
        try std.testing.expectEqualStrings(case.expected, try permissionTargetForCall(arena, workspace, case.call, case.target_kind));
    }
}

test "permissionTargetForCall resolves external absolute file tool targets" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "external");
    {
        var file = try tmp.dir.createFile(std.testing.io, "external/app.zig", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "pub fn main() void {}\n");
    }

    const workspace = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external_file = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "external/app.zig");
    defer alloc.free(external_file);
    const external_new_file = try std.fs.path.join(alloc, &.{ std.fs.path.dirname(external_file).?, "new.zig" });
    defer alloc.free(external_new_file);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const read_call: types.ToolCall = .{
        .id = "read",
        .name = "read_file",
        .arguments_json = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\"}}", .{external_file}),
    };
    try std.testing.expectEqualStrings(external_file, try permissionTargetForCall(arena, workspace, read_call, .path_existing));

    const write_call: types.ToolCall = .{
        .id = "write",
        .name = "write_file",
        .arguments_json = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"content\":\"\"}}", .{external_new_file}),
    };
    try std.testing.expectError(
        error.TypedFileMutationTargetRequired,
        permissionTargetForCall(arena, workspace, write_call, .none),
    );

    const edit_call: types.ToolCall = .{
        .id = "edit",
        .name = "edit_file",
        .arguments_json = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"old_string\":\"main\",\"new_string\":\"start\"}}", .{external_file}),
    };
    try std.testing.expectError(
        error.TypedFileMutationTargetRequired,
        permissionTargetForCall(arena, workspace, edit_call, .none),
    );
}

test "command cwd and grep accept explicit external paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "shared/src");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const shared = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared);
    const active_entries = [_]workspace_access.Entry{.{
        .path = @constCast(shared),
        .saved = true,
        .command_line = false,
        .available = true,
        .active = true,
    }};
    const active_scope = workspace_access.AccessScope{
        .primary_directory = workspace,
        .additional_directories = &active_entries,
    };
    const removed_scope = workspace_access.AccessScope.primaryOnly(workspace);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const call = types.ToolCall{
        .id = "cwd",
        .name = "run_command",
        .arguments_json = try std.fmt.allocPrint(arena_state.allocator(), "{{\"command\":\"pwd\",\"cwd\":\"{s}\"}}", .{shared}),
    };
    const cwd = try resolveCommandCwdForCallInScope(alloc, active_scope, call);
    defer alloc.free(cwd);
    try std.testing.expectEqualStrings(shared, cwd);
    const external_cwd = try resolveCommandCwdForCallInScope(alloc, removed_scope, call);
    defer alloc.free(external_cwd);
    try std.testing.expectEqualStrings(shared, external_cwd);

    const search_call = types.ToolCall{
        .id = "search",
        .name = "grep_files",
        .arguments_json = try std.fmt.allocPrint(arena_state.allocator(), "{{\"pattern\":\"needle\",\"path\":\"{s}\"}}", .{shared}),
    };
    const search_target = try permissionTargetForCallInScope(arena_state.allocator(), active_scope, search_call, .path_optional_existing);
    try std.testing.expectEqualStrings(shared, search_target);
    const external_search_target = try permissionTargetForCallInScope(arena_state.allocator(), removed_scope, search_call, .path_optional_existing);
    try std.testing.expectEqualStrings(shared, external_search_target);
}

test "ruleDecisionForPermissionPattern matches direct inputs and fallback" {
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("git *"), .action = .allow },
        .{ .permission = @constCast("bash"), .pattern = @constCast("git push *"), .action = .deny },
        .{ .permission = @constCast("edit"), .pattern = @constCast("src/?ain.zig"), .action = .ask },
    };
    const rules: types.PermissionRuleSet = .{ .rules = rules_buf[0..] };

    try std.testing.expectEqual(RuleDecision.allow, ruleDecisionForPermissionPattern(rules, "bash", "git status", .none));
    try std.testing.expectEqual(RuleDecision.deny, ruleDecisionForPermissionPattern(rules, "bash", "git push origin main", .none));
    try std.testing.expectEqual(RuleDecision.ask, ruleDecisionForPermissionPattern(rules, "edit", "src/main.zig", .none));
    try std.testing.expectEqual(RuleDecision.none, ruleDecisionForPermissionPattern(rules, "read", "README.md", .none));
    try std.testing.expectEqual(RuleDecision.ask, ruleDecisionForPermissionPattern(rules, "read", "README.md", .ask));
}

test "configured command rules gate wildcard allows by static grammar and match deny and ask generically" {
    const cases = [_]struct {
        rule_permission: []const u8,
        pattern: []const u8,
        action: types.PermissionAction,
        permission: []const u8,
        candidate: []const u8,
        expected: RuleDecision,
    }{
        .{ .rule_permission = "*", .pattern = "printf *", .action = .allow, .permission = "bash", .candidate = "printf safe", .expected = .allow },
        .{ .rule_permission = "*", .pattern = "printf *", .action = .allow, .permission = "bash", .candidate = "printf 'safe value'", .expected = .allow },
        .{ .rule_permission = "*", .pattern = "printf *", .action = .allow, .permission = "bash", .candidate = "printf safe && touch /tmp/reirin-marker", .expected = .none },
        .{ .rule_permission = "*", .pattern = "printf *", .action = .allow, .permission = "bash", .candidate = "printf \"$(touch /tmp/reirin-marker)\"", .expected = .none },
        .{ .rule_permission = "bash", .pattern = "printf \"$(date)\"", .action = .allow, .permission = "bash", .candidate = "printf \"$(date)\"", .expected = .allow },
        .{ .rule_permission = "bash", .pattern = "printf \"$(date)\"", .action = .allow, .permission = "bash", .candidate = "printf \"$(touch /tmp/reirin-marker)\"", .expected = .none },
        .{ .rule_permission = "bash", .pattern = "printf \"*\"", .action = .allow, .permission = "bash", .candidate = "printf \"safe\"", .expected = .none },
        .{ .rule_permission = "bash", .pattern = "printf *", .action = .deny, .permission = "bash", .candidate = "printf safe && touch /tmp/reirin-marker", .expected = .deny },
        .{ .rule_permission = "custom", .pattern = "printf *", .action = .ask, .permission = "custom", .candidate = "printf \"$(touch /tmp/reirin-marker)\"", .expected = .ask },
    };
    for (cases) |case| {
        var rules_buf = [_]types.PermissionRule{.{
            .permission = @constCast(case.rule_permission),
            .pattern = @constCast(case.pattern),
            .action = case.action,
        }};
        try std.testing.expectEqual(
            case.expected,
            ruleDecisionForPermissionPattern(.{ .rules = &rules_buf }, case.permission, case.candidate, .none),
        );
    }
}

test "static command grammar is an explicit allowlist" {
    for ([_][]const u8{
        "git status --short",
        "printf 'safe value'",
        "printf ''",
        "tool foo/bar:baz,+qux=value%@host",
        "printf 'Grüße'",
    }) |command| {
        try std.testing.expect(isStaticCommand(command, false));
    }

    for ([_][]const u8{
        "",
        " leading",
        "trailing ",
        "FOO=bar command",
        "FOO='bar' command",
        "echo \"dynamic\"",
        "echo $HOME",
        "echo `pwd`",
        "echo ~",
        "echo [ab]",
        "echo #comment",
        "echo foo\\bar",
        "echo one && echo two",
        "echo one | cat",
        "echo one > out",
        "(echo one)",
        "echo one\necho two",
        "echo 'unterminated",
    }) |command| {
        try std.testing.expect(!isStaticCommand(command, false));
    }

    try std.testing.expect(isStaticCommand("git * --?", true));
    try std.testing.expect(!isStaticCommand("git * --?", false));
    try std.testing.expect(isStaticCommand("printf '*'", false));
}

test "generic wildcard matching remains total for maximum command-sized input" {
    const candidate = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(candidate);
    @memset(candidate, 'x');
    try std.testing.expect(wildcardMatch("*", candidate));
    try std.testing.expect(!wildcardMatch("?", candidate));
}

test "rulesDenyAllTargetsForPermission honors last matching overrides" {
    var later_allow_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("edit"), .pattern = @constCast("src/*"), .action = .allow },
    };
    try std.testing.expect(!rulesDenyAllTargetsForPermission(.{ .rules = &later_allow_rules }, "edit"));

    var later_deny_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("src/*"), .action = .allow },
        .{ .permission = @constCast("edit"), .pattern = @constCast("*"), .action = .deny },
    };
    try std.testing.expect(rulesDenyAllTargetsForPermission(.{ .rules = &later_deny_rules }, "edit"));

    var target_deny_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("src/*"), .action = .deny },
    };
    try std.testing.expect(!rulesDenyAllTargetsForPermission(.{ .rules = &target_deny_rules }, "edit"));
}

test "web_fetch permission target canonicalizes DNS and IPv6 authorities" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { arguments: []const u8, target: []const u8 }{
        .{ .arguments = "{\"url\":\"https://Example.COM./docs?q=1\",\"prompt\":\"extract\"}", .target = "domain:example.com" },
        .{ .arguments = "{\"url\":\"https://[2606:4700:4700::1111]/dns-query\",\"prompt\":\"extract\"}", .target = "domain:[2606:4700:4700::1111]" },
    };
    for (cases) |case| {
        const target = try permissionTargetForCall(arena, "/tmp/workspace", .{
            .id = "fetch",
            .name = "web_fetch",
            .arguments_json = case.arguments,
        }, .none);
        try std.testing.expectEqualStrings(case.target, target);
        try std.testing.expect(isCanonicalWebFetchDomainPattern(target));
    }
}

test "web_fetch rules authorize only the exact canonical domain target and count malformed rules" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const target = try permissionTargetForCall(arena, "/tmp/workspace", .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/docs\",\"prompt\":\"extract\"}",
    }, .none);

    var broad_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("url"), .pattern = @constCast("https://example.com/*"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:*"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:*.com"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.?om"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.com?"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("https://example.com/*"), .action = .allow },
    };
    const broad: types.PermissionRuleSet = .{ .rules = &broad_rules };
    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, broad, "/tmp/workspace", "web_fetch", target, .none));
    try std.testing.expectEqual(@as(usize, 6), webFetchRuleWarningCount(broad.rules));

    var exact_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:*.com"), .action = .allow },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.com"), .action = .allow },
    };
    const exact: types.PermissionRuleSet = .{ .rules = &exact_rules };
    try std.testing.expectEqual(RuleDecision.allow, try ruleDecisionFor(alloc, exact, "/tmp/workspace", "web_fetch", target, .none));
    try std.testing.expectEqual(@as(usize, 1), webFetchRuleWarningCount(exact.rules));
}

test "configured command rules match explicit environments by command" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("zig *"), .action = .allow },
    };
    const rules: types.PermissionRuleSet = .{ .rules = &rules_buf };

    const identity = try command_environment.permissionCommandIdentity(
        alloc,
        .{ .clean = "/bin/zsh" },
        "zig build test",
    );
    defer alloc.free(identity);
    const target = try std.fmt.allocPrint(alloc, "/tmp/workspace::{s}", .{identity});
    defer alloc.free(target);

    try std.testing.expectEqual(
        RuleDecision.allow,
        try ruleDecisionFor(alloc, rules, "/tmp/workspace", "run_command", target, .command_cwd),
    );
}

test "directory tree permission patterns match directory and descendants only" {
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("read"), .pattern = @constCast("/tmp/external/**"), .action = .allow },
    };
    const rules: types.PermissionRuleSet = .{ .rules = rules_buf[0..] };

    try std.testing.expectEqual(RuleDecision.allow, try ruleDecisionFor(std.testing.allocator, rules, "/tmp/workspace", "read_file", "/tmp/external", .path_existing));
    try std.testing.expectEqual(RuleDecision.allow, try ruleDecisionFor(std.testing.allocator, rules, "/tmp/workspace", "read_file", "/tmp/external/file.txt", .path_existing));
    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(std.testing.allocator, rules, "/tmp/workspace", "read_file", "/tmp/external-other/file.txt", .path_existing));
}

test "suggestedSessionGrants scopes command, workspace path, external tree, and unknown tools" {
    const alloc = std.testing.allocator;

    const command = try suggestedSessionGrants(alloc, "/tmp/workspace", "run_command", "/tmp/workspace::git status --short", .command_cwd);
    defer freeGrants(alloc, command);
    try std.testing.expectEqual(@as(usize, 1), command.len);
    try expectGrant(command[0], "bash", "git status --short");

    const cases = [_]struct { tool: []const u8, kind: PermissionTargetKind }{
        .{ .tool = "write_file", .kind = .path_create_parent },
        .{ .tool = "provider_list", .kind = .path_optional_existing },
    };
    for (cases) |case| {
        const grants = try suggestedSessionGrants(alloc, "/tmp/workspace", case.tool, "/tmp/workspace/src/main.zig", case.kind);
        defer freeGrants(alloc, grants);
        try std.testing.expectEqual(@as(usize, path_always_permissions.len), grants.len);
        for (path_always_permissions, 0..) |permission, i| {
            try expectGrant(grants[i], permission, "/tmp/workspace/**");
        }
    }

    const unknown = try suggestedSessionGrants(
        alloc,
        "/tmp/workspace",
        "unknown_tool",
        "/tmp/workspace/src",
        .none,
    );
    defer freeGrants(alloc, unknown);
    try std.testing.expectEqual(@as(usize, 1), unknown.len);
    try expectGrant(unknown[0], "unknown_tool", "/tmp/workspace/src");

    const external = try suggestedSessionGrants(alloc, "/tmp/workspace", "read_file", "/tmp/external/hosts", .path_existing);
    defer freeGrants(alloc, external);
    try std.testing.expectEqual(@as(usize, 1), external.len);
    try expectGrant(external[0], "read", "/tmp/external/**");
    try std.testing.expect(sessionGrantAllowed(external, "read_file", "/tmp/external"));
    try std.testing.expect(sessionGrantAllowed(external, "read_file", "/tmp/external/hosts"));
    try std.testing.expect(!sessionGrantAllowed(external, "read_file", "/tmp/external-other/hosts"));
}

fn testFileTargets(
    canonical_path: []const u8,
    external: bool,
    items: *[1]file_mutation_contract.EvaluatedPermissionTarget,
) file_mutation_contract.PolicyEvaluatedFileTargets {
    items.* = .{.{
        .kind = .target,
        .disposition = .target_entry,
        .path_end = canonical_path.len,
        .expected_identity = null,
        .rule = .ask,
        .session_grant_allowed = true,
    }};
    return .{
        .canonical_target_path = canonical_path,
        .anchor = .{
            .scope = if (external) .external else .workspace,
            .path_end = canonical_path.len,
            .identity = .{
                .device = 0,
                .inode = 0,
                .kind = .directory,
            },
            .relative_components = &.{},
        },
        .traversal_directories = &.{},
        .items = items,
        .prompt_required = true,
    };
}

fn deinitTestFileGrantOffer(
    alloc: std.mem.Allocator,
    offer: file_mutation_contract.FileGrantOffer,
) void {
    types.freePermissionGrantSlice(alloc, @constCast(offer.grants));
    switch (offer.scope) {
        .workspace_files => {},
        .external_tree => |root_tail| mem_utils.free(alloc, @constCast(root_tail)),
    }
}

fn checkStructuredFileGrantOfferAllocationFailures(
    alloc: std.mem.Allocator,
) !void {
    var items: [1]file_mutation_contract.EvaluatedPermissionTarget = undefined;
    const offer = try structuredFileGrantOffer(
        alloc,
        "/tmp/workspace",
        "write_file",
        testFileTargets("/tmp/workspace/src/main.zig", false, &items),
    );
    defer deinitTestFileGrantOffer(alloc, offer);
    try std.testing.expect(offer.scope == .workspace_files);
}

fn checkExternalStructuredFileGrantOfferAllocationFailures(
    alloc: std.mem.Allocator,
) !void {
    var items: [1]file_mutation_contract.EvaluatedPermissionTarget = undefined;
    const offer = try structuredFileGrantOffer(
        alloc,
        "/tmp/workspace",
        "edit_file",
        testFileTargets("/tmp/external/project/file.txt", true, &items),
    );
    defer deinitTestFileGrantOffer(alloc, offer);
    try std.testing.expectEqualStrings(
        "/tmp/external/project",
        offer.scope.external_tree,
    );
}

test "structured file grant offer cleans partial allocations" {
    const alloc = std.testing.allocator;
    var items: [1]file_mutation_contract.EvaluatedPermissionTarget = undefined;
    const offer = try structuredFileGrantOffer(
        alloc,
        "/tmp/workspace",
        "write_file",
        testFileTargets("/tmp/workspace/src/main.zig", false, &items),
    );
    defer deinitTestFileGrantOffer(alloc, offer);

    try std.testing.expect(offer.scope == .workspace_files);
    try std.testing.expectEqual(path_always_permissions.len, offer.grants.len);
    for (offer.grants) |grant| {
        try std.testing.expectEqualStrings("/tmp/workspace/**", grant.target_path);
    }

    try std.testing.checkAllAllocationFailures(
        alloc,
        checkStructuredFileGrantOfferAllocationFailures,
        .{},
    );
    try std.testing.checkAllAllocationFailures(
        alloc,
        checkExternalStructuredFileGrantOfferAllocationFailures,
        .{},
    );
}

test "structured file grant offer rejects understated scopes and wildcard-bearing literal roots" {
    var scope_items: [1]file_mutation_contract.EvaluatedPermissionTarget = undefined;
    try std.testing.expectError(
        error.UnsupportedFileGrantOffer,
        structuredFileGrantOffer(
            std.testing.allocator,
            "/tmp/workspace",
            "write_file",
            testFileTargets("/tmp/external/file.txt", false, &scope_items),
        ),
    );

    const Scope = enum { workspace, external };
    const tools = [_]struct {
        name: []const u8,
        basename: []const u8,
    }{
        .{ .name = "write_file", .basename = "write.txt" },
        .{ .name = "edit_file", .basename = "edit.txt" },
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_]u8{ '*', '?' }) |wildcard| {
        for ([_]Scope{ .workspace, .external }) |scope| {
            const external = scope == .external;
            const root_prefix = if (external) "external" else "workspace";
            const literal_root = try std.fmt.allocPrint(
                arena,
                "/tmp/{s}{c}literal",
                .{ root_prefix, wildcard },
            );
            const workspace_root = if (external) "/tmp/workspace" else literal_root;

            for (tools) |tool| {
                var items: [1]file_mutation_contract.EvaluatedPermissionTarget = undefined;
                const target_path = try std.fs.path.join(
                    arena,
                    &.{ literal_root, tool.basename },
                );
                try std.testing.expectError(
                    error.UnsupportedFileGrantOffer,
                    structuredFileGrantOffer(
                        arena,
                        workspace_root,
                        tool.name,
                        testFileTargets(target_path, external, &items),
                    ),
                );
            }
        }
    }
}

test "allowToolForSession and suggestedSessionGrants clean up all partial allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkAllowToolForSessionAllocFailures, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkSuggestedSessionGrantsAllocFailures, .{});
}

fn testWriteMutationInput(path: []const u8) file_mutation_contract.FileMutationInput {
    return .{ .write = .{
        .path = @constCast(path),
        .content = @constCast("x"),
    } };
}

fn testEditMutationInput(path: []const u8) file_mutation_contract.FileMutationInput {
    return .{ .edit = .{
        .path = @constCast(path),
        .hunks = .{ .single = .{ .old_string = @constCast("a"), .new_string = @constCast("b") } },
    } };
}

test "file target preparation owns a policy-neutral proof consumed by policy evaluation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/existing");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var prepared = switch (try prepareFileMutationTargets(
        alloc,
        workspace,
        testWriteMutationInput("existing/nested/file.txt"),
    )) {
        .target_resolution_failure => return error.TestUnexpectedResult,
        .prepared => |value| value,
    };
    defer prepared.deinit(alloc);

    try std.testing.expect(prepared.proofValid());
    try std.testing.expectEqualStrings(workspace, prepared.canonical_target_path[0..prepared.anchor.path_end]);
    try std.testing.expectEqual(@as(usize, 3), prepared.anchor.relative_components.len);
    try std.testing.expectEqual(@as(usize, 2), prepared.traversal_directories.len);
    try std.testing.expectEqual(@as(usize, 2), prepared.items.len);
    const canonical_ptr = prepared.canonical_target_path.ptr;

    const result = try evaluatePreparedFileMutationTargetsInScope(
        alloc,
        workspace_access.AccessScope.primaryOnly(workspace),
        .write,
        &prepared,
        .ask,
        .{},
        &.{},
        &.{},
    );
    var evaluated = switch (result) {
        .evaluated => |value| value,
        else => return error.TestUnexpectedResult,
    };
    defer evaluated.deinitOwned(alloc);

    try std.testing.expect(!prepared.owns_memory);
    try std.testing.expectEqual(canonical_ptr, evaluated.canonical_target_path.ptr);
    try std.testing.expect(evaluated.prompt_required);
    try std.testing.expect(evaluated.proofValid());
}

fn checkFileTargetPreparationAllocationFailures(alloc: std.mem.Allocator, workspace: []const u8) !void {
    var prepared = switch (try prepareFileMutationTargets(
        alloc,
        workspace,
        testWriteMutationInput("existing/nested/file.txt"),
    )) {
        .target_resolution_failure => return error.TestUnexpectedResult,
        .prepared => |value| value,
    };
    defer prepared.deinit(alloc);
}

test "file target preparation cleans every partial allocation failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/existing");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    try std.testing.checkAllAllocationFailures(
        alloc,
        checkFileTargetPreparationAllocationFailures,
        .{workspace},
    );
}

test "file target evaluator returns ordered complete workspace proof" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/existing");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const result = try evaluateFileMutationTargets(
        arena,
        workspace,
        testWriteMutationInput("existing/a/b/file.txt"),
        .ask,
        .{},
        &.{},
        &.{},
    );

    const evaluated = switch (result) {
        .evaluated => |value| value,
        else => return error.TestUnexpectedResult,
    };

    try std.testing.expectEqualStrings(workspace, evaluated.anchorPath());
    try std.testing.expectEqual(.workspace, evaluated.anchor.scope);
    try std.testing.expectEqual(.directory, evaluated.anchor.identity.kind);
    try std.testing.expect(evaluated.anchor.identity.inode != 0);
    try std.testing.expect(evaluated.anchor.identity.device != 0);
    try std.testing.expectEqual(@as(usize, 4), evaluated.anchor.relative_components.len);
    try std.testing.expectEqualStrings("existing", evaluated.component(evaluated.anchor.relative_components[0]));
    try std.testing.expectEqualStrings("a", evaluated.component(evaluated.anchor.relative_components[1]));
    try std.testing.expectEqualStrings("b", evaluated.component(evaluated.anchor.relative_components[2]));
    try std.testing.expectEqualStrings("file.txt", evaluated.component(evaluated.anchor.relative_components[3]));

    try std.testing.expectEqual(@as(usize, 3), evaluated.traversal_directories.len);
    try std.testing.expectEqual(@as(usize, 0), evaluated.traversal_directories[0].component_index);
    try std.testing.expectEqual(.directory, evaluated.traversal_directories[0].state.existing.kind);
    try std.testing.expect(evaluated.traversal_directories[0].state.existing.inode != evaluated.anchor.identity.inode);
    try std.testing.expectEqual(@as(usize, 2), evaluated.traversal_directories[1].state.create.permission_target_index);
    try std.testing.expectEqual(@as(usize, 1), evaluated.traversal_directories[2].state.create.permission_target_index);

    try std.testing.expectEqual(@as(usize, 3), evaluated.items.len);
    try std.testing.expectEqual(.target, evaluated.items[0].kind);
    try std.testing.expectEqual(.target_entry, evaluated.items[0].disposition);
    try std.testing.expect(evaluated.items[0].expected_identity == null);
    try std.testing.expectEqualStrings("existing/a/b/file.txt", evaluated.permissionPath(evaluated.items[0])[workspace.len + 1 ..]);
    try std.testing.expectEqual(.parent, evaluated.items[1].kind);
    try std.testing.expectEqual(.create_parent, evaluated.items[1].disposition);
    try std.testing.expectEqualStrings("existing/a/b", evaluated.permissionPath(evaluated.items[1])[workspace.len + 1 ..]);
    try std.testing.expectEqual(.parent, evaluated.items[2].kind);
    try std.testing.expectEqual(.create_parent, evaluated.items[2].disposition);
    try std.testing.expectEqualStrings("existing/a", evaluated.permissionPath(evaluated.items[2])[workspace.len + 1 ..]);
    try std.testing.expect(evaluated.prompt_required);
}

test "file target evaluator honors parent denies despite target asks and session grants" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/existing");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const grants = [_]types.PermissionGrant{.{
        .tool_name = @constCast("edit"),
        .target_path = @constCast("/**"),
    }};
    const cases = [_]struct { path: []const u8, target_index: usize }{
        .{ .path = "existing/a/b", .target_index = 1 },
        .{ .path = "existing/a", .target_index = 2 },
    };
    for (cases) |case| {
        for ([_][]const types.PermissionGrant{ &.{}, &grants }) |session_grants| {
            var rules = [_]types.PermissionRule{
                .{ .permission = @constCast("edit"), .pattern = @constCast("existing/a/b/file.txt"), .action = .ask },
                .{ .permission = @constCast("edit"), .pattern = @constCast(case.path), .action = .deny },
            };
            const result = try evaluateFileMutationTargets(
                arena,
                workspace,
                testWriteMutationInput("existing/a/b/file.txt"),
                .ask,
                .{ .rules = &rules },
                session_grants,
                &.{},
            );
            switch (result) {
                .policy_denied => |denied| try std.testing.expectEqual(case.target_index, denied.target_index),
                else => return error.TestUnexpectedResult,
            }
        }
    }
}

test "file target evaluator records existing traversal and target identities" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/existing/deeper");
    var file = try tmp.dir.createFile(io_mod.getIo(), "workspace/existing/deeper/file.txt", .{});
    file.close(io_mod.getIo());

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const expected_target = try std.fs.path.join(arena, &.{ workspace, "existing", "deeper", "file.txt" });
    const expected_target_stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), expected_target, .{ .follow_symlinks = false });

    const result = try evaluateFileMutationTargets(
        arena,
        workspace,
        testEditMutationInput("existing/deeper/file.txt"),
        .auto,
        .{},
        &.{},
        &.{},
    );
    const evaluated = switch (result) {
        .evaluated => |value| value,
        else => return error.TestUnexpectedResult,
    };

    try std.testing.expect(evaluated.prompt_required);
    try std.testing.expectEqual(@as(usize, 2), evaluated.traversal_directories.len);
    try std.testing.expectEqual(.directory, evaluated.traversal_directories[0].state.existing.kind);
    try std.testing.expectEqual(.directory, evaluated.traversal_directories[1].state.existing.kind);
    try std.testing.expectEqual(@as(usize, 2), evaluated.items.len);
    try std.testing.expectEqual(.file, evaluated.items[0].expected_identity.?.kind);
    try std.testing.expectEqual(@as(u64, @intCast(expected_target_stat.inode)), evaluated.items[0].expected_identity.?.inode);
    try std.testing.expectEqual(.existing_parent, evaluated.items[1].disposition);
    try std.testing.expectEqual(
        evaluated.traversal_directories[1].state.existing.inode,
        evaluated.items[1].expected_identity.?.inode,
    );
}

test "file target evaluator binds external anchors and prompts only without a covering grant" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    var file = try tmp.dir.createFile(io_mod.getIo(), "external/file.txt", .{});
    file.close(io_mod.getIo());

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const target = try std.fs.path.join(arena, &.{ external, "file.txt" });
    const grants = [_]types.PermissionGrant{.{
        .tool_name = @constCast("edit"),
        .target_path = @constCast("/**"),
    }};

    const granted_result = try evaluateFileMutationTargets(
        arena,
        workspace,
        testEditMutationInput(target),
        .ask,
        .{},
        &grants,
        &.{},
    );
    const granted = switch (granted_result) {
        .evaluated => |value| value,
        else => return error.TestUnexpectedResult,
    };

    try std.testing.expectEqual(.external, granted.anchor.scope);
    try std.testing.expectEqualStrings(external, granted.anchorPath());
    try std.testing.expectEqual(.directory, granted.anchor.identity.kind);
    try std.testing.expect(granted.anchor.identity.device != 0);
    try std.testing.expectEqual(@as(usize, 1), granted.anchor.relative_components.len);
    try std.testing.expectEqual(@as(usize, 0), granted.traversal_directories.len);
    try std.testing.expectEqual(@as(usize, 2), granted.items.len);
    try std.testing.expect(granted.items[0].session_grant_allowed);
    try std.testing.expect(granted.items[1].session_grant_allowed);
    try std.testing.expect(!granted.prompt_required);
    try std.testing.expectEqual(
        granted.anchor.identity.inode,
        granted.items[1].expected_identity.?.inode,
    );

    const new_target = try std.fs.path.join(arena, &.{ external, "new", "file.txt" });
    const uncovered_result = try evaluateFileMutationTargets(
        arena,
        workspace,
        testWriteMutationInput(new_target),
        .auto,
        .{},
        &.{},
        &.{},
    );
    const uncovered = switch (uncovered_result) {
        .evaluated => |value| value,
        else => return error.TestUnexpectedResult,
    };

    try std.testing.expectEqual(.external, uncovered.anchor.scope);
    try std.testing.expectEqualStrings(external, uncovered.anchorPath());
    try std.testing.expectEqual(@as(usize, 2), uncovered.anchor.relative_components.len);
    try std.testing.expectEqual(@as(usize, 1), uncovered.traversal_directories.len);
    try std.testing.expectEqual(@as(usize, 1), uncovered.traversal_directories[0].state.create.permission_target_index);
    try std.testing.expect(uncovered.prompt_required);
}

test "file target evaluator propagates only operational failures" {
    try std.testing.expectError(error.Canceled, normalizeFileTargetResolverError(error.Canceled));
    try std.testing.expectError(error.Unexpected, normalizeFileTargetResolverError(error.Unexpected));
    try std.testing.expectError(error.SystemResources, normalizeDirOpenError(error.SystemResources));
    try std.testing.expectError(error.ProcessFdQuotaExceeded, normalizeDirOpenError(error.ProcessFdQuotaExceeded));
    try std.testing.expectError(error.SystemFdQuotaExceeded, normalizeStatFileError(error.SystemFdQuotaExceeded));

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        evaluateFileMutationTargets(
            failing.allocator(),
            workspace,
            testWriteMutationInput("file.txt"),
            .auto,
            .{},
            &.{},
            &.{},
        ),
    );
    try std.testing.expect(failing.has_induced_failure);
}

test "read_file query target is the actual scoped workspace without a fabricated path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const query = types.ToolCall{ .id = "q", .name = "read_file", .arguments_json = "{\"query\":\"Where is the parser?\"}" };
    try std.testing.expectEqualStrings("/actual/workspace", try permissionTargetForCall(alloc, "/actual/workspace", query, .path_existing));
    const scope = workspace_access.AccessScope.primaryOnly("/scoped/workspace");
    try std.testing.expectEqualStrings("/scoped/workspace", try permissionTargetForCallInScope(alloc, scope, query, .path_existing));
    inline for (.{ "{\"query\":\"q\",\"path\":\"decoy\"}", "{\"query\":\"q\",\"start_line\":1}", "{\"query\":\"q\",\"line_count\":1}", "{\"query\":\" \"}", "{\"query\":false}" }) |json| {
        try std.testing.expectError(error.InvalidToolArguments, permissionTargetForCall(alloc, "/actual/workspace", .{ .id = "bad", .name = "read_file", .arguments_json = json }, .path_existing));
    }
    try std.testing.expectError(error.InvalidToolArguments, permissionTargetForCall(alloc, "/actual/workspace", .{ .id = "other", .name = "another_reader", .arguments_json = query.arguments_json }, .path_existing));
}

test "desktop permissions separate observation from input" {
    for ([_][]const u8{ "observe", "windows", "cursor", "view", "machines", "use" }) |action| {
        try std.testing.expectEqualStrings("desktop(observe)", desktopPermissionNameForAction(action));
    }
    for ([_][]const u8{ "focus", "launch", "click", "move", "drag", "mouse_down", "mouse_up", "scroll", "type", "set_value", "key", "hold_key", "wait" }) |action| {
        try std.testing.expectEqualStrings("desktop(input)", desktopPermissionNameForAction(action));
    }
}

test "desktop targets retain qualified app and window without filesystem normalization" {
    const alloc = std.testing.allocator;
    var targets = try desktopPermissionTargets(alloc, "buildbox/org.example.Editor", "Private document — draft");
    defer targets.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), targets.items.len);
    try std.testing.expectEqualStrings("app", targets.items[0].role);
    try std.testing.expectEqualStrings("buildbox/org.example.Editor", targets.items[0].path);
    try std.testing.expectEqualStrings("window_title", targets.items[1].role);
    try std.testing.expectEqualStrings("Private document — draft", targets.items[1].path);
    try std.testing.expectError(error.DesktopActionTargetRequired, permissionTargetForCall(alloc, "/workspace", .{
        .id = "desktop-batch",
        .name = "desktop",
        .arguments_json = "{\"app\":\"forged\",\"actions\":[{\"action\":\"observe\",\"machine\":\"buildbox\"}]}",
    }, .desktop));
}

test "desktop target validates only the machine scope and preserves opaque app identity" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "buildbox/org.example.Editor", "buildbox/path/to/app", "buildbox/*", "a/../editor", "abcdefghijklmnopqrstuvwxyz012345/editor" }) |qualified_app| {
        const target = try desktopPermissionTarget(alloc, qualified_app);
        defer alloc.free(target);
        try std.testing.expectEqualStrings(qualified_app, target);
    }
    for ([_][]const u8{ "", "org.example.Editor", "/editor", "buildbox/", "Buildbox/editor", "-buildbox/editor", "build_box/editor", "abcdefghijklmnopqrstuvwxyz0123456/editor" }) |invalid| {
        try std.testing.expectError(error.InvalidDesktopPermissionTarget, desktopPermissionTarget(alloc, invalid));
    }
}

test "desktop rules and session grants isolate paired machine app patterns and tool-wide rules cover each category" {
    const alloc = std.testing.allocator;
    var rules = try ownedRuleSet(alloc, "desktop(input)", "buildbox/org.example.*", .allow);
    defer rules.deinit(alloc);
    try std.testing.expectEqual(RuleDecision.allow, try ruleDecisionFor(alloc, rules, "/workspace", "desktop(input)", "buildbox/org.example.Editor", .desktop));
    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, rules, "/workspace", "desktop(observe)", "buildbox/org.example.Editor", .desktop));
    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, rules, "/workspace", "desktop(input)", "laptop/org.example.Editor", .desktop));
    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, rules, "/workspace", "desktop(input)", "Private document", .desktop));
    const grants = [_]types.PermissionGrant{.{ .tool_name = @constCast("desktop(input)"), .target_path = @constCast("buildbox/org.example.*") }};
    try std.testing.expect(sessionGrantAllowed(&grants, "desktop(input)", "buildbox/org.example.Editor"));
    try std.testing.expect(!sessionGrantAllowed(&grants, "desktop(observe)", "buildbox/org.example.Editor"));
    try std.testing.expect(!sessionGrantAllowed(&grants, "desktop(input)", "laptop/org.example.Editor"));
    const suggested = try suggestedSessionGrants(alloc, "/workspace", "desktop(input)", "buildbox/org.example.Editor", .desktop);
    defer freeGrants(alloc, suggested);
    try std.testing.expectEqual(@as(usize, 1), suggested.len);
    try expectGrant(suggested[0], "desktop(input)", "buildbox/org.example.Editor");

    var tool_wide = try ownedRuleSet(alloc, "desktop", "buildbox/*", .deny);
    defer tool_wide.deinit(alloc);
    for ([_][]const u8{ "desktop(observe)", "desktop(input)" }) |permission| {
        try std.testing.expectEqual(RuleDecision.deny, try ruleDecisionFor(alloc, tool_wide, "/workspace", permission, "buildbox/org.example.Editor", .desktop));
    }
}

test "read-only analysis tools use their own permission identity and honor configured policy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cases = [_]struct { name: []const u8, arguments: []const []const u8 }{
        .{ .name = "session_search", .arguments = &.{"{\"query\":\"prior decisions\"}"} },
        .{ .name = "architecture", .arguments = &.{
            "{\"query\":\"How does storage connect?\"}",
            "{\"query\":\"What changes?\",\"paths\":[\"src/api.zig\"],\"refresh\":true}",
        } },
        .{ .name = "ask_model", .arguments = &.{
            "{\"prompt\":\"summarize\",\"input\":{\"path\":\"/private/data\"}}",
            "{\"prompt\":\"classify\",\"input\":[true,null,42]}",
        } },
        .{ .name = "plan", .arguments = &.{ "{}", "{\"goal\":\"\"}", "{\"goal\":\"Inspect request ownership\"}" } },
    };
    for (cases) |case| {
        for (case.arguments) |json| {
            const call: types.ToolCall = .{ .id = "analysis", .name = case.name, .arguments_json = json };
            const target = try permissionTargetForCall(alloc, "/workspace", call, .none);
            try std.testing.expectEqualStrings(case.name, target);
            try std.testing.expectEqualStrings(case.name, permissionNameForTool(case.name));
            for ([_]types.PermissionAction{ .allow, .ask, .deny }) |action| {
                var rules = [_]types.PermissionRule{.{ .permission = @constCast(case.name), .pattern = @constCast("*"), .action = action }};
                const expected: RuleDecision = switch (action) {
                    .allow => .allow,
                    .ask => .ask,
                    .deny => .deny,
                };
                try std.testing.expectEqual(expected, try ruleDecisionFor(alloc, .{ .rules = &rules }, "/workspace", case.name, target, .none));
            }
        }
    }

    var architecture_deny = [_]types.PermissionRule{.{ .permission = @constCast("architecture"), .pattern = @constCast("*"), .action = .deny }};
    try std.testing.expectEqual(RuleDecision.none, try ruleDecisionFor(alloc, .{ .rules = &architecture_deny }, "/workspace", "read_file", "/workspace/src/api.zig", .path_existing));
}
