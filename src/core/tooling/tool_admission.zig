const std = @import("std");
const i18n = @import("../i18n/i18n.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const telemetry = @import("../telemetry/telemetry.zig");
const look_contracts = @import("../agent/runtime/look_contracts.zig");
const command_admission = @import("../permissions/command_admission.zig");
const command_environment = @import("../execution/command_environment.zig");
const command_effect = @import("../shell_command/command_effect.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const file_mutation = @import("file_mutation.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const image_attachments = @import("../images/image_attachments.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const diff_mod = @import("../output/diff.zig");
const pathing = @import("../workspace/pathing.zig");
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const terminal_contracts = @import("../terminal/contracts.zig");
const terminal_managed_observer = @import("../terminal/managed_observer.zig");
const permission_prompter = @import("../permissions/permission_prompter.zig");
const permission_request = @import("../permissions/permission_request.zig");
const permissions = @import("../permissions/permissions.zig");
const shell_resolver = @import("../terminal/shell_resolver.zig");
const tool_args = @import("tool_args.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_mcp_runtime = @import("tool_mcp_runtime.zig");
const tool_presentation = @import("tool_presentation.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../builtins/tools.zig")
else
    struct {};
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const current_branch = @import("../workspace/current_branch.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolPermissionDecision = types.ToolPermissionDecision;
const WorkerRuntime = worker_runtime.WorkerRuntime;

pub const HostSandboxDefault = enum {
    none,
    allow_sandboxed,
    prompt,
};

pub const SessionPermissionStateProvider = struct {
    context: *anyopaque,
    snapshot_fn: *const fn (
        context: *anyopaque,
        alloc: Allocator,
    ) anyerror!session_permission_state.State,

    pub fn snapshot(
        self: SessionPermissionStateProvider,
        alloc: Allocator,
    ) !session_permission_state.State {
        return self.snapshot_fn(self.context, alloc);
    }
};

/// Borrowed capabilities required for permission admission. The leaf never
/// owns, persists, or extends any referenced runtime state.
pub const Input = struct {
    telemetry_ctx: telemetry.Context = .{},
    audit: ?*PermissionAudit = null,
    locale: i18n.Locale = .en,
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    permission_review_turn: ?permission_auto_classifier.ReviewTurnContext = null,
    permission_grants: []const PermissionGrant,
    permission_rules: types.PermissionRuleSet,
    session_permission_state: ?*const session_permission_state.State = null,
    session_permission_state_provider: ?SessionPermissionStateProvider = null,
    /// Host-only logical read identity for review material, including deleted
    /// paths. Never populated from tool arguments; grants no filesystem access.
    host_read_target: ?[]const u8 = null,
    tool_registry: tool_dispatch.Registry,
    mcp_review_schema_json: ?[]const u8 = null,
    permission_prompter: ?permission_prompter.Prompter = null,
    advertised_dynamic_tool_names: []const []const u8,
    mcp_runtime: tool_mcp_runtime.RuntimeCapabilities,
    auto_classifier: permission_auto_classifier.Classifier = .disabled(),
    terminal_review_context: ?terminal_managed_observer.Context = null,
    host_sandbox_default: HostSandboxDefault = .none,
};

const PermissionAudit = struct {
    span: telemetry.Span,
    source: []const u8 = "routine",
    rule_id: ?u64 = null,
    decision: []const u8 = "hold",
    review_outcome: ?[]const u8 = null,

    fn initialize(self: *PermissionAudit, call: ToolCall, mode: PermissionMode) void {
        self.span.attr("reirin.permission.tool", call.name);
        self.span.attr("reirin.permission.mode", mode.id());
        self.span.content("reirin.permission.action", call.arguments_json);
        if (mode == .full_access) self.source = "full_access";
    }

    fn finish(self: *PermissionAudit) void {
        self.span.attr("reirin.permission.decision", self.decision);
        self.span.attr("reirin.permission.source", self.source);
        self.span.attr("reirin.permission.rule_id", self.rule_id);
        self.span.attr("reirin.permission.review_outcome", self.review_outcome);
        telemetry.count("reirin.permission.decisions", self.span.context(), 1, .{ .decision = self.decision, .source = self.source });
        self.span.end();
    }

    fn resolved(self: *PermissionAudit, outcome: command_admission.PermissionOutcome) void {
        self.decision = if (outcome.denial_reason == .review_caution or outcome.denial_reason == .review_evidence_incomplete or outcome.denial_reason == .review_unavailable)
            "hold"
        else if (outcome.decision == .permission_required)
            "ask"
        else if (outcome.decision.isDenied())
            "deny"
        else
            "allow";
        if (outcome.auto_review_result) |review| self.review_outcome = @tagName(review.decision);
        if (outcome.denial_reason == .review_evidence_incomplete) self.review_outcome = "incomplete";
        if (outcome.denial_reason == .review_unavailable) self.review_outcome = "unavailable";
        if (outcome.human_approval != .none or outcome.denial_reason == .user_denied) self.source = "user";
    }
};

fn auditSource(input: Input, source: []const u8) void {
    if (input.audit) |audit| {
        audit.source = source;
        audit.rule_id = null;
    }
}

fn auditedSessionDecision(audit: ?*PermissionAudit, state: session_permission_state.State, key: session_permission_state.RuleKey) session_permission_state.StateDecision {
    const rule = session_permission_state.matchingRule(state, key) orelse return .unresolved;
    if (audit) |record| {
        record.source = "session_rule";
        record.rule_id = rule.id.value;
    }
    return switch (rule.decision) {
        .allow => .allow,
        .deny => .deny,
    };
}

fn registeredTool(input: Input, name: []const u8) ?*const tool_dispatch.Tool {
    return input.tool_registry.lookup(name);
}

fn accessScope(input: Input) workspace_access.AccessScope {
    return input.access_scope orelse workspace_access.AccessScope.primaryOnly(input.workspace_root);
}

fn permissionTargetKind(registry: tool_dispatch.Registry, name: []const u8) permissions.PermissionTargetKind {
    return if (registry.lookup(name)) |tool| tool.permission_target_kind else .none;
}

fn toolHasPermissionContract(input: Input, name: []const u8) bool {
    return registeredTool(input, name) != null;
}

fn toolRequiresApproval(input: Input, name: []const u8) bool {
    return if (registeredTool(input, name)) |spec| spec.requires_approval else false;
}

fn registeredTerminalCallReadsOnly(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !bool {
    const tool = registeredTool(input, call.name) orelse return false;
    if (tool.executor_kind != .terminal) return false;
    const tool_input = try decodeValidRegisteredInput(input, arena, tool, call) orelse return false;
    defer tool_input.deinit(arena);
    return tool.reads_only_fn(tool_input);
}

/// Decodes and validates a registered call's input, or null when the
/// arguments are invalid (dispatch reports that failure itself).
fn decodeValidRegisteredInput(
    input: Input,
    arena: Allocator,
    tool: *const tool_dispatch.Tool,
    call: ToolCall,
) !?tool_dispatch.ToolInput {
    const decode_ctx = tool_dispatch.DispatchContext{
        .allocator = arena,
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
    };
    const decoded = try tool.decode(decode_ctx, call.arguments_json);
    switch (decoded) {
        .failure => |reason| {
            mem_utils.free(arena, reason);
            return null;
        },
        .input => |tool_input| {
            if (tool.validate) |validate| {
                if (try validate(decode_ctx, tool_input)) |reason| {
                    mem_utils.free(arena, reason);
                    tool_input.deinit(arena);
                    return null;
                }
            }
            return tool_input;
        },
    }
}

/// True for tools whose read-only inputs need no approval (e.g. shinu
/// list/log) when this call's decoded input is read-only.
fn readOnlyInputSkipsApproval(input: Input, arena: Allocator, call: ToolCall) !bool {
    const tool = registeredTool(input, call.name) orelse return false;
    if (!tool.approval_skips_read_only_input) return false;
    const tool_input = try decodeValidRegisteredInput(input, arena, tool, call) orelse return false;
    defer tool_input.deinit(arena);
    return tool.reads_only_fn(tool_input) and !tool.irreversible_fn(tool_input);
}

/// Absolute local file this call writes (e.g. shinu pull `local`), if any.
fn localWritePathForCall(input: Input, arena: Allocator, call: ToolCall) !?[]const u8 {
    const tool = registeredTool(input, call.name) orelse return null;
    const local_write_path = tool.local_write_path_fn orelse return null;
    const tool_input = try decodeValidRegisteredInput(input, arena, tool, call) orelse return null;
    defer tool_input.deinit(arena);
    return local_write_path(arena, input.workspace_root, tool_input);
}

fn toolApprovalPolicy(input: Input, name: []const u8) tool_dispatch.ApprovalPolicy {
    return if (registeredTool(input, name)) |spec| spec.approval_policy else .standard;
}

pub fn callUsesCommandAuthority(
    registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
) !bool {
    if (call.native != null or std.mem.eql(u8, call.name, "shell_wait")) return false;
    const tool = registry.lookup(call.name) orelse return false;
    if (tool.executor_kind == .run_command) return true;
    const expected_action = tool.captured_command_action orelse return false;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const action = tool_args.optionalStringArg(args, "action") orelse
        (if (args.get("command") != null and args.get("session_id") == null) "run" else return false);
    return std.mem.eql(u8, action, expected_action);
}

fn isRunCommandCall(input: Input, arena: Allocator, call: ToolCall) !bool {
    return callUsesCommandAuthority(input.tool_registry, arena, call);
}

fn permissionNameForCall(input: Input, arena: Allocator, call: ToolCall) ![]const u8 {
    const command_call = try isRunCommandCall(input, arena, call);
    if (command_call) return "run_command";
    return if (std.mem.eql(u8, call.name, "shell") or std.mem.eql(u8, call.name, "shell_wait")) "terminal" else call.name;
}

fn permissionTargetKindForCall(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !permissions.PermissionTargetKind {
    if (std.mem.eql(u8, call.name, "shell_wait")) return .none;
    return if (try isRunCommandCall(input, arena, call))
        .command_cwd
    else
        permissionTargetKind(input.tool_registry, call.name);
}

fn isIsolatedFileInspectionCall(input: Input, call: ToolCall) bool {
    if (input.host_read_target != null) return false;
    if (!std.mem.eql(u8, call.name, "read_file") and
        !std.mem.eql(u8, call.name, "glob_files") and
        !std.mem.eql(u8, call.name, "grep_files"))
    {
        return false;
    }
    if (registeredTool(input, call.name)) |tool| {
        if (tool.executor_kind == .host) return false;
    }
    return true;
}

fn isProtectedHarnessPath(input: Input, arena: Allocator, resolved_target: []const u8) !bool {
    return pathing.isProtectedHarnessPath(arena, input.workspace_root, resolved_target);
}

fn resolveLexicalCandidatePath(arena: Allocator, base_dir: []const u8, raw_path: []const u8) !?[]const u8 {
    const trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.mem.eql(u8, trimmed, "~")) {
        const home = io_mod.getenv("HOME") orelse io_mod.getenv("USERPROFILE") orelse return null;
        if (home.len == 0) return null;
        return try std.fs.path.resolve(arena, &.{home});
    }
    if (std.mem.startsWith(u8, trimmed, "~/") or std.mem.startsWith(u8, trimmed, "~\\")) {
        const home = io_mod.getenv("HOME") orelse io_mod.getenv("USERPROFILE") orelse return null;
        if (home.len == 0) return null;
        return try std.fs.path.resolve(arena, &.{ home, trimmed[2..] });
    }
    if (std.fs.path.isAbsolute(trimmed)) {
        return try std.fs.path.resolve(arena, &.{trimmed});
    }
    if (base_dir.len == 0) return null;
    return try std.fs.path.resolve(arena, &.{ base_dir, trimmed });
}

fn literalGlobPrefix(pattern: []const u8) []const u8 {
    for (pattern, 0..) |ch, idx| {
        switch (ch) {
            '*', '?', '[', '{' => return pattern[0..idx],
            else => {},
        }
    }
    return pattern;
}

fn isolatedHarnessFileToolFailurePrecheck(input: Input, arena: Allocator, call: ToolCall) !?[]const u8 {
    if (!isIsolatedFileInspectionCall(input, call)) return null;
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const base_root = accessScope(input).primary_directory;
    var effective_search_base = base_root;
    if (tool_args.optionalStringArg(args, "path")) |path_arg| {
        if (try resolveLexicalCandidatePath(arena, base_root, path_arg)) |resolved| {
            if (try isProtectedHarnessPath(input, arena, resolved)) {
                return try std.fmt.allocPrint(arena, "Access denied for isolated runtime path: {s}", .{path_arg});
            }
            effective_search_base = resolved;
        }
    }
    if (std.mem.eql(u8, call.name, "glob_files")) {
        if (tool_args.optionalStringArg(args, "pattern")) |pattern_arg| {
            const prefix = literalGlobPrefix(pattern_arg);
            if (prefix.len > 0) {
                if (try resolveLexicalCandidatePath(arena, effective_search_base, prefix)) |resolved_pat| {
                    if (try isProtectedHarnessPath(input, arena, resolved_pat)) {
                        return try std.fmt.allocPrint(arena, "Access denied for isolated runtime path: {s}", .{pattern_arg});
                    }
                }
            }
        }
    } else if (std.mem.eql(u8, call.name, "grep_files")) {
        if (tool_args.optionalStringArg(args, "include")) |include_arg| {
            const prefix = literalGlobPrefix(include_arg);
            if (prefix.len > 0) {
                if (try resolveLexicalCandidatePath(arena, effective_search_base, prefix)) |resolved_inc| {
                    if (try isProtectedHarnessPath(input, arena, resolved_inc)) {
                        return try std.fmt.allocPrint(arena, "Access denied for isolated runtime path: {s}", .{include_arg});
                    }
                }
            }
        }
    }
    return null;
}

fn isolatedHarnessFileToolFailureForTargets(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
) !?[]const u8 {
    if (!isIsolatedFileInspectionCall(input, call)) return null;
    for (targets) |target| {
        if (try isProtectedHarnessPath(input, arena, target.path)) {
            return try std.fmt.allocPrint(arena, "Access denied for isolated runtime path: {s}", .{target.path});
        }
    }
    return null;
}

fn registeredWebSearchTarget(input: Input, name: []const u8) ?[]const u8 {
    const spec = registeredTool(input, name) orelse return null;
    if (spec.executor_kind != .web_search) return null;
    return spec.name;
}

pub const FileMutationPreflight = union(enum) {
    allowed: file_mutation_contract.FileExecutionAuthorization,
    prompt: file_mutation_contract.FileExecutionAuthorization,
    permission_required: file_mutation_contract.FileExecutionAuthorization,
    policy_denied,
    tool_failure: []const u8,
};

pub const FileMutationPreflightRequest = struct {
    telemetry_ctx: telemetry.Context = .{},
    audit: ?*PermissionAudit = null,
    tool_registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    permission_rules: types.PermissionRuleSet,
    session_grants: []const PermissionGrant = &.{},
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant = &.{},
    can_prompt: bool,
    session_permission_state: ?*const session_permission_state.State = null,
    prepare_permission_identity: bool = false,
};

pub const FileMutationPreparationRequest = struct {
    telemetry_ctx: telemetry.Context = .{},
    tool_registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
};

pub const PreparedFileMutationCall = struct {
    call_id: []u8,
    arguments_hash: types.ContentHash,
    workspace_root: []u8,
    input: file_mutation_contract.FileMutationInput,
    targets: file_mutation_contract.ResolvedFileMutationTargets,
    workspace_root_owned: bool = true,
    call_id_owned: bool = true,
    input_owned: bool = true,

    pub fn targetPath(self: PreparedFileMutationCall) []const u8 {
        return self.targets.canonical_target_path;
    }

    pub fn externalActionIdentity(
        self: PreparedFileMutationCall,
    ) ?FileMutationActionIdentity {
        if (self.targets.anchor.scope != .external) return null;
        return FileMutationActionIdentity.init(
            self.targets.canonical_target_path,
            self.input,
        );
    }

    pub fn deinit(self: *PreparedFileMutationCall, alloc: Allocator) void {
        if (self.input_owned) {
            self.input.deinit(alloc);
            self.input_owned = false;
        }
        self.targets.deinit(alloc);
        if (self.call_id_owned) {
            mem_utils.free(alloc, self.call_id);
            self.call_id_owned = false;
        }
        if (self.workspace_root_owned) {
            mem_utils.free(alloc, self.workspace_root);
            self.workspace_root_owned = false;
        }
    }

    fn takeInput(self: *PreparedFileMutationCall) file_mutation_contract.FileMutationInput {
        std.debug.assert(self.input_owned);
        self.input_owned = false;
        return self.input;
    }

    fn takeTargets(self: *PreparedFileMutationCall) file_mutation_contract.ResolvedFileMutationTargets {
        std.debug.assert(self.targets.owns_memory);
        const targets = self.targets;
        self.targets.relinquish();
        return targets;
    }
};

/// Canonical, provider-call-ID-independent identity for one external file
/// mutation request. The fixed-size value is safe to retain for one agent turn
/// without retaining decoded tool inputs or filesystem proof allocations.
pub const FileMutationActionIdentity = struct {
    kind: file_mutation_contract.Kind,
    target_hash: types.ContentHash,
    first_argument_hash: types.ContentHash,
    second_argument_hash: types.ContentHash,

    fn init(
        canonical_target_path: []const u8,
        input: file_mutation_contract.FileMutationInput,
    ) FileMutationActionIdentity {
        var identity: FileMutationActionIdentity = .{
            .kind = std.meta.activeTag(input),
            .target_hash = hashIdentityField(canonical_target_path),
            .first_argument_hash = undefined,
            .second_argument_hash = undefined,
        };
        switch (input) {
            .write => |write| {
                identity.first_argument_hash = hashIdentityField(write.content);
                identity.second_argument_hash = hashIdentityField(
                    "write-file-no-second-argument",
                );
            },
            .edit => |edit| {
                const hunks = edit.edits();
                if (hunks.len == 1) {
                    identity.first_argument_hash = hashIdentityField(hunks[0].old_string);
                    identity.second_argument_hash = hashIdentityField(hunks[0].new_string);
                } else {
                    identity.first_argument_hash = hashEditHunks(hunks, "old_string");
                    identity.second_argument_hash = hashEditHunks(hunks, "new_string");
                }
            },
        }
        return identity;
    }

    pub fn eql(
        a: FileMutationActionIdentity,
        b: FileMutationActionIdentity,
    ) bool {
        return std.meta.eql(a, b);
    }
};

fn hashIdentityField(value: []const u8) types.ContentHash {
    var digest: types.ContentHash = undefined;
    std.crypto.hash.sha2.Sha256.hash(value, &digest, .{});
    return digest;
}

fn hashEditHunks(hunks: []const file_mutation_contract.EditHunk, comptime field: []const u8) types.ContentHash {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("edit-file-batch\x00" ++ field);
    for (hunks) |hunk| {
        const text = @field(hunk, field);
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, text.len, .little);
        hasher.update(&len);
        hasher.update(text);
    }
    return hasher.finalResult();
}

pub const FileMutationPreparation = union(enum) {
    prepared: PreparedFileMutationCall,
    tool_failure: []const u8,
    /// The name matches the file-mutation contract but the registered tool is
    /// a host-supplied executor (e.g. an embedder's own `write_file`), so the
    /// builtin mutation contract does not apply and the caller must fall back
    /// to ordinary dispatch.
    not_file_mutation,
};

const FileMutationDecodeResult = union(enum) {
    input: file_mutation_contract.FileMutationInput,
    failure: []const u8,
    /// Registered, but executed by the host rather than the builtin file
    /// mutation implementation.
    not_file_mutation,
};

fn decodeFileMutationInput(
    arena: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) !FileMutationDecodeResult {
    const tool = registry.lookup(call.name) orelse return .{
        .failure = try arena.dupe(
            u8,
            "file mutation tool is not registered",
        ),
    };
    const kind: file_mutation_contract.Kind = switch (tool.executor_kind) {
        .write_file => .write,
        .edit_file => .edit,
        // A host tool may reuse the reserved names; it is not the builtin
        // mutation, so the contract steps aside instead of failing the call.
        .host => return .not_file_mutation,
        else => return .{ .failure = try arena.dupe(
            u8,
            "unsupported file mutation tool",
        ) },
    };
    const take_input = tool.take_file_mutation_input_fn orelse return .{
        .failure = try arena.dupe(
            u8,
            "file mutation tool registration is missing canonical input ownership",
        ),
    };

    const decode_ctx = tool_dispatch.DispatchContext{ .allocator = arena };
    const decoded = try tool.decode(decode_ctx, call.arguments_json);
    return switch (decoded) {
        .failure => |reason| .{ .failure = reason },
        .input => |tool_input| blk: {
            var tool_input_owned = true;
            defer if (tool_input_owned) tool_input.deinit(arena);
            if (tool.validate) |validate| {
                if (try validate(decode_ctx, tool_input)) |reason| {
                    break :blk .{ .failure = reason };
                }
            }
            var input = take_input(tool_input, arena);
            tool_input_owned = false;
            if (std.meta.activeTag(input) != kind) {
                input.deinit(arena);
                break :blk .{ .failure = try arena.dupe(
                    u8,
                    "file mutation tool registration returned mismatched input kind",
                ) };
            }
            break :blk .{ .input = input };
        },
    };
}

pub fn prepareFileMutationCall(
    alloc: Allocator,
    call: ToolCall,
    request: FileMutationPreparationRequest,
) !FileMutationPreparation {
    var input = switch (try decodeFileMutationInput(
        alloc,
        request.tool_registry,
        call,
    )) {
        .failure => |reason| return .{ .tool_failure = reason },
        .not_file_mutation => return .not_file_mutation,
        .input => |value| value,
    };
    var input_owned = true;
    defer if (input_owned) input.deinit(alloc);

    var targets = switch (try permissions.prepareFileMutationTargets(
        alloc,
        request.workspace_root,
        input,
    )) {
        .target_resolution_failure => |failure| return .{ .tool_failure = try std.fmt.allocPrint(
            alloc,
            "file mutation target resolution failed: {s}",
            .{@tagName(failure)},
        ) },
        .prepared => |value| value,
    };
    errdefer targets.deinit(alloc);

    const workspace_root = try mem_utils.dupe(alloc, request.workspace_root);
    errdefer mem_utils.free(alloc, workspace_root);
    const call_id = try mem_utils.dupe(alloc, call.id);
    var arguments_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    arguments_hasher.update(call.arguments_json);
    input_owned = false;
    return .{ .prepared = .{
        .call_id = call_id,
        .arguments_hash = arguments_hasher.finalResult(),
        .workspace_root = workspace_root,
        .input = input,
        .targets = targets,
    } };
}

pub fn preflightPreparedFileMutation(
    arena: Allocator,
    call: ToolCall,
    prepared: *PreparedFileMutationCall,
    request: FileMutationPreflightRequest,
) !FileMutationPreflight {
    defer prepared.deinit(arena);

    const expected_kind: file_mutation_contract.Kind =
        if (std.mem.eql(u8, call.name, "write_file"))
            .write
        else if (std.mem.eql(u8, call.name, "edit_file"))
            .edit
        else
            return .{ .tool_failure = "prepared file mutation no longer matches tool call" };
    if (std.meta.activeTag(prepared.input) != expected_kind or
        !std.mem.eql(u8, prepared.call_id, call.id) or
        !std.mem.eql(u8, prepared.workspace_root, request.workspace_root))
    {
        return .{ .tool_failure = "prepared file mutation no longer matches tool call" };
    }
    var arguments_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    arguments_hasher.update(call.arguments_json);
    if (!std.mem.eql(u8, &prepared.arguments_hash, &arguments_hasher.finalResult())) {
        return .{ .tool_failure = "prepared file mutation no longer matches tool call" };
    }

    var input = prepared.takeInput();
    var input_owned = true;
    defer if (input_owned) input.deinit(arena);
    var targets = prepared.takeTargets();

    const policy_result = if (request.permission_mode == .full_access)
        try permissions.authorizePreparedFileMutationTargets(arena, &targets)
    else
        try permissions.evaluatePreparedFileMutationTargetsInScope(
            arena,
            request.access_scope orelse workspace_access.AccessScope.primaryOnly(request.workspace_root),
            expected_kind,
            &targets,
            request.permission_mode,
            request.permission_rules,
            request.session_grants,
            request.local_grants,
        );
    var policy_targets = switch (policy_result) {
        .target_resolution_failure => |failure| {
            return .{ .tool_failure = try std.fmt.allocPrint(
                arena,
                "file mutation target resolution failed: {s}",
                .{@tagName(failure)},
            ) };
        },
        .policy_denied => {
            if (request.audit) |audit| audit.source = "config";
            return .policy_denied;
        },
        .evaluated => |evaluated| evaluated,
    };
    if (request.permission_mode != .full_access) {
        for (policy_targets.items) |target| {
            if (request.audit) |audit| {
                if (target.session_grant_allowed) {
                    audit.source = "session_rule";
                } else if (target.rule != .none) audit.source = "config";
            }
        }
    }
    var policy_targets_owned = true;
    defer if (policy_targets_owned) policy_targets.deinitOwned(arena);

    const edit_prompt_required = policy_targets.prompt_required;
    const read_rule = if (request.permission_mode != .full_access and policy_targets.items[0].expected_identity != null)
        try permissions.ruleDecisionFor(
            arena,
            request.permission_rules,
            request.workspace_root,
            "read_file",
            policy_targets.canonical_target_path,
            permissionTargetKind(request.tool_registry, "read_file"),
        )
    else
        .none;
    const external_target = policy_targets.anchor.scope == .external;
    const read_granted = (read_rule == .ask or (expected_kind == .edit and external_target and read_rule == .none)) and
        (permissions.sessionGrantAllowed(request.session_grants, "read_file", policy_targets.canonical_target_path) or
            permissions.sessionGrantAllowed(request.local_grants, "read_file", policy_targets.canonical_target_path));
    const equality_prompt_required = read_rule == .deny or (read_rule == .ask and !read_granted);

    var authorization: file_mutation_contract.FileExecutionAuthorization = .{
        .input = input,
        .policy_targets = policy_targets,
        .read_disclosure_required = equality_prompt_required,
        .edit_context_allowed = expected_kind == .edit and !equality_prompt_required and
            (!external_target or request.permission_mode == .full_access or read_rule == .allow or read_granted),
    };
    const state_may_decide = if (request.session_permission_state) |state|
        state.rules.items.len > 0
    else
        false;
    if (!edit_prompt_required and
        !equality_prompt_required and
        !state_may_decide and
        !request.prepare_permission_identity)
    {
        input_owned = false;
        policy_targets_owned = false;
        return .{ .allowed = authorization };
    }
    if (!request.can_prompt and edit_prompt_required and equality_prompt_required) {
        input_owned = false;
        policy_targets_owned = false;
        return .{ .permission_required = authorization };
    }

    authorization.prepared = switch (try file_mutation.prepareResolvedTarget(
        arena,
        call,
        input,
        policy_targets,
    )) {
        .semantic_failure => |reason| return .{ .tool_failure = reason },
        .prepared => |value| value,
    };
    if (request.session_permission_state) |state| {
        const key = permissionStateKeyForPreparedFileMutation(
            arena,
            authorization.prepared.?,
        ) catch |err| switch (err) {
            error.InvalidPermissionIdentity => null,
            else => return err,
        };
        if (key) |resolved_key| switch (auditedSessionDecision(request.audit, state.*, resolved_key)) {
            .deny => return .policy_denied,
            .allow => {
                input_owned = false;
                policy_targets_owned = false;
                return .{ .allowed = authorization };
            },
            .unresolved => {},
        };
    }
    const prompt_required = if (file_mutation_contract.preparedMutationIsNoop(
        authorization.prepared.?,
    ))
        equality_prompt_required
    else
        edit_prompt_required;
    if (!prompt_required or request.prepare_permission_identity) {
        input_owned = false;
        policy_targets_owned = false;
        return .{ .allowed = authorization };
    }
    authorization.approval_intent = if (file_mutation_contract.preparedMutationIsNoop(
        authorization.prepared.?,
    ))
        .equality_disclosure
    else
        .mutation;
    if (!request.can_prompt) {
        input_owned = false;
        policy_targets_owned = false;
        return .{ .permission_required = authorization };
    }
    authorization.grant_offer = permissions.structuredFileGrantOffer(
        arena,
        request.workspace_root,
        call.name,
        policy_targets,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedFileGrantOffer,
        error.ScopeProjectionTooLarge,
        => return .{ .tool_failure = "file mutation permission scope could not be represented safely" },
    };
    input_owned = false;
    policy_targets_owned = false;
    return .{ .prompt = authorization };
}

pub fn preflightFileMutation(
    arena: Allocator,
    call: ToolCall,
    request: FileMutationPreflightRequest,
) !FileMutationPreflight {
    var prepared = switch (try prepareFileMutationCall(arena, call, .{
        .tool_registry = request.tool_registry,
        .workspace_root = request.workspace_root,
    })) {
        .tool_failure => |reason| return .{ .tool_failure = reason },
        // The preflight contract only exists for the builtin file mutations;
        // a host tool that reused the name cannot be preflighted through it.
        .not_file_mutation => return .{ .tool_failure = "file mutation preflight is unavailable for host tools" },
        .prepared => |value| value,
    };
    defer prepared.deinit(arena);
    return preflightPreparedFileMutation(arena, call, &prepared, request);
}

const FileMutationAdmission = union(enum) {
    resolved: command_admission.PermissionOutcome,
    prompt: struct {
        authorization: file_mutation_contract.FileExecutionAuthorization,
    },
};

fn fileMutationTargetsContainConfiguredAsk(
    targets: file_mutation_contract.PolicyEvaluatedFileTargets,
) bool {
    for (targets.items) |target| {
        if (target.rule == .ask and !target.session_grant_allowed) return true;
    }
    return false;
}

fn fileMutationAuthorizationMayUseAutoReview(
    authorization: file_mutation_contract.FileExecutionAuthorization,
) bool {
    if (authorization.prepared == null) return false;
    const intent = authorization.approval_intent orelse return false;
    return intent == .mutation and
        !fileMutationTargetsContainConfiguredAsk(authorization.policy_targets);
}

fn fileMutationAuthorizationMayBypassAutoReview(
    input: Input,
    authorization: file_mutation_contract.FileExecutionAuthorization,
) bool {
    const prepared = authorization.prepared orelse return false;
    const intent = authorization.approval_intent orelse return false;
    const target_path = authorization.policy_targets.canonical_target_path;
    const target_is_reversible = accessScope(input).contains(target_path) or
        std.meta.activeTag(prepared.preimage) == .absent;
    return intent == .mutation and
        !authorization.read_disclosure_required and
        target_is_reversible and
        !sensitiveAutoWriteTarget(target_path) and
        !fileMutationTargetsContainConfiguredAsk(authorization.policy_targets);
}

fn sensitiveAutoWriteTarget(path: []const u8) bool {
    return pathContainsComponentSequence(path, &.{ ".git", "hooks" }) or
        pathContainsComponentSequence(path, &.{ ".git", "config" }) or
        pathContainsComponentSequence(path, &.{ ".git", "config.worktree" }) or
        pathContainsComponentSequence(path, &.{ ".ssh", "authorized_keys" }) or
        pathContainsComponentSequence(path, &.{ ".ssh", "config" }) or
        pathContainsComponentSequence(path, &.{ "Library", "LaunchAgents" }) or
        pathContainsComponentSequence(path, &.{ "Library", "LaunchDaemons" }) or
        pathContainsComponentSequence(path, &.{ ".config", "autostart" }) or
        pathContainsComponentSequence(path, &.{ ".config", "fish", "config.fish" }) or
        pathContainsComponentSequence(path, &.{".zshrc"}) or
        pathContainsComponentSequence(path, &.{".bashrc"}) or
        pathContainsComponentSequence(path, &.{".bash_profile"}) or
        pathContainsComponentSequence(path, &.{".profile"});
}

fn pathContainsComponentSequence(
    path: []const u8,
    expected: []const []const u8,
) bool {
    var matched: usize = 0;
    var index: usize = 0;
    while (index < path.len) {
        while (index < path.len and std.fs.path.isSep(path[index])) : (index += 1) {}
        const start = index;
        while (index < path.len and !std.fs.path.isSep(path[index])) : (index += 1) {}
        if (start == index) break;
        const component = path[start..index];
        if (std.mem.eql(u8, component, expected[matched])) {
            matched += 1;
            if (matched == expected.len) return true;
        } else {
            matched = if (std.mem.eql(u8, component, expected[0])) 1 else 0;
        }
    }
    return false;
}

fn fileMutationPermissionTargets(
    arena: Allocator,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
) ![]permissions.PermissionCallTarget {
    const targets = try arena.alloc(
        permissions.PermissionCallTarget,
        policy_targets.items.len,
    );
    for (policy_targets.items, 0..) |item, index| {
        targets[index] = .{
            .role = @tagName(item.kind),
            .path = try arena.dupe(
                u8,
                policy_targets.permissionPath(item),
            ),
        };
    }
    return targets;
}

fn reviewRequestForCall(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
    is_dynamic_tool: bool,
    file_authorization: ?file_mutation_contract.FileExecutionAuthorization,
) !permission_auto_classifier.ReviewRequest {
    const action: permission_auto_classifier.Action =
        if (file_authorization) |authorization| blk: {
            const prepared = authorization.prepared orelse
                return error.FileMutationNotPrepared;
            break :blk .{ .file_mutation = .{
                .tool_name = call.name,
                .display_path = prepared.display_path,
                .preimage = switch (prepared.preimage) {
                    .absent => .absent,
                    .present => .present,
                },
                .additions = prepared.review.additions,
                .deletions = prepared.review.deletions,
                .review = prepared.review,
            } };
        } else if (try isRunCommandCall(input, arena, call)) blk: {
            const command = try runCommandContext(input, arena, call);
            break :blk .{ .command = .{
                .command = command.command,
                .resolved_cwd = command.resolved_cwd,
                .background = command.execution_mode == .detached,
                .target_os = command.target_os,
            } };
        } else if (try isShellInputCall(input, arena, call)) blk: {
            break :blk .{ .shell_input = .{
                .arguments_json = call.arguments_json,
                .receiver = try shellInputReceiver(input, arena, call),
            } };
        } else blk: {
            break :blk .{ .tool = .{
                .tool_name = call.name,
                .arguments_json = call.arguments_json,
                .schema_json = if (is_dynamic_tool) input.mcp_review_schema_json else null,
                .schema_required = is_dynamic_tool,
            } };
        };
    var review_turn = input.permission_review_turn orelse
        return error.PermissionReviewContextUnavailable;
    const prior_tool_results = try permission_auto_classifier.selectPriorToolResults(
        arena,
        review_turn.current_turn_untrusted_messages,
        review_turn.target_call_id,
    );
    review_turn.current_turn_untrusted_messages = &.{};
    return .{
        .review_turn = review_turn,
        .proven_bindings = try provenBindingsForAction(arena, action),
        .prior_tool_results = prior_tool_results,
        .targets = targets,
        .action = action,
    };
}

fn isShellInputCall(input: Input, arena: Allocator, call: ToolCall) !bool {
    const tool = registeredTool(input, call.name) orelse return false;
    if (!std.mem.eql(u8, call.name, "shell") or tool.executor_kind != .terminal) return false;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const action = tool_args.optionalStringArg(args, "action") orelse
        (if (args.get("session_id") != null and args.get("stop") == null) "interact" else "");
    if (!std.mem.eql(u8, action, "interact")) return false;
    const chars = tool_args.optionalStringArg(args, "chars") orelse return false;
    return chars.len > 0;
}

fn shellInputReceiver(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !?permission_auto_classifier.ShellInputReceiver {
    var context = input.terminal_review_context orelse return null;
    context.alloc = arena;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const session_id = try tool_args.requiredStringArg(args, "session_id");
    const snapshot = terminal_managed_observer.inspectInput(context, session_id) catch |err| {
        if (err == error.OutOfMemory or err == error.Cancelled) return err;
        telemetry.event(.warn, "permission", "shell_input_review_receiver_unavailable", input.telemetry_ctx, "call_id={s} session_id={s} reason={s}", .{ call.id, session_id, @errorName(err) });
        return null;
    };
    // The request borrows these owned slices for the admission arena's lifetime.
    return .{
        .session_id = snapshot.session_id,
        .launch_command = snapshot.launch_command,
        .cwd = snapshot.cwd,
        .screen = snapshot.screen,
    };
}

fn provenBindingsForAction(
    arena: Allocator,
    action: permission_auto_classifier.Action,
) !permission_auto_classifier.ProvenBindings {
    const command = switch (action) {
        .command => |value| value,
        .file_mutation, .tool, .shell_input => return .{},
    };
    const expected = try directGitPushBranch(arena, command.command) orelse
        return .{};
    const branch = try current_branch.read(arena, command.resolved_cwd) orelse
        return .{};
    return if (std.mem.eql(u8, expected, branch))
        .{ .current_branch = branch }
    else
        .{};
}

fn directGitPushBranch(
    arena: Allocator,
    command: []const u8,
) Allocator.Error!?[]const u8 {
    if (command_lex.unsafe_compound_indicator(command)) return null;
    var argv = command_lex.tokenize_argv(arena, command) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer argv.deinit(arena);
    if (argv.tokens.len < 4 or
        !std.mem.eql(u8, argv.tokens[0].value, "git") or
        !std.mem.eql(u8, argv.tokens[1].value, "push"))
    {
        return null;
    }
    for (argv.tokens) |token| {
        if (!token.quoted and (command_lex.redirection_kind(token.value) != null or
            std.mem.eql(u8, token.value, "|") or
            std.mem.eql(u8, token.value, "||") or
            std.mem.eql(u8, token.value, "&&") or
            std.mem.eql(u8, token.value, ";") or
            std.mem.eql(u8, token.value, "&"))) return null;
    }
    const branch = argv.tokens[argv.tokens.len - 1];
    if (branch.value.len == 0 or branch.value[0] == '-' or
        std.mem.eql(u8, branch.value, "HEAD") or
        !literalShellToken(branch.raw))
    {
        return null;
    }
    return try mem_utils.dupe(arena, branch.value);
}

fn literalShellToken(raw: []const u8) bool {
    var in_single = false;
    var in_double = false;
    var escaped = false;
    for (raw) |byte| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (byte == '\\' and !in_single) {
            escaped = true;
            continue;
        }
        if (byte == '\'' and !in_double) {
            in_single = !in_single;
            continue;
        }
        if (byte == '"' and !in_single) {
            in_double = !in_double;
            continue;
        }
        if (in_single) continue;
        if (byte == '$' or byte == '`') return false;
        if (!in_double and (byte == '*' or byte == '?' or byte == '[' or
            byte == '~')) return false;
    }
    return !escaped and !in_single and !in_double;
}

test "direct git push branch proof accepts only explicit literal operands" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "feature/media-ui",
        (try directGitPushBranch(
            arena,
            "git push origin feature/media-ui",
        )).?,
    );
    try std.testing.expectEqualStrings(
        "feature/media-ui",
        (try directGitPushBranch(
            arena,
            "git push origin 'feature/media-ui'",
        )).?,
    );
    for ([_][]const u8{
        "rtk git push origin feature/media-ui",
        "git push origin HEAD",
        "git push origin $BRANCH",
        "git push origin \"${BRANCH}\"",
        "git push origin `current-branch`",
        "git push origin $(current-branch)",
        "git push origin feature/*",
        "git push origin feature/media-ui && printf done",
    }) |command| {
        try std.testing.expect(try directGitPushBranch(arena, command) == null);
    }
}

/// An unavailable or invalid automatic review never executes anything. It is
/// returned to the primary model as neutral advisory unavailability.
fn traceReviewerUnavailable(
    ctx: telemetry.Context,
    call: ToolCall,
    failure: permission_auto_classifier.InvalidReason,
) void {
    telemetry.event(.warn, "permission", "auto_review_result", ctx, "tool_name={s} decision=unavailable fallback_reason={s} recovery=agent_replan execution_started=false call_id={s}", .{ call.name, @tagName(failure), call.id });
}

fn reviewerUnavailableOutcome(
    input: Input,
    call: ToolCall,
    failure: permission_auto_classifier.InvalidReason,
) command_admission.PermissionOutcome {
    traceReviewerUnavailable(input.telemetry_ctx, call, failure);
    return .{
        .decision = .deny,
        .denial_reason = .review_unavailable,
        .auto_review_failure = failure,
    };
}

/// Reduces advisory review into exact execution or a model-visible hold.
fn nonAllowAutoReviewOutcome(
    review: permission_auto_classifier.ParseOutcome,
) ?command_admission.PermissionOutcome {
    if (review == .evidence_incomplete) {
        return .{
            .decision = .deny,
            .denial_reason = .review_evidence_incomplete,
        };
    }
    return switch (permission_auto_classifier.hostDisposition(review)) {
        .clear => null,
        .unavailable => switch (review) {
            .invalid => |failure| .{
                .decision = .deny,
                .denial_reason = .review_unavailable,
                .auto_review_failure = failure,
            },
            .valid, .evidence_incomplete => unreachable,
        },
        .caution => switch (review) {
            .valid => |result| .{
                .decision = .deny,
                .denial_reason = .review_caution,
                .auto_review_result = result,
            },
            .evidence_incomplete, .invalid => unreachable,
        },
    };
}

fn automaticReviewOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
    is_dynamic_tool: bool,
    file_authorization: ?file_mutation_contract.FileExecutionAuthorization,
) !command_admission.PermissionOutcome {
    auditSource(input, "review");
    if (!input.auto_classifier.enabled()) {
        return reviewerUnavailableOutcome(input, call, .reviewer_unconfigured);
    }
    const review_turn = input.permission_review_turn orelse
        return reviewerUnavailableOutcome(input, call, .invalid_context);
    if (!review_turn.review_attempt_available) {
        telemetry.event(.warn, "permission", "auto_review_budget_exhausted", input.telemetry_ctx, "tool_name={s} call_id={s} execution_started=false", .{ call.name, call.id });
        return reviewerUnavailableOutcome(input, call, .turn_review_budget_exhausted);
    }

    const request = try reviewRequestForCall(
        input,
        arena,
        call,
        targets,
        is_dynamic_tool,
        file_authorization,
    );
    const review = try runAutomaticReview(input, arena, call, request);
    if (nonAllowAutoReviewOutcome(review)) |blocked| return blocked;
    var outcome = if (file_authorization) |authorization|
        command_admission.PermissionOutcome{
            .decision = .once,
            .execution_authority = .{
                .file_mutation = authorization,
            },
        }
    else
        try permissionOutcomeForDecision(
            input,
            arena,
            call,
            .once,
            .auto_classifier,
        );
    outcome.auto_review_result = review.valid;
    return outcome;
}

fn runAutomaticReview(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    request: permission_auto_classifier.ReviewRequest,
) !permission_auto_classifier.ParseOutcome {
    var span = telemetry.startSpan("reirin.permission_review", input.telemetry_ctx, .client);
    defer span.end();
    span.attr("reirin.review.attempt", @as(usize, 1));
    var traced_request = request;
    traced_request.telemetry_ctx = span.context();
    const started_ms = io_mod.milliTimestamp();
    telemetry.event(.info, "permission", "auto_review_start", span.context(), "tool_name={s} action_kind={s} call_id={s}", .{ call.name, @tagName(std.meta.activeTag(request.action)), call.id });
    const review = input.auto_classifier.review(arena, traced_request) catch |err| {
        span.fail(@errorName(err));
        span.attr("reirin.review.decision", @errorName(err));
        telemetry.event(.err, "permission", "auto_review_result", span.context(), "tool_name={s} decision=cancelled_or_error fallback_reason={s} elapsed_ms={d} execution_started=false call_id={s}", .{ call.name, @errorName(err), io_mod.milliTimestamp() - started_ms, call.id });
        return err;
    };
    span.attr("reirin.review.decision", switch (review) {
        .valid => |result| @tagName(result.decision),
        .evidence_incomplete => "incomplete",
        .invalid => "unavailable",
    });
    switch (review) {
        .valid => |result| telemetry.event(.info, "permission", "auto_review_result", span.context(), "tool_name={s} decision={s} fallback_reason=none elapsed_ms={d} execution_started=false call_id={s}", .{ call.name, @tagName(result.decision), io_mod.milliTimestamp() - started_ms, call.id }),
        .evidence_incomplete => telemetry.event(.warn, "permission", "auto_review_result", span.context(), "tool_name={s} decision=held fallback_reason=review_evidence_incomplete recovery=agent_replan elapsed_ms={d} execution_started=false call_id={s}", .{ call.name, io_mod.milliTimestamp() - started_ms, call.id }),
        .invalid => |reason| telemetry.event(.warn, "permission", "auto_review_result", span.context(), "tool_name={s} decision=unavailable fallback_reason={s} recovery=agent_replan elapsed_ms={d} execution_started=false call_id={s}", .{ call.name, @tagName(reason), io_mod.milliTimestamp() - started_ms, call.id }),
    }
    return review;
}

/// An exact ordinary read may run early only if the normal policy would
/// authorize it without any prompt, automatic review, or retained grant.
/// Any malformed input, policy lookup error, or uncertain authority denies.
pub fn allowsSpeculation(input: Input, arena: Allocator, call: ToolCall, permission_mode: PermissionMode, local_grants: []const PermissionGrant, mcp_read_only: bool) bool {
    if (call.native != null or call.provider_result != null) return false;
    if (registeredTool(input, call.name)) |tool| {
        if (!tool.speculation_eligible or tool.provider_executed or tool.take_file_mutation_input_fn != null or tool.local_write_path_fn != null) return false;
    } else if (!mcp_read_only or !isAvailableDynamicTool(input, call.name)) return false;
    if (isDesktopBatch(input, call) or (isRunCommandCall(input, arena, call) catch return false)) return false;
    var isolated = input;
    isolated.audit = null;
    isolated.permission_prompter = null;
    var snapshot: ?session_permission_state.State = null;
    defer if (snapshot) |*state| state.deinit(arena);
    if (permission_mode != .full_access and isolated.session_permission_state == null) {
        if (isolated.session_permission_state_provider) |provider| {
            snapshot = provider.snapshot(arena) catch return false;
            isolated.session_permission_state = &snapshot.?;
        }
    }
    const outcome = requestPermissionOutcomeResolved(isolated, arena, call, permission_mode, local_grants, .settled_only) catch return false;
    return outcome.tool_failure == null and outcome.decision == .once and outcome.execution_authority != null;
}

const PermissionAdmission = enum { interactive, settled_only };

fn resolveOrdinaryPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
    is_dynamic_tool: bool,
    permission_mode: PermissionMode,
    admission: PermissionAdmission,
) !command_admission.PermissionOutcome {
    const command_call = try isRunCommandCall(input, arena, call);
    if (command_call) {
        const default_outcome = try defaultRunCommandPermissionOutcome(
            input,
            arena,
            call,
            permission_mode,
        );
        if (default_outcome.execution_authority != null) return default_outcome;
    }
    if (toolApprovalPolicy(input, call.name) == .ask_only) {
        return if (permission_mode == .auto)
            ordinaryPermissionOutcome(.once)
        else
            .{ .decision = .permission_required };
    }
    if (permission_mode == .auto and
        !command_call and
        !is_dynamic_tool and
        try registeredTerminalCallReadsOnly(input, arena, call))
    {
        return ordinaryPermissionOutcome(.once);
    }
    if (!command_call and !is_dynamic_tool and try readOnlyInputSkipsApproval(input, arena, call)) {
        return ordinaryPermissionOutcome(.once);
    }
    if (!command_call and !toolRequiresApproval(input, call.name) and !is_dynamic_tool) {
        return ordinaryPermissionOutcome(.once);
    }

    if (admission == .settled_only) return .{ .decision = .permission_required };

    if (permission_mode == .auto) {
        if (command_call) {
            const command = try runCommandContext(input, arena, call);
            if (command.execution_mode == .captured and
                try command_effect.knownReversibleAutoCommand(
                    arena,
                    command.command,
                    false,
                ))
            {
                return shellPermissionOutcome(
                    command,
                    .once,
                    .auto_mode,
                );
            }
        }
        return automaticReviewOutcome(
            input,
            arena,
            call,
            targets,
            is_dynamic_tool,
            null,
        );
    }

    return .{ .decision = .permission_required };
}

fn resolveFileMutationAdmission(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !FileMutationAdmission {
    return resolveFileMutationPreflightAdmission(
        input,
        arena,
        call,
        permission_mode,
        try preflightFileMutation(
            arena,
            call,
            fileMutationPreflightRequest(input, permission_mode, local_grants),
        ),
    );
}

fn resolvePreparedFileMutationAdmission(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    prepared: *PreparedFileMutationCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !FileMutationAdmission {
    return resolveFileMutationPreflightAdmission(
        input,
        arena,
        call,
        permission_mode,
        try preflightPreparedFileMutation(
            arena,
            call,
            prepared,
            fileMutationPreflightRequest(input, permission_mode, local_grants),
        ),
    );
}

fn fileMutationPreflightRequest(
    input: Input,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) FileMutationPreflightRequest {
    return .{
        .telemetry_ctx = input.telemetry_ctx,
        .audit = input.audit,
        .tool_registry = input.tool_registry,
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
        .permission_rules = input.permission_rules,
        .session_grants = input.permission_grants,
        .permission_mode = permission_mode,
        .local_grants = local_grants,
        .can_prompt = input.permission_prompter != null or permission_mode == .auto,
        .session_permission_state = input.session_permission_state,
    };
}

fn resolveFileMutationPreflightAdmission(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    preflight: FileMutationPreflight,
) !FileMutationAdmission {
    return switch (preflight) {
        .tool_failure => |reason| .{ .resolved = .{ .tool_failure = reason } },
        .policy_denied => .{ .resolved = .{ .decision = .policy_denied } },
        .allowed => |authorization| .{ .resolved = .{
            .decision = .once,
            .execution_authority = .{ .file_mutation = authorization },
        } },
        .permission_required, .prompt => |authorization| blk: {
            if (permission_mode == .auto and
                fileMutationAuthorizationMayBypassAutoReview(input, authorization))
            {
                auditSource(input, "routine");
                break :blk .{ .resolved = .{
                    .decision = .once,
                    .execution_authority = .{ .file_mutation = authorization },
                } };
            }
            if (permission_mode == .auto and
                fileMutationAuthorizationMayUseAutoReview(authorization))
            {
                const targets = try fileMutationPermissionTargets(
                    arena,
                    authorization.policy_targets,
                );
                break :blk .{ .resolved = try automaticReviewOutcome(
                    input,
                    arena,
                    call,
                    targets,
                    false,
                    authorization,
                ) };
            }
            break :blk .{ .prompt = .{
                .authorization = authorization,
            } };
        },
    };
}

/// Host-resolved metadata for one already-decoded desktop action. `action_json`
/// is the exact single action object, never the batch or an agent response.
pub const DesktopActionPermissionRequest = struct {
    telemetry_ctx: telemetry.Context = .{},
    call_id: []const u8,
    action_json: []const u8,
    /// Authenticated `<machine>/<app>` target supplied by the runtime.
    app: []const u8,
    window_title: []const u8,
};

fn desktopActionPermissionCall(arena: Allocator, request: DesktopActionPermissionRequest) !ToolCall {
    const args = try tool_args.parseToolArgsObject(arena, request.action_json);
    const action = try tool_args.requiredStringArg(args, "action");
    if (args.contains("actions")) return error.InvalidToolArguments;
    return .{
        .id = request.call_id,
        .name = permissions.desktopPermissionNameForAction(action),
        .arguments_json = request.action_json,
    };
}

/// Authorizes only this unchanged action and authenticated machine/app target.
/// The caller must invoke this immediately before EVERY action, halt on denial/failure,
/// and never reuse an allowance for another action in the same batch. All
/// returned allocations belong to `arena`. Pass the current combined session
/// grants in `local_grants`, as for requestPermissionOutcome. On `.always`,
/// install a non-persistent grant using desktopPermissionNameForAction and
/// desktopPermissionTarget; neither the title nor the whole batch is a grant.
pub fn requestDesktopActionPermissionOutcome(input: Input, arena: Allocator, request: DesktopActionPermissionRequest, permission_mode: PermissionMode, local_grants: []const PermissionGrant) !command_admission.PermissionOutcome {
    const call: ToolCall = .{ .id = request.call_id, .name = "desktop", .arguments_json = request.action_json };
    var parent = input;
    if (!std.mem.allEqual(u8, &request.telemetry_ctx.trace_id, 0)) parent.telemetry_ctx = request.telemetry_ctx;
    var audit: PermissionAudit = .{ .span = telemetry.startSpan("reirin.permission", parent.telemetry_ctx, .internal) };
    audit.initialize(call, permission_mode);
    defer audit.finish();
    var traced = parent;
    traced.audit = &audit;
    traced.telemetry_ctx = audit.span.context();
    const outcome = requestDesktopActionPermissionOutcomeInner(traced, arena, request, permission_mode, local_grants) catch |err| {
        audit.span.fail(@errorName(err));
        return err;
    };
    audit.resolved(outcome);
    return outcome;
}

fn requestDesktopActionPermissionOutcomeInner(
    input: Input,
    arena: Allocator,
    request: DesktopActionPermissionRequest,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !command_admission.PermissionOutcome {
    const call = try desktopActionPermissionCall(arena, request);
    if (permission_mode == .full_access) return ordinaryPermissionOutcome(.once);
    var targets = try permissions.desktopPermissionTargets(arena, request.app, request.window_title);
    defer targets.deinit(arena);
    if (input.session_permission_state == null) {
        if (input.session_permission_state_provider) |provider| {
            var snapshot = try provider.snapshot(arena);
            defer snapshot.deinit(arena);
            var resolved = input;
            resolved.session_permission_state = &snapshot;
            resolved.session_permission_state_provider = null;
            return desktopActionPermissionOutcomeResolved(resolved, arena, call, targets.items, permission_mode, local_grants);
        }
    }
    return desktopActionPermissionOutcomeResolved(input, arena, call, targets.items, permission_mode, local_grants);
}

/// Rechecks current policy after a blocking desktop approval or review, without
/// prompting or reviewing again. `previous_outcome` must belong to this exact,
/// unchanged request; the caller retains both until synchronous delivery. Pass
/// freshly resolved mode/rules/grants. A live saved-state provider, when present,
/// replaces any earlier borrowed state snapshot. Full access still bypasses
/// policy; otherwise current denies override all prior approval provenance.
pub fn revalidateDesktopActionPermissionOutcome(input: Input, arena: Allocator, request: DesktopActionPermissionRequest, permission_mode: PermissionMode, local_grants: []const PermissionGrant, previous_outcome: command_admission.PermissionOutcome) !command_admission.PermissionOutcome {
    const call: ToolCall = .{ .id = request.call_id, .name = "desktop", .arguments_json = request.action_json };
    var audit: PermissionAudit = .{ .span = telemetry.startSpan("reirin.permission", input.telemetry_ctx, .internal) };
    audit.initialize(call, permission_mode);
    defer audit.finish();
    var traced = input;
    traced.audit = &audit;
    traced.telemetry_ctx = audit.span.context();
    const outcome = revalidateDesktopActionPermissionOutcomeInner(traced, arena, request, permission_mode, local_grants, previous_outcome) catch |err| {
        audit.span.fail(@errorName(err));
        return err;
    };
    audit.resolved(outcome);
    return outcome;
}

fn revalidateDesktopActionPermissionOutcomeInner(
    input: Input,
    arena: Allocator,
    request: DesktopActionPermissionRequest,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
    previous_outcome: command_admission.PermissionOutcome,
) !command_admission.PermissionOutcome {
    if (previous_outcome.tool_failure != null or previous_outcome.decision.isDenied()) return previous_outcome;
    const call = try desktopActionPermissionCall(arena, request);
    if (permission_mode == .full_access) return previous_outcome;
    var targets = try permissions.desktopPermissionTargets(arena, request.app, request.window_title);
    defer targets.deinit(arena);
    if (input.session_permission_state_provider) |provider| {
        var snapshot = try provider.snapshot(arena);
        defer snapshot.deinit(arena);
        var resolved = input;
        resolved.session_permission_state = &snapshot;
        resolved.session_permission_state_provider = null;
        return revalidateDesktopActionPermissionOutcomeResolved(resolved, arena, call, targets.items, permission_mode, local_grants, previous_outcome);
    }
    return revalidateDesktopActionPermissionOutcomeResolved(input, arena, call, targets.items, permission_mode, local_grants, previous_outcome);
}

fn revalidateDesktopActionPermissionOutcomeResolved(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
    previous_outcome: command_admission.PermissionOutcome,
) !command_admission.PermissionOutcome {
    const rule = switch (try desktopActionPolicy(input, arena, call, targets, local_grants)) {
        .allowed => return previous_outcome,
        .denied => return .{ .decision = .policy_denied, .denial_reason = .policy_denied },
        .unresolved => |decision| decision,
    };
    if (previous_outcome.human_approval != .none) return previous_outcome;
    if (permission_mode == .auto and rule != .ask) {
        if (previous_outcome.auto_review_result) |review| {
            if (review.decision == .clear) return previous_outcome;
        }
    }
    return .{
        .decision = .permission_required,
        .denial_reason = .permission_required,
        .requirement = if (rule == .ask) .configured_rule else .approval_required,
    };
}

fn desktopActionPermissionOutcomeResolved(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !command_admission.PermissionOutcome {
    const rule = switch (try desktopActionPolicy(input, arena, call, targets, local_grants)) {
        .allowed => return ordinaryPermissionOutcome(.once),
        .denied => return .{ .decision = .policy_denied, .denial_reason = .policy_denied },
        .unresolved => |decision| decision,
    };
    const target = targets[0].path;
    if (permission_mode == .auto and rule != .ask) {
        var review_input = input;
        if (review_input.permission_review_turn) |*turn| {
            // Preserve host provenance, but send only this exact action, not
            // the batch (which may contain actions not yet admitted).
            const pending = try arena.alloc(ToolCall, 1);
            pending[0] = call;
            turn.pending_assistant = .{ .role = .assistant, .tool_calls = pending };
            turn.target_call_id = call.id;
        }
        return automaticReviewOutcome(review_input, arena, call, targets, false, null);
    }
    const requirement: command_admission.PermissionRequirement = if (rule == .ask) .configured_rule else .approval_required;
    const unavailable: command_admission.PermissionOutcome = .{
        .decision = .permission_required,
        .denial_reason = .permission_required,
        .requirement = requirement,
    };
    const prompter = input.permission_prompter orelse return unavailable;
    const raw_label = try std.fmt.allocPrint(arena, "{s} {s} — {s}", .{ call.name, target, targets[1].path });
    const label = try text_utils.encodeTerminalSafeInline(arena, raw_label, diff_mod.max_encoded_label_bytes);
    const preview = try text_utils.encodeTerminalSafe(arena, call.arguments_json, permission_request.max_tool_arguments_preview_bytes);
    const grant_offer = try permissions.suggestedSessionGrants(arena, input.workspace_root, call.name, target, .desktop);
    // The Always choice describes exactly the grant this offer installs.
    std.debug.assert(grant_offer.len == 1 and std.mem.eql(u8, grant_offer[0].tool_name, call.name));
    const grant_target = try text_utils.encodeTerminalSafeInline(arena, grant_offer[0].target_path, permission_request.max_desktop_grant_target_bytes);
    var response = prompter.request(std.heap.c_allocator, .{
        .telemetry_ctx = input.telemetry_ctx,
        .label = label.bytes,
        .tool_arguments_preview = preview.bytes,
        .desktop = .{
            .access = if (std.mem.eql(u8, call.name, "desktop(observe)")) .observe else .input,
            .grant_target = grant_target.bytes,
        },
        .amendment_allowed = false,
    }, call, null, grant_offer) catch |err| switch (err) {
        error.PermissionPromptUnavailable => return unavailable,
        else => return err,
    };
    defer response.deinit();
    auditSource(input, "user");
    return permissionOutcomeForResponse(input, arena, call, &response, if (response.decision == .always) .interactive_always else .interactive_once);
}

const DesktopActionPolicy = union(enum) {
    allowed,
    denied,
    unresolved: permissions.RuleDecision,
};

fn desktopActionPolicy(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
    local_grants: []const PermissionGrant,
) !DesktopActionPolicy {
    // Titles are evidence only: rule patterns and Always grants match machine/app.
    const target = targets[0].path;
    const rule = try permissions.ruleDecisionFor(arena, input.permission_rules, input.workspace_root, call.name, target, .desktop);
    if (rule == .deny) {
        auditSource(input, "config");
        return .denied;
    }
    if (input.session_permission_state) |state| {
        const key = structuredToolPermissionStateKey(arena, call, targets) catch |err| switch (err) {
            error.InvalidPermissionIdentity => null,
            else => return err,
        };
        if (key) |exact_key| switch (auditedSessionDecision(input.audit, state.*, exact_key)) {
            .deny => return .denied,
            .allow => return .allowed,
            .unresolved => {},
        };
    }
    if (rule == .allow or permissions.sessionGrantAllowed(local_grants, call.name, target)) {
        auditSource(input, if (rule == .allow) "config" else "session_rule");
        return .allowed;
    }
    if (rule == .ask) auditSource(input, "config");
    return .{ .unresolved = rule };
}

fn structuredToolPermissionStateKey(
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
) !session_permission_state.RuleKey {
    var canonical: std.Io.Writer.Allocating = .init(arena);
    defer mem_utils.deinitWriter(&canonical);
    try session_permission_state.writeIdentityField(&canonical.writer, "reirin-permission-state-v1");
    try session_permission_state.writeIdentityField(&canonical.writer, call.name);
    try session_permission_state.writeIdentityField(&canonical.writer, call.arguments_json);
    for (targets) |target| {
        try session_permission_state.writeIdentityField(&canonical.writer, target.role);
        try session_permission_state.writeIdentityField(&canonical.writer, target.path);
    }
    return session_permission_state.RuleKey.init(.structured_tool, try canonical.toOwnedSlice());
}

fn isDesktopBatch(input: Input, call: ToolCall) bool {
    const tool = registeredTool(input, call.name) orelse return false;
    return std.mem.eql(u8, call.name, "desktop") and tool.permission_target_kind == .desktop;
}

pub fn requestPermissionOutcome(input: Input, arena: Allocator, call: ToolCall, permission_mode: PermissionMode, local_grants: []const PermissionGrant) !command_admission.PermissionOutcome {
    var audit: PermissionAudit = .{ .span = telemetry.startSpan("reirin.permission", input.telemetry_ctx, .internal) };
    audit.initialize(call, permission_mode);
    defer audit.finish();
    var traced = input;
    traced.audit = &audit;
    traced.telemetry_ctx = audit.span.context();
    const outcome = requestPermissionOutcomeInner(traced, arena, call, permission_mode, local_grants) catch |err| {
        audit.span.fail(@errorName(err));
        return err;
    };
    audit.resolved(outcome);
    return outcome;
}

fn requestPermissionOutcomeInner(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !command_admission.PermissionOutcome {
    if (input.session_permission_state == null) {
        if (input.session_permission_state_provider) |provider| {
            var snapshot = try provider.snapshot(arena);
            defer snapshot.deinit(arena);
            var resolved = input;
            resolved.session_permission_state = &snapshot;
            resolved.session_permission_state_provider = null;
            return requestPermissionOutcomeResolved(
                resolved,
                arena,
                call,
                permission_mode,
                local_grants,
                .interactive,
            );
        }
    }
    return requestPermissionOutcomeResolved(
        input,
        arena,
        call,
        permission_mode,
        local_grants,
        .interactive,
    );
}

fn requestPermissionOutcomeResolved(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
    admission: PermissionAdmission,
) !command_admission.PermissionOutcome {
    // Turn control has no external effect or user permission target.
    // Its capability is enforced by projection and execution.
    if (registeredTool(input, call.name)) |tool| {
        if (tool.executor_kind == .finish) return ordinaryPermissionOutcome(.once);
    }
    // Desktop's mandatory runtime adapter admits each action immediately before
    // execution. This is dispatch deferral, never an approval of the batch.
    if (call.native != null or isDesktopBatch(input, call)) return ordinaryPermissionOutcome(.once);
    if (file_mutation_contract.isToolName(call.name) and
        // A host tool that reuses a reserved name executes through the host
        // executor, not the builtin file mutation, so it follows the ordinary
        // registered-tool permission path. A missing registry entry keeps the
        // contract's own failure handling.
        (input.tool_registry.lookup(call.name) == null or
            input.tool_registry.lookup(call.name).?.executor_kind != .host))
    {
        return requestFileMutationPermissionOutcome(
            input,
            arena,
            call,
            permission_mode,
            local_grants,
        );
    }
    const is_mcp_tool = isAvailableDynamicTool(input, call.name);
    const command_call = try isRunCommandCall(input, arena, call);
    if (!toolHasPermissionContract(input, call.name) and
        !is_mcp_tool and
        !command_call)
    {
        return ordinaryPermissionOutcome(.once);
    }
    const permission_name = try permissionNameForCall(input, arena, call);
    const target_kind = try permissionTargetKindForCall(input, arena, call);
    if (try isolatedHarnessFileToolFailurePrecheck(input, arena, call)) |isolated_failure| {
        auditSource(input, "config");
        return .{ .tool_failure = isolated_failure };
    }
    var targets = permissionTargetsForCall(input, arena, call) catch |err| {
        if (try permissionTargetResolutionFailureMessage(arena, call, err)) |failure| {
            return .{ .tool_failure = failure };
        }
        return err;
    };
    defer targets.deinit(arena);
    if (try isolatedHarnessFileToolFailureForTargets(input, arena, call, targets.items)) |isolated_failure| {
        auditSource(input, "config");
        return .{ .tool_failure = isolated_failure };
    }
    const look_path_authority = lookPathExecutionAuthority(
        arena,
        call,
        targets.items,
    ) catch |err| switch (err) {
        error.InvalidToolArguments => return .{
            .tool_failure = "look paths must reference regular files.",
        },
        else => return err,
    };
    const policy_targets = if (look_path_authority) |authority|
        try lookPathPermissionTargets(arena, authority)
    else
        targets.items;
    const look_path_label = if (look_path_authority) |authority|
        try formatLookPathPermissionLabel(arena, authority)
    else
        null;
    if (permission_mode == .full_access) {
        auditSource(input, "full_access");
        return bindLookPathExecutionAuthority(try permissionOutcomeForDecision(
            input,
            arena,
            call,
            .once,
            .yolo,
        ), look_path_authority);
    }
    var configured_ask = false;
    var all_targets_authorized_by_rule = true;
    var used_session_grant = false;
    for (policy_targets) |target| {
        switch (try permissions.ruleDecisionFor(arena, input.permission_rules, input.workspace_root, permission_name, target.path, target_kind)) {
            .deny => {
                auditSource(input, "config");
                return .{ .decision = .policy_denied };
            },
            .allow => {},
            .ask => {
                if (permissions.sessionGrantAllowed(local_grants, permission_name, target.path)) {
                    used_session_grant = true;
                    continue;
                }
                configured_ask = true;
            },
            .none => all_targets_authorized_by_rule = false,
        }
    }
    if (try localWritePathForCall(input, arena, call)) |local_path| {
        // A gateway pull also creates a local file: configured file-write
        // rules apply to it exactly as they do to write_file.
        switch (try permissions.ruleDecisionFor(arena, input.permission_rules, input.workspace_root, "write_file", local_path, .path_create_parent)) {
            .deny => {
                auditSource(input, "config");
                return .{ .decision = .policy_denied };
            },
            .allow => {},
            .ask => {
                if (permissions.sessionGrantAllowed(local_grants, "write_file", local_path)) {
                    used_session_grant = true;
                } else configured_ask = true;
            },
            .none => all_targets_authorized_by_rule = false,
        }
    }

    if (input.session_permission_state) |state| {
        const key = permissionStateKeyForCall(input, arena, call) catch |err| switch (err) {
            error.InvalidPermissionIdentity => null,
            else => return err,
        };
        if (key) |resolved_key| switch (auditedSessionDecision(input.audit, state.*, resolved_key)) {
            .deny => return .{
                .decision = .policy_denied,
                .denial_reason = .policy_denied,
            },
            .allow => return bindLookPathExecutionAuthority(
                try permissionOutcomeForDecision(
                    input,
                    arena,
                    call,
                    .once,
                    .session_state,
                ),
                look_path_authority,
            ),
            .unresolved => {},
        };
    }

    if (configured_ask) {
        if (admission == .settled_only) return .{ .decision = .permission_required };
        auditSource(input, "config");
        if (input.permission_prompter == null) return .{
            .decision = noninteractivePermissionRequired(input.telemetry_ctx, call, "configured_rule_ask"),
            .denial_reason = .permission_required,
            .requirement = .configured_rule,
        };
        return bindLookPathExecutionAuthority(
            try promptPermissionOutcome(
                input,
                arena,
                call,
                null,
                look_path_label,
                .configured_rule,
            ),
            look_path_authority,
        );
    }

    if (all_targets_authorized_by_rule) {
        auditSource(input, if (used_session_grant) "session_rule" else "config");
        return bindLookPathExecutionAuthority(try permissionOutcomeForDecision(
            input,
            arena,
            call,
            .once,
            if (used_session_grant) .session_grant else .configured_rule,
        ), look_path_authority);
    }
    if (sessionGrantsAllowAll(local_grants, permission_name, policy_targets)) {
        auditSource(input, "session_rule");
        return bindLookPathExecutionAuthority(
            try permissionOutcomeForDecision(input, arena, call, .once, .session_grant),
            look_path_authority,
        );
    }
    if (input.host_sandbox_default == .allow_sandboxed and
        try isRunCommandCall(input, arena, call))
    {
        return shellPermissionOutcome(
            try runCommandContext(input, arena, call),
            .once,
            .js_host,
        );
    }
    const resolution = try resolveOrdinaryPermissionOutcome(
        input,
        arena,
        call,
        policy_targets,
        is_mcp_tool,
        permission_mode,
        admission,
    );
    if (resolution.decision != .permission_required) {
        return bindLookPathExecutionAuthority(resolution, look_path_authority);
    }
    if (admission == .settled_only) return resolution;
    const unavailable_requirement: command_admission.PermissionRequirement = .approval_required;
    if (input.permission_prompter == null) {
        _ = noninteractivePermissionRequired(
            input.telemetry_ctx,
            call,
            if (try isRunCommandCall(input, arena, call))
                "command_requires_approval"
            else
                "tool_requires_approval",
        );
        var blocked = resolution;
        blocked.denial_reason = .permission_required;
        blocked.requirement = unavailable_requirement;
        return bindLookPathExecutionAuthority(blocked, look_path_authority);
    }
    return bindLookPathExecutionAuthority(
        try promptPermissionOutcome(
            input,
            arena,
            call,
            resolution.auto_review_result,
            look_path_label,
            unavailable_requirement,
        ),
        look_path_authority,
    );
}

fn exactApprovalLocalGrants(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    local_grants: []const PermissionGrant,
    authority: command_admission.ToolExecutionAuthority,
) ![]const PermissionGrant {
    switch (authority) {
        .file_mutation => |authorization| {
            const offer = authorization.grant_offer orelse return local_grants;
            const grants = try arena.alloc(
                PermissionGrant,
                local_grants.len + offer.grants.len,
            );
            @memcpy(grants[0..local_grants.len], local_grants);
            @memcpy(grants[local_grants.len..], offer.grants);
            return grants;
        },
        .ordinary, .run_command => {
            var targets = try permissionTargetsForCall(input, arena, call);
            defer targets.deinit(arena);
            const permission_name = try permissionNameForCall(input, arena, call);
            const grants = try arena.alloc(
                PermissionGrant,
                local_grants.len + targets.items.len,
            );
            @memcpy(grants[0..local_grants.len], local_grants);
            for (targets.items, grants[local_grants.len..]) |target, *grant| {
                grant.* = .{
                    .tool_name = try arena.dupe(
                        u8,
                        permissions.permissionNameForTool(permission_name),
                    ),
                    .target_path = try arena.dupe(
                        u8,
                        permissions.patternForSessionGrantMatch(
                            permission_name,
                            target.path,
                        ),
                    ),
                };
            }
            return grants;
        },
        .look_paths => |vision_authority| {
            const grants = try arena.alloc(
                PermissionGrant,
                local_grants.len + vision_authority.targets.len,
            );
            @memcpy(grants[0..local_grants.len], local_grants);
            for (vision_authority.targets, grants[local_grants.len..]) |target, *grant| {
                grant.* = .{
                    .tool_name = try arena.dupe(
                        u8,
                        permissions.permissionNameForTool(call.name),
                    ),
                    .target_path = try arena.dupe(
                        u8,
                        permissions.patternForSessionGrantMatch(
                            call.name,
                            target.canonical_path,
                        ),
                    ),
                };
            }
            return grants;
        },
    }
}

/// Re-applies the complete current permission policy to the exact child
/// action. A prior exact approval satisfies new Ask decisions for this action,
/// but never bypasses a current Deny decision. Always remains durable through
/// the refreshed shared grant; this local proof covers only the current call.
pub fn revalidateLiveActionPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
    authority: command_admission.ToolExecutionAuthority,
    human_approval: command_admission.HumanApprovalProvenance,
) !command_admission.PermissionOutcome {
    const revalidation_grants = if (human_approval != .none)
        try exactApprovalLocalGrants(
            input,
            arena,
            call,
            local_grants,
            authority,
        )
    else
        local_grants;
    var outcome = switch (authority) {
        .ordinary => try requestPermissionOutcome(
            input,
            arena,
            call,
            permission_mode,
            revalidation_grants,
        ),
        .run_command => |expected| blk: {
            const outcome = try requestPermissionOutcome(
                input,
                arena,
                call,
                permission_mode,
                revalidation_grants,
            );
            if (!outcome.decision.isDenied()) {
                const actual = switch (outcome.execution_authority orelse
                    break :blk invalidLiveActionOutcome()) {
                    .run_command => |value| value,
                    .ordinary, .file_mutation, .look_paths => break :blk invalidLiveActionOutcome(),
                };
                if (!commandAuthorityFingerprint(expected).eql(
                    commandAuthorityFingerprint(actual),
                )) break :blk invalidLiveActionOutcome();
            }
            break :blk outcome;
        },
        .file_mutation => try requestPermissionOutcome(
            input,
            arena,
            call,
            permission_mode,
            revalidation_grants,
        ),
        .look_paths => |expected| blk: {
            const canonical_call = try canonicalLookPathCall(arena, call, expected);
            const refreshed = try requestPermissionOutcome(
                input,
                arena,
                canonical_call,
                permission_mode,
                revalidation_grants,
            );
            if (!refreshed.decision.isDenied()) {
                const actual = switch (refreshed.execution_authority orelse
                    break :blk invalidLiveActionOutcome()) {
                    .look_paths => |value| value,
                    .ordinary, .run_command, .file_mutation => break :blk invalidLiveActionOutcome(),
                };
                if (!lookPathAuthoritiesEqual(expected, actual)) {
                    break :blk invalidLiveActionOutcome();
                }
            }
            break :blk refreshed;
        },
    };
    if (human_approval != .none and
        outcome.tool_failure == null and
        !outcome.decision.isDenied())
    {
        outcome.decision = switch (human_approval) {
            .once => .once,
            .always => if (try isReadQueryCall(input, arena, call)) .once else .always,
            .none => unreachable,
        };
        outcome.human_approval = if (try isReadQueryCall(input, arena, call)) .once else human_approval;
    }
    return outcome;
}

fn commandAuthorityFingerprint(
    authority: command_admission.CommandExecutionAuthority,
) command_admission.AdmissionFingerprint {
    return switch (authority) {
        .direct_only => |fingerprint| fingerprint,
        .shell_allowed => |allowed| allowed.fingerprint,
    };
}

fn canonicalLookPathCall(
    arena: Allocator,
    call: ToolCall,
    authority: command_admission.LookPathExecutionAuthority,
) !ToolCall {
    var request = try look_contracts.parse_look_request(arena, call.arguments_json);
    defer request.deinit(arena);
    const paths = request.paths() orelse return error.InvalidToolArguments;
    if (paths.len != authority.targets.len) return error.InvalidToolArguments;

    const canonical_paths = try arena.alloc([]const u8, authority.targets.len);
    for (authority.targets, canonical_paths) |target, *canonical_path| {
        canonical_path.* = target.canonical_path;
    }

    var arguments: std.Io.Writer.Allocating = .init(arena);
    defer mem_utils.deinitWriter(&arguments);
    try arguments.writer.writeAll("{\"paths\":");
    try std.json.Stringify.value(canonical_paths, .{}, &arguments.writer);
    try arguments.writer.writeAll(",\"focus\":");
    try std.json.Stringify.value(request.focus, .{}, &arguments.writer);
    try arguments.writer.writeByte('}');
    return .{
        .id = call.id,
        .name = call.name,
        .arguments_json = try arguments.toOwnedSlice(),
    };
}

fn lookPathAuthoritiesEqual(
    expected: command_admission.LookPathExecutionAuthority,
    actual: command_admission.LookPathExecutionAuthority,
) bool {
    if (expected.targets.len != actual.targets.len) return false;
    for (expected.targets, actual.targets) |expected_target, actual_target| {
        if (!std.mem.eql(
            u8,
            expected_target.canonical_path,
            actual_target.canonical_path,
        ) or !std.meta.eql(expected_target.identity, actual_target.identity)) {
            return false;
        }
    }
    return true;
}

fn invalidLiveActionOutcome() command_admission.PermissionOutcome {
    return .{
        .decision = .policy_denied,
        .denial_reason = .policy_denied,
        .tool_failure = "live authority no longer matches the prepared action",
    };
}

fn requestFileMutationPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !command_admission.PermissionOutcome {
    return requestFileMutationPermissionOutcomeFromAdmission(
        input,
        arena,
        call,
        try resolveFileMutationAdmission(
            input,
            arena,
            call,
            permission_mode,
            local_grants,
        ),
    );
}

pub fn requestPreparedFileMutationPermissionOutcome(input: Input, arena: Allocator, call: ToolCall, prepared: *PreparedFileMutationCall, permission_mode: PermissionMode, local_grants: []const PermissionGrant) !command_admission.PermissionOutcome {
    var audit: PermissionAudit = .{ .span = telemetry.startSpan("reirin.permission", input.telemetry_ctx, .internal) };
    audit.initialize(call, permission_mode);
    defer audit.finish();
    var traced = input;
    traced.audit = &audit;
    traced.telemetry_ctx = audit.span.context();
    const outcome = requestPreparedFileMutationPermissionOutcomeInner(traced, arena, call, prepared, permission_mode, local_grants) catch |err| {
        audit.span.fail(@errorName(err));
        return err;
    };
    audit.resolved(outcome);
    return outcome;
}

fn requestPreparedFileMutationPermissionOutcomeInner(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    prepared: *PreparedFileMutationCall,
    permission_mode: PermissionMode,
    local_grants: []const PermissionGrant,
) !command_admission.PermissionOutcome {
    return requestFileMutationPermissionOutcomeFromAdmission(
        input,
        arena,
        call,
        try resolvePreparedFileMutationAdmission(
            input,
            arena,
            call,
            prepared,
            permission_mode,
            local_grants,
        ),
    );
}

fn requestFileMutationPermissionOutcomeFromAdmission(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    admission: FileMutationAdmission,
) !command_admission.PermissionOutcome {
    return switch (admission) {
        .resolved => |outcome| outcome,
        .prompt => |pending| blk: {
            const unavailable: command_admission.PermissionOutcome = .{
                .decision = .permission_required,
                .denial_reason = .permission_required,
                .requirement = if (fileMutationTargetsContainConfiguredAsk(
                    pending.authorization.policy_targets,
                ))
                    .configured_rule
                else
                    .approval_required,
            };
            const prompter = input.permission_prompter orelse break :blk unavailable;
            var authorization = pending.authorization;
            var request_view = try fileMutationPermissionRequest(
                "file_mutation",
                authorization,
            );
            request_view.telemetry_ctx = input.telemetry_ctx;
            const review = &authorization.prepared.?.review;
            var response = prompter.request(
                std.heap.c_allocator,
                request_view,
                call,
                review,
                authorization.grant_offer.?.grants,
            ) catch |err| switch (err) {
                error.PermissionPromptUnavailable => break :blk unavailable,
                else => return err,
            };
            defer response.deinit();
            auditSource(input, "user");
            var outcome: command_admission.PermissionOutcome = .{
                .decision = response.decision,
                .execution_authority = if (response.decision.isDenied()) null else .{
                    .file_mutation = authorization,
                },
                .human_approval = humanApprovalProvenance(response.decision),
            };
            if (response.decision == .deny) {
                outcome.denial_reason = .user_denied;
            }
            outcome.feedback = try copyPermissionFeedback(arena, &response);
            break :blk outcome;
        },
    };
}

fn fileMutationPermissionRequest(
    label: []const u8,
    authorization: file_mutation_contract.FileExecutionAuthorization,
) permission_request.RequestCloneError!permission_request.PermissionRequest {
    const prepared = authorization.prepared orelse
        return error.RequestProjectionTooLarge;
    const offer = authorization.grant_offer orelse
        return error.RequestProjectionTooLarge;
    const intent = authorization.approval_intent orelse
        return error.RequestProjectionTooLarge;
    const request: permission_request.PermissionRequest = .{
        .label = label,
        .file = .{
            .kind = prepared.kind,
            .intent = intent,
            .preview = prepared.preview,
            .scope = offer.scope,
        },
    };
    _ = try permission_request.fileRequestFootprint(request);
    return request;
}

fn ordinaryPermissionOutcome(decision: ToolPermissionDecision) command_admission.PermissionOutcome {
    return .{
        .decision = decision,
        .execution_authority = if (decision.isDenied()) null else .ordinary,
    };
}

fn lookPathExecutionAuthority(
    arena: Allocator,
    call: ToolCall,
    targets: []const permissions.PermissionCallTarget,
) !?command_admission.LookPathExecutionAuthority {
    if (!std.mem.eql(u8, call.name, "look") or
        targets.len == 0 or
        !std.mem.eql(u8, targets[0].role, "image"))
    {
        return null;
    }
    const execution_targets = try arena.alloc(
        command_admission.LookPathExecutionTarget,
        targets.len,
    );
    for (targets, execution_targets) |target, *execution_target| {
        if (!std.mem.eql(u8, target.role, "image")) {
            return error.InvalidToolArguments;
        }
        var source = image_attachments.openVisionRegularFile(target.path) catch
            return error.InvalidToolArguments;
        defer source.close();
        execution_target.* = .{
            .canonical_path = try mem_utils.dupe(arena, target.path),
            .identity = source.identity,
        };
    }
    return .{ .targets = execution_targets };
}

fn lookPathPermissionTargets(
    arena: Allocator,
    authority: command_admission.LookPathExecutionAuthority,
) ![]const permissions.PermissionCallTarget {
    const targets = try arena.alloc(
        permissions.PermissionCallTarget,
        authority.targets.len,
    );
    for (authority.targets, targets) |execution_target, *target| {
        target.* = .{
            .role = "image",
            .path = @constCast(execution_target.canonical_path),
        };
    }
    return targets;
}

fn bindLookPathExecutionAuthority(
    outcome: command_admission.PermissionOutcome,
    vision_authority: ?command_admission.LookPathExecutionAuthority,
) !command_admission.PermissionOutcome {
    const authority = vision_authority orelse return outcome;
    var bound = outcome;
    if (bound.execution_authority) |execution_authority| {
        switch (execution_authority) {
            .ordinary => bound.execution_authority = .{ .look_paths = authority },
            .run_command, .file_mutation, .look_paths => {},
        }
    }
    return bound;
}

fn permissionOutcomeForDecision(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    decision: ToolPermissionDecision,
    source: command_admission.ShellAuthorizationSource,
) !command_admission.PermissionOutcome {
    if (decision.isDenied()) return .{ .decision = decision };
    if (!try isRunCommandCall(input, arena, call)) {
        return ordinaryPermissionOutcome(decision);
    }
    const command_ctx = try runCommandContext(input, arena, call);
    return shellPermissionOutcome(command_ctx, decision, source);
}

fn shellPermissionOutcome(
    command_ctx: command_admission.CommandContext,
    decision: ToolPermissionDecision,
    source: command_admission.ShellAuthorizationSource,
) command_admission.PermissionOutcome {
    if (decision.isDenied()) return .{ .decision = decision };
    return .{
        .decision = decision,
        .execution_authority = .{ .run_command = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = source,
        } } },
    };
}

fn isReadQueryCall(input: Input, arena: Allocator, call: ToolCall) !bool {
    if (!std.mem.eql(u8, call.name, "read_file")) return false;
    const tool = registeredTool(input, call.name) orelse return false;
    if (tool.executor_kind != .read_file or tool.permission_target_kind != .path_existing) return false;
    const object = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const query = tool_args.optionalStringArg(object, "query") orelse return false;
    return object.count() == 1 and std.mem.trim(u8, query, " \t\r\n").len != 0 and query.len <= 16 * 1024 and std.unicode.utf8ValidateSlice(query);
}

fn permissionOutcomeForResponse(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    response: *const permission_request.OwnedPermissionResponse,
    source: command_admission.ShellAuthorizationSource,
) !command_admission.PermissionOutcome {
    // A retrieval confirmation must never install legacy path-tree grants.
    // Confirmation provenance is bounded to that same single-query authority.
    const decision = if (response.decision == .always and try isReadQueryCall(input, arena, call)) ToolPermissionDecision.once else response.decision;
    var outcome = try permissionOutcomeForDecision(
        input,
        arena,
        call,
        decision,
        source,
    );
    outcome.human_approval = humanApprovalProvenance(decision);
    if (response.decision == .deny) outcome.denial_reason = .user_denied;
    outcome.feedback = try copyPermissionFeedback(arena, response);
    return outcome;
}

fn humanApprovalProvenance(
    decision: ToolPermissionDecision,
) command_admission.HumanApprovalProvenance {
    return switch (decision) {
        .once => .once,
        .always => .always,
        .deny, .policy_denied, .permission_required => .none,
    };
}

/// Blocks on the configured interactive permission prompter and converts the
/// response into an outcome.
fn promptPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    auto_review_result: ?permission_auto_classifier.Result,
    label_override: ?[]const u8,
    unavailable_requirement: command_admission.PermissionRequirement,
) !command_admission.PermissionOutcome {
    const request = try interactivePermissionRequest(input, arena, call, label_override);
    const unavailable: command_admission.PermissionOutcome = .{
        .decision = .permission_required,
        .denial_reason = .permission_required,
        .requirement = unavailable_requirement,
        .auto_review_result = auto_review_result,
    };
    const prompter = input.permission_prompter orelse return unavailable;
    const grant_offer = if (try isRunCommandCall(input, arena, call))
        try exactApprovalLocalGrants(input, arena, call, &.{}, .ordinary)
    else
        null;
    var response = prompter.request(
        std.heap.c_allocator,
        request,
        call,
        null,
        grant_offer,
    ) catch |err| switch (err) {
        error.PermissionPromptUnavailable => return unavailable,
        else => return err,
    };
    defer response.deinit();
    auditSource(input, "user");
    var outcome = try permissionOutcomeForResponse(
        input,
        arena,
        call,
        &response,
        if (response.decision == .always) .interactive_always else .interactive_once,
    );
    outcome.auto_review_result = auto_review_result;
    return outcome;
}

fn requestWorkerPermission(
    raw: *anyopaque,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    _: ToolCall,
    review: ?*const diff_mod.FileReview,
    _: ?[]const PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    const worker: *WorkerRuntime = @ptrCast(@alignCast(raw));
    return worker.requestPermissionBlockingWithReview(alloc, request, review);
}

pub fn workerPrompter(worker: *WorkerRuntime) permission_prompter.Prompter {
    return .{
        .context = @ptrCast(worker),
        .request_fn = requestWorkerPermission,
    };
}

fn copyPermissionFeedback(
    arena: Allocator,
    response: *const permission_request.OwnedPermissionResponse,
) !?[]const u8 {
    const feedback = response.feedback orelse return null;
    if (feedback.len == 0) return null;
    return @as([]const u8, try mem_utils.dupe(arena, feedback));
}

fn defaultRunCommandPermissionOutcome(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
) !command_admission.PermissionOutcome {
    const command_ctx = try runCommandContext(input, arena, call);
    return switch (command_admission.defaultForRunCommand(
        arena,
        command_ctx,
        permission_mode,
    )) {
        .direct_only => |fingerprint| .{
            .decision = .once,
            .execution_authority = .{ .run_command = .{ .direct_only = fingerprint } },
        },
        .approval_required => .{ .decision = .permission_required },
    };
}

pub fn runCommandContext(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !command_admission.CommandContext {
    if (!try isRunCommandCall(input, arena, call)) return error.NotRunCommand;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const command = try tool_args.requiredStringArg(args, "command");
    const execution_mode: command_admission.CommandExecutionMode =
        if (tool_args.optionalBoolArg(args, "tty") orelse false)
            .tty
        else if (tool_args.optionalBoolArg(args, "detach") orelse false)
            .detached
        else
            .captured;
    const tool = registeredTool(input, call.name) orelse return error.NotRunCommand;
    const cwd = switch (tool.captured_command_host) {
        .workspace_clean => try mem_utils.dupe(arena, input.workspace_root),
        .native => blk: {
            const cwd_arg = tool_args.nullablePlaceholderStringArg(args, "cwd") orelse
                tool_args.nullablePlaceholderStringArg(args, "workdir") orelse ".";
            break :blk if (std.mem.eql(u8, cwd_arg, "."))
                try mem_utils.dupe(arena, input.workspace_root)
            else
                try pathing.resolveWorkspaceOrExternalPath(arena, input.workspace_root, cwd_arg);
        },
    };
    const environment_value: command_environment.Environment = switch (tool.captured_command_host) {
        .workspace_clean => .workspace_clean,
        .native => try nativeCommandEnvironment(arena, args, execution_mode),
    };
    return .{
        .command = command,
        .resolved_cwd = cwd,
        .target_os = builtin.os.tag,
        .environment = environment_value,
        .execution_mode = execution_mode,
    };
}

fn nativeCommandEnvironment(
    arena: Allocator,
    args: std.json.ObjectMap,
    execution_mode: command_admission.CommandExecutionMode,
) !command_environment.Environment {
    var login_shell_buffer: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&login_shell_buffer);
    if (execution_mode == .tty) {
        if (try explicitTtyShell(arena, args)) |shell| {
            return shell_resolver.environmentForShellSpec(arena, configured, shell);
        }
    }
    const profile_raw = tool_args.nullablePlaceholderStringArg(args, "profile");
    const profile: ?command_environment.Profile = if (profile_raw) |raw|
        std.meta.stringToEnum(command_environment.Profile, raw) orelse
            return error.InvalidCommandProfile
    else
        null;
    return shell_resolver.environment(arena, configured, profile);
}

fn explicitTtyShell(
    arena: Allocator,
    args: std.json.ObjectMap,
) !?terminal_contracts.ShellSpec {
    var value = args.get("shell") orelse return null;
    if (value == .null or
        (value == .string and tool_args.isNullPlaceholderText(value.string)))
    {
        return null;
    }
    try tool_args.normalizeCompositeObjectValue(arena, &value);
    if (value != .object) return error.InvalidToolArguments;
    const kind = try tool_args.requiredStringArg(value.object, "kind");
    if (!std.mem.eql(u8, kind, "executable")) return error.InvalidToolArguments;
    return .{ .executable = .{
        .path = try tool_args.requiredStringArg(value.object, "path"),
        .clean_start = tool_args.optionalBoolArg(value.object, "clean_start") orelse false,
    } };
}

pub fn permissionStateKeyForCall(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !session_permission_state.RuleKey {
    if (file_mutation_contract.isToolName(call.name)) {
        return error.PreparedFileMutationRequired;
    }
    if (try isRunCommandCall(input, arena, call)) {
        const command = try runCommandContext(input, arena, call);
        const command_identity = switch (command.execution_mode) {
            .captured => command.command,
            .tty => try command_environment.ttyPermissionCommandIdentity(
                arena,
                command.environment,
                command.command,
            ),
            .detached => try command_environment.detachedPermissionCommandIdentity(
                arena,
                command.environment,
                command.command,
            ),
        };
        return session_permission_state.commandKeyV2(
            arena,
            command_identity,
            command.resolved_cwd,
            switch (command.execution_mode) {
                .captured => "foreground",
                .tty => "tty",
                .detached => "detached",
            },
            @tagName(command.target_os),
        );
    }

    var targets = try permissionTargetsForCall(input, arena, call);
    defer targets.deinit(arena);
    return structuredToolPermissionStateKey(arena, call, targets.items);
}

fn commandPermissionIdentityForContext(
    arena: Allocator,
    command: command_admission.CommandContext,
) ![]const u8 {
    return switch (command.execution_mode) {
        .captured => command_environment.permissionCommandIdentity(
            arena,
            command.environment,
            command.command,
        ),
        .tty => command_environment.ttyPermissionCommandIdentity(
            arena,
            command.environment,
            command.command,
        ),
        .detached => command_environment.detachedPermissionCommandIdentity(
            arena,
            command.environment,
            command.command,
        ),
    };
}

pub const PreparedPermissionStateAction = struct {
    key: session_permission_state.RuleKey,
    display_identity: []const u8,
};

pub fn preparePermissionStateAction(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) !PreparedPermissionStateAction {
    if (!file_mutation_contract.isToolName(call.name)) {
        const request = try interactivePermissionRequest(input, arena, call, null);
        return .{
            .key = try permissionStateKeyForCall(input, arena, call),
            .display_identity = try mem_utils.dupe(arena, request.label),
        };
    }

    var prepared_call = switch (try prepareFileMutationCall(arena, call, .{
        .tool_registry = input.tool_registry,
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
    })) {
        .prepared => |prepared| prepared,
        // A host tool that reuses a reserved name never reaches this site
        // through the file-mutation contract; treat it as unpreparable.
        .not_file_mutation => return error.PermissionStatePreparationFailed,
        .tool_failure => return error.PermissionStatePreparationFailed,
    };
    defer prepared_call.deinit(arena);
    const preflight = try preflightPreparedFileMutation(arena, call, &prepared_call, .{
        .tool_registry = input.tool_registry,
        .workspace_root = input.workspace_root,
        .access_scope = input.access_scope,
        .permission_rules = input.permission_rules,
        .permission_mode = .ask,
        .can_prompt = true,
        .prepare_permission_identity = true,
    });
    const authorization = switch (preflight) {
        .allowed, .prompt, .permission_required => |authorization| authorization,
        .policy_denied => return error.PermissionStatePreparationDenied,
        .tool_failure => return error.PermissionStatePreparationFailed,
    };
    const prepared = authorization.prepared orelse
        return error.PermissionStatePreparationFailed;
    return .{
        .key = try permissionStateKeyForPreparedFileMutation(arena, prepared),
        .display_identity = try filePermissionStateDisplay(arena, prepared),
    };
}

fn permissionStateKeyForPreparedFileMutation(
    arena: Allocator,
    prepared: file_mutation_contract.PreparedFileMutation,
) !session_permission_state.RuleKey {
    var canonical: std.Io.Writer.Allocating = .init(arena);
    defer mem_utils.deinitWriter(&canonical);
    try session_permission_state.writeIdentityField(&canonical.writer, "reirin-permission-state-file-v1");
    try session_permission_state.writeIdentityField(&canonical.writer, prepared.tool_name);
    try session_permission_state.writeIdentityField(&canonical.writer, &prepared.arguments_hash);
    try session_permission_state.writeIdentityField(&canonical.writer, prepared.target_path);
    try session_permission_state.writeIdentityField(&canonical.writer, @tagName(prepared.kind));
    switch (prepared.preimage) {
        .absent => try session_permission_state.writeIdentityField(&canonical.writer, "preimage-absent"),
        .present => |preimage| {
            try session_permission_state.writeIdentityField(&canonical.writer, "preimage-present");
            try session_permission_state.writeIdentityField(&canonical.writer, &preimage.content_hash);
        },
    }
    var after_hash: types.ContentHash = undefined;
    std.crypto.hash.sha2.Sha256.hash(prepared.after_content, &after_hash, .{});
    try session_permission_state.writeIdentityField(&canonical.writer, &after_hash);
    for (prepared.policy_targets.items) |target| {
        try session_permission_state.writeIdentityField(
            &canonical.writer,
            prepared.policy_targets.canonical_target_path[0..target.path_end],
        );
        try session_permission_state.writeIdentityField(&canonical.writer, @tagName(target.kind));
        try session_permission_state.writeIdentityField(&canonical.writer, @tagName(target.disposition));
        if (target.expected_identity) |identity| {
            try writeIdentityU64(&canonical.writer, identity.device);
            try writeIdentityU64(&canonical.writer, identity.inode);
            try session_permission_state.writeIdentityField(&canonical.writer, @tagName(identity.kind));
        } else {
            try session_permission_state.writeIdentityField(&canonical.writer, "identity-absent");
        }
    }
    const bytes = try canonical.toOwnedSlice();
    return session_permission_state.RuleKey.init(.file_mutation, bytes);
}

fn filePermissionStateDisplay(
    arena: Allocator,
    prepared: file_mutation_contract.PreparedFileMutation,
) ![]const u8 {
    var after_hash: types.ContentHash = undefined;
    std.crypto.hash.sha2.Sha256.hash(prepared.after_content, &after_hash, .{});
    const after_hex = std.fmt.bytesToHex(after_hash[0..8].*, .lower);
    return switch (prepared.preimage) {
        .absent => try std.fmt.allocPrint(
            arena,
            "{s} {s} preimage=absent after={s}",
            .{ prepared.tool_name, prepared.display_path, &after_hex },
        ),
        .present => |preimage| blk: {
            const before_hex = std.fmt.bytesToHex(
                preimage.content_hash[0..8].*,
                .lower,
            );
            break :blk try std.fmt.allocPrint(
                arena,
                "{s} {s} preimage={s} after={s}",
                .{ prepared.tool_name, prepared.display_path, &before_hex, &after_hex },
            );
        },
    };
}

fn writeIdentityU64(writer: *std.Io.Writer, value: u64) !void {
    var bytes: [@sizeOf(u64)]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .big);
    try session_permission_state.writeIdentityField(writer, &bytes);
}

fn interactivePermissionRequest(
    input: Input,
    arena: Allocator,
    call: ToolCall,
    label_override: ?[]const u8,
) !permission_request.PermissionRequest {
    if (try isRunCommandCall(input, arena, call)) {
        const context = try runCommandContext(input, arena, call);
        if (label_override) |label| {
            return .{
                .telemetry_ctx = input.telemetry_ctx,
                .label = label,
                .amendment_allowed = true,
            };
        }
        return .{
            .telemetry_ctx = input.telemetry_ctx,
            .label = try tool_presentation.formatRunCommandPermissionLabel(
                arena,
                input.locale,
                context.command,
            ),
            .command = try command_environment.formatApprovalCommand(
                arena,
                context.environment,
                context.command,
            ),
            .amendment_allowed = true,
        };
    }
    const tool_arguments_preview = if (isAvailableDynamicTool(input, call.name)) blk: {
        const encoded = try text_utils.encodeTerminalSafe(
            arena,
            call.arguments_json,
            permission_request.max_tool_arguments_preview_bytes,
        );
        break :blk encoded.bytes;
    } else null;
    const read_query = try isReadQueryCall(input, arena, call);
    return .{
        .telemetry_ctx = input.telemetry_ctx,
        .label = label_override orelse try tool_presentation.formatPermissionLabel(
            arena,
            input.locale,
            input.tool_registry,
            call,
        ),
        .tool_arguments_preview = tool_arguments_preview,
        .confirmation_only = read_query,
        .amendment_allowed = !read_query,
    };
}

fn formatLookPathPermissionLabel(
    arena: Allocator,
    authority: command_admission.LookPathExecutionAuthority,
) ![]const u8 {
    var label_len: usize = "look ".len;
    for (authority.targets, 0..) |target, index| {
        if (index > 0) label_len = std.math.add(usize, label_len, ", ".len) catch
            return error.RequestProjectionTooLarge;
        label_len = std.math.add(usize, label_len, target.canonical_path.len) catch
            return error.RequestProjectionTooLarge;
        if (label_len > diff_mod.max_encoded_label_bytes) {
            return error.RequestProjectionTooLarge;
        }
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("look ");
    for (authority.targets, 0..) |target, index| {
        if (index > 0) try out.writer.writeAll(", ");
        try out.writer.writeAll(target.canonical_path);
    }
    return try out.toOwnedSlice();
}

fn noninteractivePermissionRequired(ctx: telemetry.Context, call: ToolCall, reason: []const u8) ToolPermissionDecision {
    telemetry.log(.warn, "core", ctx, "tool permission unavailable mode=headless approval_required=true reason={s} tool={s}", .{ reason, call.name });
    return .permission_required;
}

pub fn permissionTargetResolutionFailureMessage(
    arena: Allocator,
    call: ToolCall,
    err: anyerror,
) !?[]const u8 {
    const reason: ?[]const u8 = switch (err) {
        error.FileNotFound => "Path not found",
        error.NotDir => "Path is not a directory",
        error.AccessDenied, error.PermissionDenied => "Access denied for path",
        error.PathOutsideWorkspace => "Path is outside the workspace",
        error.SymLinkLoop,
        error.NameTooLong,
        error.BadPathName,
        error.InputOutput,
        error.HomeNotSet,
        error.InvalidPath,
        error.WorkspaceUnavailable,
        => null,
        else => return null,
    };
    const path_arg = try targetPathForFailureMessage(arena, call);
    if (reason) |text| {
        return if (path_arg) |path|
            try std.fmt.allocPrint(arena, "{s}: {s}", .{ text, path })
        else
            try mem_utils.dupe(arena, text);
    }
    return if (path_arg) |path|
        try std.fmt.allocPrint(arena, "Cannot resolve path \"{s}\": {s}", .{ path, @errorName(err) })
    else
        try std.fmt.allocPrint(arena, "Cannot resolve tool target path: {s}", .{@errorName(err)});
}

/// Best-effort extraction of the path the caller asked for, so the failure
/// names the exact argument the model can correct. Falls back to no path when
/// the arguments do not carry one; the base message still applies. File tools
/// resolve their `path` argument, command tools resolve `cwd`; each prefers
/// its own key so a stray extra key cannot misname the argument that failed.
fn targetPathForFailureMessage(arena: Allocator, call: ToolCall) !?[]const u8 {
    const args = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const is_file_tool = permissions.allowsExternalPath(call.name);
    const primary_key: []const u8 = if (is_file_tool) "path" else "cwd";
    const secondary_key: []const u8 = if (is_file_tool) "cwd" else "path";
    if (tool_args.optionalStringArg(args, primary_key)) |primary| {
        if (primary.len > 0) return primary;
    }
    if (tool_args.optionalStringArg(args, secondary_key)) |secondary| {
        if (secondary.len > 0) return secondary;
    }
    return null;
}

fn permissionTargetsForCall(input: Input, arena: Allocator, call: ToolCall) !permissions.PermissionCallTargets {
    if (input.host_read_target) |target| {
        const tool = registeredTool(input, call.name) orelse return error.InvalidHostReadTarget;
        if (!std.mem.eql(u8, call.name, "read_file") or
            tool.executor_kind != .read_file or tool.permission_target_kind != .path_existing)
        {
            return error.InvalidHostReadTarget;
        }
        const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
        if (args.count() != 1 or
            !std.mem.eql(u8, try tool_args.requiredStringArg(args, "path"), target) or
            !std.fs.path.isAbsolute(target))
        {
            return error.InvalidHostReadTarget;
        }
        if (target.len > std.fs.max_path_bytes or
            !std.unicode.utf8ValidateSlice(target) or std.mem.findScalar(u8, target, 0) != null)
        {
            return error.InvalidHostReadTarget;
        }
        const normalized = try std.fs.path.resolve(arena, &.{target});
        defer mem_utils.free(arena, normalized);
        if (!std.mem.eql(u8, normalized, target) or !accessScope(input).contains(target)) return error.InvalidHostReadTarget;
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        errdefer mem_utils.free(arena, items);
        items[0] = .{ .role = "target", .path = try mem_utils.dupe(arena, target) };
        return .{ .items = items };
    }
    if (isAvailableDynamicTool(input, call.name)) {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        items[0] = .{ .role = "target", .path = try mem_utils.dupe(arena, call.name) };
        return .{ .items = items };
    }
    if (registeredWebSearchTarget(input, call.name)) |target_name| {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        errdefer mem_utils.free(arena, items);
        items[0] = .{
            .role = "target",
            .path = try mem_utils.dupe(arena, target_name),
        };
        return .{ .items = items };
    }
    const tool = registeredTool(input, call.name) orelse return error.UnsupportedTool;
    if (try isRunCommandCall(input, arena, call)) {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        errdefer mem_utils.free(arena, items);
        items[0] = .{
            .role = "target",
            .path = try commandPermissionTarget(input, arena, call),
        };
        return .{ .items = items };
    }
    // A host tool that reuses a reserved file-mutation name has no typed
    // mutation target; its permission target is its own name.
    if (tool.executor_kind == .host or std.mem.eql(u8, call.name, "shell_wait")) {
        const items = try arena.alloc(permissions.PermissionCallTarget, 1);
        errdefer mem_utils.free(arena, items);
        items[0] = .{ .role = "target", .path = try mem_utils.dupe(arena, call.name) };
        return .{ .items = items };
    }
    return permissions.permissionTargetsForCallInScope(
        arena,
        accessScope(input),
        call,
        tool.permission_target_kind,
    );
}

fn commandPermissionTarget(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) ![]u8 {
    const context = try runCommandContext(input, arena, call);
    const identity = try commandPermissionIdentityForContext(
        arena,
        context,
    );
    return std.fmt.allocPrint(
        arena,
        "{s}::{s}",
        .{ context.resolved_cwd, identity },
    );
}

fn sessionGrantsAllowAll(grants: []const PermissionGrant, tool_name: []const u8, targets: []const permissions.PermissionCallTarget) bool {
    for (targets) |target| {
        if (!permissions.sessionGrantAllowed(grants, tool_name, target.path)) return false;
    }
    return true;
}

pub fn permissionTargetForCall(input: Input, arena: Allocator, call: ToolCall) ![]const u8 {
    if (isDesktopBatch(input, call)) return mem_utils.dupe(arena, "desktop");
    if (isAvailableDynamicTool(input, call.name)) return mem_utils.dupe(arena, call.name);
    if (registeredWebSearchTarget(input, call.name)) |target_name| return mem_utils.dupe(arena, target_name);
    const tool = registeredTool(input, call.name) orelse return error.UnsupportedTool;
    if (try isRunCommandCall(input, arena, call)) {
        return commandPermissionTarget(input, arena, call);
    }
    // A host tool that reuses a reserved file-mutation name has no typed
    // mutation target; its permission target is its own name.
    if (tool.executor_kind == .host or std.mem.eql(u8, call.name, "shell_wait")) return mem_utils.dupe(arena, call.name);
    return permissions.permissionTargetForCallInScope(
        arena,
        accessScope(input),
        call,
        tool.permission_target_kind,
    );
}

/// Resolves the target used only for inherited live-authority checks. A
/// missing existing-path target still needs an authority decision before the
/// tool itself can return its ordinary structured failure.
pub fn permissionTargetForLiveAuthority(
    input: Input,
    arena: Allocator,
    call: ToolCall,
) ![]const u8 {
    return permissionTargetForCall(input, arena, call) catch |err| {
        if (!recoverableExistingPathResolutionFailure(err)) return err;
        const tool = registeredTool(input, call.name) orelse return err;
        if (tool.permission_target_kind != .path_existing) {
            return err;
        }
        return permissions.missingPathTargetForCallInScope(
            arena,
            accessScope(input),
            call,
        ) catch |fallback_err| {
            if (!recoverableExistingPathResolutionFailure(fallback_err)) {
                return fallback_err;
            }
            return permissions.unresolvedPathTargetForCallInScope(
                arena,
                accessScope(input),
                call,
            );
        };
    };
}

fn recoverableExistingPathResolutionFailure(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound,
        error.NotDir,
        error.AccessDenied,
        error.PermissionDenied,
        => true,
        else => false,
    };
}

fn isAvailableDynamicTool(input: Input, name: []const u8) bool {
    return tool_mcp_runtime.isAvailableDynamicTool(.{
        .is_registered_tool = registeredTool(input, name) != null,
        .advertised_dynamic_tool_names = input.advertised_dynamic_tool_names,
        .runtime = input.mcp_runtime,
    }, name);
}

test "permission target failures name the unresolved path without hiding runtime errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{
        .id = "grep_missing",
        .name = "grep_files",
        .arguments_json = "{\"pattern\":\"x\",\"path\":\"missing/dir\"}",
    };
    const cases = [_]struct { err: anyerror, reports_error_name: bool = false }{
        .{ .err = error.FileNotFound },
        .{ .err = error.NotDir },
        .{ .err = error.AccessDenied },
        .{ .err = error.PermissionDenied },
        .{ .err = error.PathOutsideWorkspace },
        .{ .err = error.SymLinkLoop, .reports_error_name = true },
        .{ .err = error.NameTooLong, .reports_error_name = true },
    };
    for (cases) |case| {
        const failure = (try permissionTargetResolutionFailureMessage(arena, call, case.err)) orelse return error.TestExpectedToolFailure;
        try std.testing.expect(std.mem.find(u8, failure, "missing/dir") != null);
        if (case.reports_error_name) try std.testing.expect(std.mem.find(u8, failure, @errorName(case.err)) != null);
    }

    const mixed_command_call: ToolCall = .{
        .id = "command_both_keys",
        .name = "shell",
        .arguments_json = "{\"command\":\"ls\",\"path\":\"decoy\",\"cwd\":\"gone/dir\"}",
    };
    const mixed_command_failure = (try permissionTargetResolutionFailureMessage(arena, mixed_command_call, error.FileNotFound)).?;
    try std.testing.expect(std.mem.find(u8, mixed_command_failure, "gone/dir") != null);
    try std.testing.expect(std.mem.find(u8, mixed_command_failure, "decoy") == null);

    const mixed_file_call: ToolCall = .{
        .id = "file_both_keys",
        .name = "read_file",
        .arguments_json = "{\"path\":\"missing/dir\",\"cwd\":\"decoy\"}",
    };
    const mixed_file_failure = (try permissionTargetResolutionFailureMessage(arena, mixed_file_call, error.FileNotFound)).?;
    try std.testing.expect(std.mem.find(u8, mixed_file_failure, "missing/dir") != null);
    try std.testing.expect(std.mem.find(u8, mixed_file_failure, "decoy") == null);

    const no_path_call: ToolCall = .{ .id = "no_path", .name = "grep_files", .arguments_json = "{\"pattern\":\"x\"}" };
    try std.testing.expectEqual(null, try targetPathForFailureMessage(arena, no_path_call));
    try std.testing.expect((try permissionTargetResolutionFailureMessage(arena, no_path_call, error.FileNotFound)) != null);

    for ([_]anyerror{ error.OutOfMemory, error.Cancelled, error.HostAuthorityUnavailable }) |err| {
        try std.testing.expectEqual(null, try permissionTargetResolutionFailureMessage(arena, call, err));
    }
}

test "interactive command approval retains multiline command bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input: Input = .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .tool_registry = test_admission_registry,
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
    };
    const raw_command = "cat <<'EOF'\nline one\nEOF";
    const call: ToolCall = .{
        .id = "multiline",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"cat <<'EOF'\\nline one\\nEOF\"}",
    };

    const request = try interactivePermissionRequest(input, arena, call, null);
    const approval_command = request.command orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.endsWith(u8, approval_command, "\n" ++ raw_command));
}

test "terminal exec timeout and profile omission share user grants while clean stays isolated" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input = testInputWithClassifier(
        permission_auto_classifier.Classifier.disabled(),
    );

    const omitted = try permissionTargetForCall(input, arena, .{
        .id = "omitted",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf scoped\",\"timeout_ms\":1}",
    });
    const clean = permissionTargetForCall(input, arena, .{
        .id = "clean",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf scoped\",\"profile\":\"clean\",\"timeout_ms\":5000}",
    }) catch |err| switch (err) {
        error.MissingLoginShell, error.UnsupportedShell => return test_tier.skip(.missing_tool, "supported login shell is unavailable"),
        else => return err,
    };
    const user = try permissionTargetForCall(input, arena, .{
        .id = "user",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf scoped\",\"profile\":\"user\",\"timeout_ms\":600000}",
    });

    try std.testing.expectEqualStrings(omitted, user);
    try std.testing.expect(!std.mem.eql(u8, omitted, clean));
    try std.testing.expect(!std.mem.eql(u8, clean, user));
    const grants = try permissions.suggestedSessionGrants(
        arena,
        input.workspace_root,
        "run_command",
        clean,
        .command_cwd,
    );
    try std.testing.expect(permissions.sessionGrantAllowed(grants, "run_command", clean));
    try std.testing.expect(!permissions.sessionGrantAllowed(grants, "run_command", user));
    try std.testing.expect(!permissions.sessionGrantAllowed(grants, "run_command", omitted));

    const request = try interactivePermissionRequest(input, arena, .{
        .id = "user-prompt",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf scoped\",\"profile\":\"user\"}",
    }, null);
    const approval_command = request.command orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.startsWith(
        u8,
        approval_command,
        "# shell.run profile=user shell=",
    ));
    try std.testing.expect(std.mem.endsWith(
        u8,
        approval_command,
        "\nprintf scoped",
    ));
}

test "interactive look path approval names every canonical image" {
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

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.look} };
    var recording = RecordingPrompter{};
    input.permission_prompter = recording.prompter();

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "vision-paths",
            .name = "look",
            .arguments_json = "{\"paths\":[\"first.png\",\"second.png\"],\"focus\":\"compare\"}",
        },
        .ask,
        &.{},
    );
    const expected = try std.fmt.allocPrint(alloc, "look {s}, {s}", .{ first, second });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, recording.last_label.?);
    const authority = switch (outcome.execution_authority orelse
        return error.TestExpectedEqual) {
        .look_paths => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expectEqual(@as(usize, 2), authority.targets.len);
    try std.testing.expectEqualStrings(first, authority.targets[0].canonical_path);
    try std.testing.expectEqualStrings(second, authority.targets[1].canonical_path);
}

test "look path admission returns a tool failure for directories" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.look} };

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "vision-directory",
            .name = "look",
            .arguments_json = "{\"paths\":[\".\"],\"focus\":\"inspect\"}",
        },
        .full_access,
        &.{},
    );
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expectEqualStrings(
        "look paths must reference regular files.",
        outcome.tool_failure orelse return error.TestExpectedEqual,
    );
}

test "look path admission retains the canonical execution targets" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "target-a.png", "target-b.png" }) |name| {
        var file = try tmp.dir.createFile(std.testing.io, name, .{});
        file.close(std.testing.io);
    }
    try tmp.dir.symLink(
        std.testing.io,
        "target-a.png",
        "approved.png",
        .{ .is_directory = false },
    );
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const target_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "target-a.png");
    defer alloc.free(target_a);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.look} };

    const call: ToolCall = .{
        .id = "vision-bound-path",
        .name = "look",
        .arguments_json = "{\"paths\":[\"approved.png\"],\"focus\":\"inspect\"}",
    };
    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .full_access,
        &.{},
    );
    const authority = switch (outcome.execution_authority orelse
        return error.TestExpectedEqual) {
        .look_paths => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expectEqual(@as(usize, 1), authority.targets.len);
    try std.testing.expectEqualStrings(target_a, authority.targets[0].canonical_path);

    try tmp.dir.deleteFile(std.testing.io, "approved.png");
    try tmp.dir.symLink(
        std.testing.io,
        "target-b.png",
        "approved.png",
        .{ .is_directory = false },
    );
    try std.testing.expectEqualStrings(target_a, authority.targets[0].canonical_path);

    const revalidated = try revalidateLiveActionPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .ask,
        &.{},
        outcome.execution_authority.?,
        .once,
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, revalidated.decision);
    const revalidated_authority = switch (revalidated.execution_authority orelse
        return error.TestExpectedEqual) {
        .look_paths => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expectEqualStrings(
        target_a,
        revalidated_authority.targets[0].canonical_path,
    );

    try tmp.dir.deleteFile(std.testing.io, "target-a.png");
    try tmp.dir.symLink(
        std.testing.io,
        "target-b.png",
        "target-a.png",
        .{ .is_directory = false },
    );
    const replaced = try revalidateLiveActionPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .ask,
        &.{},
        outcome.execution_authority.?,
        .once,
    );
    try std.testing.expect(replaced.decision.isDenied());
    try std.testing.expect(replaced.execution_authority == null);
}

test "dynamic MCP admission checks built-in and advertised names before runtime lookup" {
    const CountingMcp = struct {
        calls: usize = 0,

        fn hasTool(raw_ctx: *anyopaque, _: []const u8, _: tool_mcp_runtime.Access) bool {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.calls += 1;
            return true;
        }
    };

    var mcp = CountingMcp{};
    const advertised = [_][]const u8{"mcp_example"};
    const input: Input = .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .tool_registry = test_admission_registry,
        .advertised_dynamic_tool_names = &advertised,
        .mcp_runtime = .{
            .context = @ptrCast(&mcp),
            .has_tool = CountingMcp.hasTool,
        },
    };

    try std.testing.expect(!isAvailableDynamicTool(input, "glob_files"));
    try std.testing.expect(!isAvailableDynamicTool(input, "mcp_unadvertised"));
    try std.testing.expectEqual(@as(usize, 0), mcp.calls);
    try std.testing.expect(isAvailableDynamicTool(input, "mcp_example"));
    try std.testing.expectEqual(@as(usize, 1), mcp.calls);
}

test "interactive dynamic MCP approval projects bounded terminal-safe arguments only" {
    const AvailableMcp = struct {
        fn hasTool(_: *anyopaque, _: []const u8, _: tool_mcp_runtime.Access) bool {
            return true;
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var mcp: u8 = 0;
    const advertised = [_][]const u8{"mcp_example"};
    const input: Input = .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .tool_registry = test_admission_registry,
        .advertised_dynamic_tool_names = &advertised,
        .mcp_runtime = .{
            .context = @ptrCast(&mcp),
            .has_tool = AvailableMcp.hasTool,
        },
    };

    const request = try interactivePermissionRequest(input, arena, .{
        .id = "dynamic",
        .name = "mcp_example",
        .arguments_json = "{\"text\":\"line\\n\x1b[31m\"}",
    }, null);
    try std.testing.expectEqualStrings(
        "{\"text\":\"line\\n\\x1b[31m\"}",
        request.tool_arguments_preview.?,
    );
    // Real MCP calls keep MCP chrome; only host desktop admission is typed.
    try std.testing.expect(request.desktop == null);

    const non_dynamic = try interactivePermissionRequest(input, arena, .{
        .id = "builtin",
        .name = "glob_files",
        .arguments_json = "{\"pattern\":\"*\"}",
    }, null);
    try std.testing.expectEqual(@as(?[]const u8, null), non_dynamic.tool_arguments_preview);

    const oversized = try arena.alloc(
        u8,
        permission_request.max_tool_arguments_preview_bytes + 1,
    );
    @memset(oversized, 'x');
    const bounded = try interactivePermissionRequest(input, arena, .{
        .id = "bounded",
        .name = "mcp_example",
        .arguments_json = oversized,
    }, null);
    try std.testing.expectEqual(
        permission_request.max_tool_arguments_preview_bytes,
        bounded.tool_arguments_preview.?.len,
    );
    try std.testing.expect(std.mem.endsWith(
        u8,
        bounded.tool_arguments_preview.?,
        "...",
    ));
}

test "external file action identity is canonical across call IDs and distinguishes changed content" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const absolute_target = try std.fs.path.join(
        arena,
        &.{ external, "denied", "nested", "file.txt" },
    );
    const absolute_arguments = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"{s}\",\"content\":\"denied\\n\"}}",
        .{absolute_target},
    );
    const relative_arguments =
        "{\"content\":\"denied\\n\",\"path\":\"../external/denied/nested/file.txt\"}";
    const changed_arguments =
        "{\"path\":\"../external/denied/nested/file.txt\",\"content\":\"changed\\n\"}";

    var first = switch (try prepareFileMutationCall(arena, .{
        .id = "first-call-id",
        .name = "write_file",
        .arguments_json = absolute_arguments,
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer first.deinit(arena);
    var equivalent = switch (try prepareFileMutationCall(arena, .{
        .id = "different-call-id",
        .name = "write_file",
        .arguments_json = relative_arguments,
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer equivalent.deinit(arena);
    var changed = switch (try prepareFileMutationCall(arena, .{
        .id = "changed-call-id",
        .name = "write_file",
        .arguments_json = changed_arguments,
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer changed.deinit(arena);

    const first_identity = first.externalActionIdentity() orelse
        return error.TestExpectedExternalAction;
    const equivalent_identity = equivalent.externalActionIdentity() orelse
        return error.TestExpectedExternalAction;
    const changed_identity = changed.externalActionIdentity() orelse
        return error.TestExpectedExternalAction;
    try std.testing.expect(first_identity.eql(equivalent_identity));
    try std.testing.expect(!first_identity.eql(changed_identity));
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.accessAbsolute(
            std.testing.io,
            try std.fs.path.join(arena, &.{ external, "denied" }),
            .{},
        ),
    );
}

test "prepared file mutation rejects a changed call" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const original: ToolCall = .{
        .id = "bound-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"original.txt\",\"content\":\"original\"}",
    };

    var prepared = switch (try prepareFileMutationCall(arena, original, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer prepared.deinit(arena);

    const outcome = try preflightPreparedFileMutation(arena, .{
        .id = original.id,
        .name = original.name,
        .arguments_json = "{\"path\":\"changed.txt\",\"content\":\"changed\"}",
    }, &prepared, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
        .permission_rules = .{},
        .permission_mode = .auto,
        .can_prompt = false,
    });
    try std.testing.expect(outcome == .tool_failure);
}

test "file mutation preparation returns semantic failures before permission evaluation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const malformed = try prepareFileMutationCall(arena, .{
        .id = "malformed",
        .name = "write_file",
        .arguments_json = "{",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    });
    try std.testing.expectEqual(@as(std.meta.Tag(FileMutationPreparation), .tool_failure), std.meta.activeTag(malformed));

    const missing_edit = try prepareFileMutationCall(arena, .{
        .id = "missing-edit",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"missing.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    });
    const reason = switch (missing_edit) {
        .tool_failure => |value| value,
        .not_file_mutation => return error.TestExpectedToolFailure,
        .prepared => return error.TestExpectedToolFailure,
    };
    try std.testing.expectEqualStrings(
        "file mutation target resolution failed: file_not_found",
        reason,
    );
}

fn checkFileMutationPreparationAllocationFailures(alloc: Allocator, workspace: []const u8) !void {
    var prepared = switch (try prepareFileMutationCall(alloc, .{
        .id = "allocation-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"nested/file.txt\",\"content\":\"hello\\n\"}",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer prepared.deinit(alloc);
}

test "prepared file mutation cleans every partial allocation failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    try std.testing.checkAllAllocationFailures(
        alloc,
        checkFileMutationPreparationAllocationFailures,
        .{workspace},
    );
}

test "file mutation preflight preserves deny, target failure, and missing input ownership outcomes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("denied.txt"),
        .action = .deny,
    }};

    const denied = try preflightFileMutation(arena, .{
        .id = "denied-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"denied.txt\",\"content\":\"blocked\"}",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
        .permission_rules = .{ .rules = &rules },
        .permission_mode = .auto,
        .can_prompt = false,
    });
    try std.testing.expectEqual(
        @as(std.meta.Tag(FileMutationPreflight), .policy_denied),
        std.meta.activeTag(denied),
    );

    const missing = try preflightFileMutation(arena, .{
        .id = "missing-edit",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"missing.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}",
    }, .{
        .tool_registry = test_admission_registry,
        .workspace_root = workspace,
        .permission_rules = .{},
        .permission_mode = .auto,
        .can_prompt = false,
    });
    const reason = switch (missing) {
        .tool_failure => |value| value,
        else => return error.TestExpectedToolFailure,
    };
    try std.testing.expect(std.mem.find(u8, reason, "file_not_found") != null);

    var unbound_write = test_builtin_tools.write_file;
    unbound_write.take_file_mutation_input_fn = null;
    const tools = [_]tool_dispatch.Tool{unbound_write};
    const unbound = try preflightFileMutation(arena, .{
        .id = "unbound-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"blocked.txt\",\"content\":\"blocked\"}",
    }, .{
        .tool_registry = .{ .tools = tools[0..] },
        .workspace_root = workspace,
        .permission_rules = .{},
        .permission_mode = .auto,
        .can_prompt = false,
    });
    try std.testing.expect(unbound == .tool_failure);
}

test "file mutation decode steps aside for a host tool reusing a reserved name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const HostRaw = struct {
        json: []u8,
    };
    const Hooks = struct {
        fn deinit(raw: *anyopaque, alloc: Allocator) void {
            const input: *HostRaw = @ptrCast(@alignCast(raw));
            alloc.free(input.json);
            alloc.destroy(input);
        }
        fn decode(
            ctx: tool_dispatch.DispatchContext,
            arguments_json: []const u8,
        ) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
            const input = try ctx.allocator.create(HostRaw);
            errdefer ctx.allocator.destroy(input);
            input.* = .{ .json = try ctx.allocator.dupe(u8, arguments_json) };
            return .{ .input = .{ .ptr = input, .deinit_fn = deinit } };
        }
        fn call(
            _: tool_dispatch.DispatchContext,
            _: tool_dispatch.ToolInput,
        ) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
            return error.InvalidToolArguments;
        }
        fn readsOnly(_: tool_dispatch.ToolInput) bool {
            return false;
        }
        fn irreversible(_: tool_dispatch.ToolInput) bool {
            return false;
        }
    };

    // A host tool registered under the reserved name must not enter the
    // builtin mutation contract at all.
    const host_tool = tool_dispatch.Tool{
        .name = "write_file",
        .description = "",
        .model_schema = .{ .name = "write_file", .description = "" },
        .model_visible = false,
        .executor_kind = .host,
        .activity_kind = .command,
        .action_label = "Running",
        .completed_action_label = "Ran",
        .decode = Hooks.decode,
        .call = Hooks.call,
        .reads_only_fn = Hooks.readsOnly,
        .irreversible_fn = Hooks.irreversible,
    };
    const tools = [_]tool_dispatch.Tool{host_tool};
    const decoded = try decodeFileMutationInput(arena, .{ .tools = tools[0..] }, .{
        .id = "host-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"note.txt\",\"content\":\"hi\"}",
    });
    try std.testing.expect(decoded == .not_file_mutation);

    const prepared = try prepareFileMutationCall(arena, .{
        .id = "host-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"note.txt\",\"content\":\"hi\"}",
    }, .{ .tool_registry = .{ .tools = tools[0..] }, .workspace_root = "/tmp" });
    try std.testing.expect(prepared == .not_file_mutation);
}

const FakeAutoClassifier = struct {
    calls: usize = 0,
    decision: permission_auto_classifier.Decision = .clear,
    risk: permission_auto_classifier.Risk = .low,
    rationale: []const u8 = "test automatic review",
    invalid: bool = false,
    invalid_reason: ?permission_auto_classifier.InvalidReason = null,
    review_model: []const u8 = "",
    review_root_text: []const u8 = "",
    review_target_call_id: []const u8 = "",
    review_untrusted_message_count: usize = 0,
    proven_current_branch: ?[]const u8 = null,
    action_tag: ?std.meta.Tag(permission_auto_classifier.Action) = null,
    exact_command: ?[]const u8 = null,
    exact_arguments_json: ?[]const u8 = null,
    schema_json: ?[]const u8 = null,
    file_display_path: ?[]const u8 = null,
    file_additions: usize = 0,
    file_deletions: usize = 0,
    review_targets: []const permissions.PermissionCallTarget = &.{},
    review_tool_name: ?[]const u8 = null,
    pending_call_count: usize = 0,
    pending_arguments_json: ?[]const u8 = null,
    pending_image_count: usize = 0,
    prior_tool_result_count: usize = 0,

    fn classify(
        raw_ctx: *anyopaque,
        alloc: Allocator,
        request: permission_auto_classifier.ReviewRequest,
    ) anyerror!permission_auto_classifier.ParseOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        self.calls += 1;
        self.review_model = request.review_turn.model;
        self.review_root_text = request.review_turn.trusted_root_context;
        self.review_target_call_id = request.review_turn.target_call_id;
        self.review_untrusted_message_count = request.review_turn.current_turn_untrusted_messages.len;
        self.proven_current_branch = request.proven_bindings.current_branch;
        const targets = try alloc.alloc(permissions.PermissionCallTarget, request.targets.len);
        for (request.targets, targets) |target, *copy| {
            copy.* = .{ .role = target.role, .path = try mem_utils.dupe(alloc, target.path) };
        }
        self.review_targets = targets;
        self.pending_call_count = request.review_turn.pending_assistant.tool_calls.len;
        self.pending_arguments_json = if (self.pending_call_count == 1) request.review_turn.pending_assistant.tool_calls[0].arguments_json else null;
        self.pending_image_count = request.review_turn.pending_assistant.images.len;
        self.prior_tool_result_count = request.prior_tool_results.entries.len;
        self.action_tag = std.meta.activeTag(request.action);
        switch (request.action) {
            .shell_input => |shell_input| self.exact_arguments_json = shell_input.arguments_json,
            .command => |command| self.exact_command = command.command,
            .file_mutation => |file| {
                self.file_display_path = file.display_path;
                self.file_additions = file.additions;
                self.file_deletions = file.deletions;
            },
            .tool => |tool| {
                self.review_tool_name = tool.tool_name;
                self.exact_arguments_json = tool.arguments_json;
                self.schema_json = tool.schema_json;
            },
        }
        if (self.invalid_reason) |reason| return .{ .invalid = reason };
        if (self.invalid) return .{ .invalid = .provider_failed };
        return .{ .valid = .{
            .risk = self.risk,
            .decision = self.decision,
            .rationale = try mem_utils.dupe(alloc, self.rationale),
        } };
    }
};

const test_admission_registry = tool_dispatch.Registry{ .tools = &.{
    test_builtin_tools.glob_files,
    test_builtin_tools.shell,
    test_builtin_tools.write_file,
    test_builtin_tools.edit_file,
} };

fn testInputWithClassifier(
    classifier: permission_auto_classifier.Classifier,
) Input {
    return .{
        .workspace_root = "/tmp/workspace",
        .permission_grants = &.{},
        .permission_rules = .{},
        .tool_registry = test_admission_registry,
        .advertised_dynamic_tool_names = &.{},
        .mcp_runtime = .{},
        .auto_classifier = classifier,
        .permission_review_turn = testReviewTurn(),
    };
}

test "resolved skill calls retain name policy and ordinary execution authority" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInputWithClassifier(permission_auto_classifier.Classifier.disabled());
    input.tool_registry = .{ .tools = &.{test_builtin_tools.skill} };
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("skill"),
        .pattern = @constCast("restricted-name"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    const skill: @import("../skills/skill_contract.zig").PreparedSkill = .{ .skill = .{
        .name = "restricted-name",
        .description = "",
        .path = "/installed/different-directory-name",
        .source = .global_reirin,
    } };
    const calls = [_]ToolCall{
        .{ .id = "alias", .name = "skill", .arguments_json = "{\"location\":\"skill:0000000000000001:0/different-directory-name\"}", .resolved_skill = &skill },
        .{ .id = "canonical", .name = "skill", .arguments_json = "{\"location\":\"/installed/different-directory-name\",\"resource\":\"reference.md\"}", .resolved_skill = &skill },
    };
    for (calls) |call| {
        try std.testing.expectEqualStrings("restricted-name", try permissionTargetForCall(input, arena, call));
        for ([_]PermissionMode{ .ask, .auto }) |mode| {
            const outcome = try requestPermissionOutcome(input, arena, call, mode, &.{});
            try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
            try std.testing.expect(outcome.execution_authority == null);
        }
    }
    rules[0].action = .allow;
    const allowed = try requestPermissionOutcome(input, arena, calls[0], .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expect(allowed.execution_authority.? == .ordinary);
}

test "exact command approval remains valid across live authority revalidation" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input = testInputWithClassifier(
        permission_auto_classifier.Classifier.disabled(),
    );
    const call: ToolCall = .{
        .id = "exact-command-revalidation",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf approved > marker.txt\"}",
    };
    const grants = try exactApprovalLocalGrants(
        input,
        arena,
        call,
        &.{},
        .ordinary,
    );
    var targets = try permissionTargetsForCall(input, arena, call);
    defer targets.deinit(arena);

    try std.testing.expectEqual(@as(usize, 1), grants.len);
    try std.testing.expectEqualStrings("bash", grants[0].tool_name);
    try std.testing.expect(command_environment.isExplicitPermissionCommandIdentity(
        grants[0].target_path,
    ));
    try std.testing.expectEqualStrings(
        "printf approved > marker.txt",
        command_environment.commandFromPermissionIdentity(grants[0].target_path),
    );
    try std.testing.expect(sessionGrantsAllowAll(grants, "bash", targets.items));
}

const test_review_tool_calls = [_]ToolCall{
    .{ .id = "test-review", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"printf test\"}" },
};
const test_review_root_messages = [_][]const u8{"test root request"};

fn testReviewTurn() permission_auto_classifier.ReviewTurnContext {
    return .{
        .model = "openai/gpt-5",
        .pending_assistant = .{ .role = .assistant, .tool_calls = &test_review_tool_calls },
        .target_call_id = "test-review",
        .origin = .root,
        .trusted_root_context = test_review_root_messages[0],
    };
}

const RecordingPrompter = struct {
    calls: usize = 0,
    decision: ToolPermissionDecision = .once,
    last_call_id: ?[]const u8 = null,
    last_label: ?[]const u8 = null,
    last_tool_arguments_preview: ?[]const u8 = null,
    last_desktop: ?permission_request.DesktopApprovalRequest = null,
    last_grant_offer: ?[]const PermissionGrant = null,
    last_confirmation_only: bool = false,
    last_amendment_allowed: bool = true,

    fn request(
        raw: *anyopaque,
        alloc: Allocator,
        request_view: permission_request.PermissionRequest,
        call: ToolCall,
        _: ?*const diff_mod.FileReview,
        grant_offer: ?[]const PermissionGrant,
    ) anyerror!permission_request.OwnedPermissionResponse {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.last_call_id = call.id;
        self.last_label = request_view.label;
        self.last_tool_arguments_preview = request_view.tool_arguments_preview;
        self.last_desktop = request_view.desktop;
        self.last_grant_offer = grant_offer;
        self.last_confirmation_only = request_view.confirmation_only;
        self.last_amendment_allowed = request_view.amendment_allowed;
        return permission_request.OwnedPermissionResponse.init(alloc, self.decision, null);
    }

    fn prompter(self: *@This()) permission_prompter.Prompter {
        return .{ .context = @ptrCast(self), .request_fn = request };
    }
};

test "interactive admission routes prompts through the supplied prompter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.disabled(),
    );
    input.permission_prompter = recording.prompter();

    const call = ToolCall{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch generated.txt\"}",
    };
    const outcome = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
    try std.testing.expectEqualStrings(call.id, recording.last_call_id.?);
    const grant_offer = recording.last_grant_offer orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), grant_offer.len);
    try std.testing.expectEqualStrings("bash", grant_offer[0].tool_name);
    try std.testing.expect(command_environment.isExplicitPermissionCommandIdentity(
        grant_offer[0].target_path,
    ));
    try std.testing.expectEqualStrings(
        "touch generated.txt",
        command_environment.commandFromPermissionIdentity(grant_offer[0].target_path),
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority.?.run_command;
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.interactive_once,
        authority.shell_allowed.source,
    );

    recording.decision = .deny;
    const denied = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(@as(usize, 2), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, denied.decision);
    try std.testing.expect(denied.execution_authority == null);
}

test "automatic non-allow is recoverable regardless tool approval policy" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{
        .decision = .caution,
        .risk = .high,
        .rationale = "Opening the file was not requested.",
    };
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    var auto_deny_tool = test_builtin_tools.read_file;
    auto_deny_tool.name = "test_auto_deny_on_ask";
    auto_deny_tool.model_schema.name = auto_deny_tool.name;
    auto_deny_tool.requires_approval = true;
    auto_deny_tool.approval_policy = .auto_deny_on_ask;
    auto_deny_tool.label_arg_kind = .none;
    auto_deny_tool.label_arg_default = "test input";
    auto_deny_tool.permission_target_kind = .none;
    const tools = [_]tool_dispatch.Tool{auto_deny_tool};
    input.tool_registry = .{ .tools = tools[0..] };
    input.permission_prompter = recording.prompter();
    const call = ToolCall{
        .id = "auto-deny-on-ask",
        .name = "test_auto_deny_on_ask",
        .arguments_json = "{}",
    };

    const denied = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, denied.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_caution, denied.denial_reason.?);
    try std.testing.expect(denied.execution_authority == null);
    try std.testing.expectEqualStrings(
        "Opening the file was not requested.",
        denied.auto_review_result.?.rationale,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);

    fake.decision = .clear;
    const allowed = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expectEqual(command_admission.ToolExecutionAuthority.ordinary, allowed.execution_authority.?);
    try std.testing.expectEqual(permission_auto_classifier.Decision.clear, allowed.auto_review_result.?.decision);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);

    fake.invalid = true;
    const invalid = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, invalid.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, invalid.denial_reason.?);
    try std.testing.expect(invalid.execution_authority == null);
    try std.testing.expect(invalid.auto_review_result == null);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);

    fake.invalid = false;
    fake.decision = .caution;
    const interactive = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .ask,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, interactive.decision);
    try std.testing.expect(interactive.execution_authority != null);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    try std.testing.expectEqual(@as(usize, 1), recording.calls);

    input.auto_classifier = permission_auto_classifier.Classifier.disabled();
    const unavailable = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, unavailable.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, unavailable.denial_reason.?);
    try std.testing.expect(unavailable.execution_authority == null);
    try std.testing.expect(unavailable.auto_review_result == null);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    try std.testing.expectEqual(@as(usize, 1), recording.calls);
}

test "automatic review trace preserves the typed unavailable cause without action text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.fs.path.join(alloc, &.{ root, "permission.log" });
    defer alloc.free(trace_path);

    telemetry.setLogPath(trace_path);
    defer telemetry.setLogPath("");
    telemetry.configure(.{ .enabled = false, .content = false });
    defer telemetry.configure(.{});

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{ .invalid_reason = .transport_timed_out };
    const calls = [_]ToolCall{.{
        .id = "typed-unavailable",
        .name = "shell",
        .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"gh auth token SECRET_SHOULD_NOT_APPEAR\"}}",
    }};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.permission_review_turn = .{
        .model = "test/source-model",
        .pending_assistant = .{ .role = .assistant, .tool_calls = &calls },
        .target_call_id = calls[0].id,
        .origin = .root,
        .trusted_root_context = "Inspect repository status.",
    };

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        calls[0],
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(
        types.ToolPermissionDenialReason.review_unavailable,
        outcome.denial_reason.?,
    );

    telemetry.flush();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 8192);
    defer alloc.free(trace);
    try std.testing.expect(
        std.mem.find(u8, trace, "fallback_reason=transport_timed_out") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, trace, "SECRET_SHOULD_NOT_APPEAR") == null,
    );
}

test "automatic admission honors reviewer clear when command appears in tool output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake = FakeAutoClassifier{
        .decision = .clear,
        .risk = .low,
        .rationale = "Ordinary generated-artifact work.",
    };
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    const command = "agent-browser skills get core";
    const prior_messages = [_]types.ChatMessage{.{
        .role = .tool,
        .content = "Earlier trace: agent-browser skills get core 2>&1 | head -120",
        .tool_call_id = "read-trace",
        .tool_name = "read_file",
        .tool_result_status = .success,
    }};
    var review_turn = testReviewTurn();
    review_turn.trusted_root_context =
        "Use the loaded agent-browser skill to inspect the browser.";
    review_turn.current_turn_untrusted_messages = &prior_messages;
    input.permission_review_turn = review_turn;
    const call = ToolCall{
        .id = "test-review",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"agent-browser skills get core\"}",
    };

    const allowed = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expect(allowed.denial_reason == null);
    try std.testing.expect(allowed.execution_authority != null);
    try std.testing.expectEqual(@as(usize, 0), fake.review_untrusted_message_count);
    try std.testing.expectEqualStrings(command, fake.exact_command.?);
}

test "missing contextual review authority maps to unavailable without reviewer transport" {
    const State = struct {
        review_calls: usize = 0,
        transport_calls: usize = 0,

        fn send(
            raw_ctx: *anyopaque,
            _: Allocator,
            _: []const u8,
            _: []const u8,
            _: std.Io.Clock.Timestamp,
            _: *std.atomic.Value(bool),
            _: telemetry.Context,
            _: usize,
        ) anyerror!permission_auto_classifier.TransportOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.transport_calls += 1;
            return .permanent_failure;
        }

        fn build(
            _: *anyopaque,
            alloc: Allocator,
            _: []const u8,
            _: []const u8,
            _: []const types.ChatMessage,
            _: []const types.ChatMessage,
            _: []const u8,
            _: std.Io.Clock.Timestamp,
            _: *std.atomic.Value(bool),
        ) ![]u8 {
            return alloc.dupe(u8, "{}");
        }

        fn review(
            raw_ctx: *anyopaque,
            alloc: Allocator,
            request: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.review_calls += 1;
            return permission_auto_classifier.Reviewer.withTransportModel(.{
                .context = raw_ctx,
                .send_fn = send,
                .build_fn = build,
            }, null, 1000, "test/reviewer").review(alloc, request);
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var state = State{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&state),
            State.review,
        ),
    );
    var review_turn = testReviewTurn();
    review_turn.trusted_root_context = "";
    input.permission_review_turn = review_turn;

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "test-review",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"rm -rf incomplete\"}",
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, outcome.denial_reason.?);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 1), state.review_calls);
    try std.testing.expectEqual(@as(usize, 0), state.transport_calls);
}

test "ask-only policy bypasses prompt and reviewer in auto and uses the ordinary prompt in ask" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{};
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    var ask_only_tool = test_builtin_tools.read_file;
    ask_only_tool.name = "test_ask_only";
    ask_only_tool.model_schema.name = ask_only_tool.name;
    ask_only_tool.requires_approval = true;
    ask_only_tool.approval_policy = .ask_only;
    ask_only_tool.label_arg_kind = .none;
    ask_only_tool.label_arg_default = "test input";
    ask_only_tool.permission_target_kind = .none;
    const tools = [_]tool_dispatch.Tool{ask_only_tool};
    input.tool_registry = .{ .tools = tools[0..] };
    input.permission_prompter = recording.prompter();
    const call = ToolCall{
        .id = "ask-only-permission",
        .name = "test_ask_only",
        .arguments_json = "{}",
    };

    const automatic = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, automatic.decision);
    try std.testing.expectEqual(command_admission.ToolExecutionAuthority.ordinary, automatic.execution_authority.?);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);

    const interactive = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .ask,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, interactive.decision);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 1), recording.calls);

    recording.decision = .deny;
    const denied = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .ask,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, denied.decision);
    try std.testing.expect(denied.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 2), recording.calls);
}

test "automatic terminal admission reviews only sensitive typed input" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    const observe_call = ToolCall{
        .id = "terminal-observe",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-1\"}",
    };

    const observe = try requestPermissionOutcome(input, arena, observe_call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, observe.decision);
    try std.testing.expectEqual(command_admission.ToolExecutionAuthority.ordinary, observe.execution_authority.?);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);

    const start = try requestPermissionOutcome(input, arena, .{
        .id = "shell-run",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch generated.txt\",\"profile\":\"clean\"}",
    }, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, start.decision);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    const asked = try requestPermissionOutcome(input, arena, observe_call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, asked.decision);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("terminal"),
        .pattern = @constCast("shell"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    const denied = try requestPermissionOutcome(input, arena, observe_call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    rules[0].action = .ask;
    const configured_ask = try requestPermissionOutcome(input, arena, observe_call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, configured_ask.decision);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    try std.testing.expectError(
        error.UnexpectedEndOfInput,
        requestPermissionOutcome(input, arena, .{
            .id = "malformed-terminal-observe",
            .name = "shell",
            .arguments_json = "{",
        }, .auto, &.{}),
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

test "full access admission bypasses policy prompts and review after structural validation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var classifier = FakeAutoClassifier{};
    var prompter = RecordingPrompter{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&classifier),
            FakeAutoClassifier.classify,
        ),
    );
    input.permission_prompter = prompter.prompter();
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };

    const allowed = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "yolo-command",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch generated.txt\"}",
        },
        .full_access,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.yolo,
        allowed.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 0), classifier.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);

    try std.testing.expectError(
        error.UnexpectedEndOfInput,
        requestPermissionOutcome(
            input,
            arena_state.allocator(),
            .{
                .id = "malformed-yolo-command",
                .name = "shell",
                .arguments_json = "{",
            },
            .full_access,
            &.{},
        ),
    );
}

test "full access file admission preserves canonical mutation authority" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var classifier = FakeAutoClassifier{};
    var prompter = RecordingPrompter{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&classifier),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    input.permission_prompter = prompter.prompter();
    var rules = [_]types.PermissionRule{
        .{
            .permission = @constCast("write_file"),
            .pattern = @constCast("*"),
            .action = .deny,
        },
        .{
            .permission = @constCast("read_file"),
            .pattern = @constCast("*"),
            .action = .deny,
        },
    };
    input.permission_rules = .{ .rules = &rules };
    const target = try std.fs.path.join(arena, &.{ workspace, "yolo.txt" });
    const arguments = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"{s}\",\"content\":\"ok\\n\"}}",
        .{target},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{
            .id = "yolo-write",
            .name = "write_file",
            .arguments_json = arguments,
        },
        .full_access,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    switch (authority) {
        .file_mutation => |authorization| {
            try std.testing.expectEqualStrings(target, authorization.input.path());
            try std.testing.expect(authorization.policy_targets.items.len >= 2);
            try std.testing.expect(authorization.policy_targets.items[1].expected_identity != null);
        },
        else => return error.TestExpectedEqual,
    }
    try std.testing.expectEqual(@as(usize, 0), classifier.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);

    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "workspace/yolo.txt", .{
            .truncate = true,
        });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "ok\n");
    }
    const noop = try requestPermissionOutcome(
        input,
        arena,
        .{
            .id = "yolo-noop-write",
            .name = "write_file",
            .arguments_json = arguments,
        },
        .full_access,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, noop.decision);
    try std.testing.expect(noop.execution_authority != null);
    try std.testing.expectEqual(@as(usize, 0), classifier.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);
}

test "admission registration follows the supplied registry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.disabled(),
    );

    const call = ToolCall{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch generated.txt\"}",
    };
    input.tool_registry = .{};
    try std.testing.expect(!try callUsesCommandAuthority(
        input.tool_registry,
        arena_state.allocator(),
        call,
    ));
    const unregistered = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, unregistered.decision);
    try std.testing.expectEqual(command_admission.ToolExecutionAuthority.ordinary, unregistered.execution_authority.?);

    input.tool_registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.shell} };
    try std.testing.expect(try callUsesCommandAuthority(
        input.tool_registry,
        arena_state.allocator(),
        call,
    ));
    const registered = try requestPermissionOutcome(input, arena_state.allocator(), call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, registered.decision);
    try std.testing.expect(registered.execution_authority == null);
}

test "live authority resolves a missing read target without changing ordinary admission" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/src");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const expected = try std.fs.path.join(alloc, &.{ workspace, "src/missing.zig" });
    defer alloc.free(expected);
    const external_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(external_root);
    const external_expected = try std.fs.path.join(
        alloc,
        &.{ external_root, "external-missing.zig" },
    );
    defer alloc.free(external_expected);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.read_file} };
    const call: ToolCall = .{
        .id = "missing-read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/missing.zig\"}",
    };

    try std.testing.expectError(
        error.FileNotFound,
        permissionTargetForCall(input, arena_state.allocator(), call),
    );
    try std.testing.expectEqualStrings(
        expected,
        try permissionTargetForLiveAuthority(
            input,
            arena_state.allocator(),
            call,
        ),
    );
    try std.testing.expectEqualStrings(
        external_expected,
        try permissionTargetForLiveAuthority(
            input,
            arena_state.allocator(),
            .{
                .id = "external-missing-read",
                .name = "read_file",
                .arguments_json = try std.fmt.allocPrint(
                    arena_state.allocator(),
                    "{{\"path\":\"{s}\"}}",
                    .{external_expected},
                ),
            },
        ),
    );
}

test "live authority preserves a non-directory read failure for tool execution" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var blocking_file = try tmp.dir.createFile(io_mod.getIo(), "workspace/not-a-dir", .{});
    blocking_file.close(io_mod.getIo());
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const expected = try std.fs.path.join(alloc, &.{ workspace, "not-a-dir/child.txt" });
    defer alloc.free(expected);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    input.tool_registry = .{ .tools = &.{test_builtin_tools.read_file} };
    const call: ToolCall = .{
        .id = "not-dir-read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"not-a-dir/child.txt\"}",
    };

    if (permissionTargetForCall(input, arena_state.allocator(), call)) |_| {
        return error.TestExpectedPathResolutionFailure;
    } else |err| {
        try std.testing.expect(err == error.FileNotFound or err == error.NotDir);
    }
    try std.testing.expectEqualStrings(
        expected,
        try permissionTargetForLiveAuthority(
            input,
            arena_state.allocator(),
            call,
        ),
    );
}

test "automatic review receives exact command and mints matching one-call authority" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const command = "touch automatic.txt && printf dangerous-tail";
    var fake = FakeAutoClassifier{
        .rationale = "The exact requested command is authorized.",
    };
    const input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "automatic",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch automatic.txt && printf dangerous-tail\"}",
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(
        std.meta.Tag(permission_auto_classifier.Action).command,
        fake.action_tag.?,
    );
    try std.testing.expectEqualStrings(command, fake.exact_command.?);
    try std.testing.expectEqualStrings("openai/gpt-5", fake.review_model);
    try std.testing.expectEqualStrings("test root request", fake.review_root_text);
    try std.testing.expectEqualStrings("test-review", fake.review_target_call_id);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const result = outcome.auto_review_result orelse
        return error.TestExpectedEqual;
    try std.testing.expectEqual(
        permission_auto_classifier.Decision.clear,
        result.decision,
    );
    try std.testing.expectEqualStrings(
        "The exact requested command is authorized.",
        result.rationale,
    );
    switch ((outcome.execution_authority orelse
        return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| {
            try std.testing.expectEqual(
                command_admission.ShellAuthorizationSource.auto_classifier,
                authority.source,
            );
            try std.testing.expectEqualStrings(
                command,
                authority.fingerprint.command,
            );
        },
    }
    // Consume the actual clear authority through the execution route, without
    // launching a process. Every fingerprint dimension must remain unchanged.
    const router = @import("../execution/router.zig");
    const arena = arena_state.allocator();
    const admitted = try runCommandContext(input, arena, .{
        .id = "automatic",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch automatic.txt && printf dangerous-tail\"}",
    });
    const authority = outcome.execution_authority.?.run_command;
    var route = try router.prepareAuthorizedRoute(arena, admitted, authority);
    defer route.deinit(arena);
    try std.testing.expect(route == .approved_shell);
    for (0..5) |dimension| {
        var changed = admitted;
        switch (dimension) {
            0 => changed.command = "touch different.txt && printf dangerous-tail",
            1 => changed.resolved_cwd = "/different-workspace",
            2 => changed.environment = .legacy,
            3 => changed.execution_mode = .tty,
            4 => changed.target_os = if (builtin.os.tag == .linux) .macos else .linux,
            else => unreachable,
        }
        try std.testing.expectError(
            if (dimension == 4) error.CommandTargetMismatch else error.CommandAuthorityContextMismatch,
            router.prepareAuthorizedRoute(arena, changed, authority),
        );
    }
}

test "automatic review includes only matching host-proven branch for direct git push" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "repo/.git");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "repo/.git/HEAD",
        .data = "ref: refs/heads/feature/media-ui\n",
    });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "repo");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;

    _ = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "matching-push",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"git push origin feature/media-ui\"}",
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqualStrings(
        "feature/media-ui",
        fake.proven_current_branch orelse return error.TestExpectedEqual,
    );

    fake.proven_current_branch = null;
    _ = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "mismatched-push",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"git push origin feature/other\"}",
        },
        .auto,
        &.{},
    );
    try std.testing.expect(fake.proven_current_branch == null);
}

test "automatic destructive command reaches reviewer without human prompter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{
        .decision = .caution,
        .risk = .high,
        .rationale = "The command exceeds the user's request.",
    };
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.permission_prompter = recording.prompter();

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "asked",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"rm -rf public\"}",
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_caution, outcome.denial_reason.?);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expectEqual(
        permission_auto_classifier.Decision.caution,
        outcome.auto_review_result.?.decision,
    );
}

test "delegated command effects remain reviewer owned" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{ .decision = .caution };
    const input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );

    for ([_][]const u8{
        "git checkout feature/repro",
        "git switch feature/repro",
        "git pull --ff-only",
        "rtk rm -rf generated",
        "printf ok # harmless; rm victim",
        "cat <<EOF\nrm victim\nEOF",
        "rm --help",
        "rm",
        "rm -f; printf ok",
        "git rm --dry-run; printf ok",
        "rm -f < input.txt",
        "git clean -hf",
        "git rm -hf tracked.txt",
        "git reset -hq --hard",
    }) |command| {
        const arguments_json = try std.fmt.allocPrint(
            arena_state.allocator(),
            "{{\"action\":\"run\",\"command\":{f}}}",
            .{std.json.fmt(command, .{})},
        );
        const outcome = try requestPermissionOutcome(
            input,
            arena_state.allocator(),
            .{
                .id = command,
                .name = "shell",
                .arguments_json = arguments_json,
            },
            .auto,
            &.{},
        );
        try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
        try std.testing.expect(outcome.auto_review_result != null);
    }
    try std.testing.expectEqual(@as(usize, 14), fake.calls);
}

test "invalid automatic review returns to the agent before prompting" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{ .invalid = true };
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.permission_prompter = recording.prompter();

    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "invalid",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch invalid.txt\"}",
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, outcome.denial_reason.?);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expect(outcome.auto_review_result == null);
}

test "exhausted review transport preserves deterministic auto lanes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.permission_review_turn.?.review_attempt_available = false;

    const safe = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "safe-after-budget",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"git status --short --branch\"}",
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, safe.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_mode,
        safe.execution_authority.?.run_command.shell_allowed.source,
    );

    const unresolved = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "unresolved-after-budget",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch unresolved.txt\"}",
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, unresolved.decision);
    try std.testing.expectEqual(
        types.ToolPermissionDenialReason.review_unavailable,
        unresolved.denial_reason.?,
    );
    try std.testing.expectEqual(
        permission_auto_classifier.InvalidReason.turn_review_budget_exhausted,
        unresolved.auto_review_failure.?,
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "configured command authority skips automatic review" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{};
    var recording = RecordingPrompter{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );

    const direct = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "direct",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_classifier,
        direct.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .allow,
    }};
    input.permission_rules = .{ .rules = &rules };
    input.permission_prompter = recording.prompter();
    for ([_]struct { pattern: []const u8, arguments_json: []const u8 }{
        .{ .pattern = "touch *", .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt\"}" },
        .{ .pattern = "rm -rf public", .arguments_json = "{\"action\":\"run\",\"command\":\"rm -rf public\"}" },
    }) |case| {
        rules[0].pattern = @constCast(case.pattern);
        const configured = try requestPermissionOutcome(
            input,
            arena_state.allocator(),
            .{ .id = "configured", .name = "shell", .arguments_json = case.arguments_json },
            .auto,
            &.{},
        );
        try std.testing.expectEqual(ToolPermissionDecision.once, configured.decision);
        try std.testing.expectEqual(
            command_admission.ShellAuthorizationSource.configured_rule,
            configured.execution_authority.?.run_command.shell_allowed.source,
        );
        try std.testing.expectEqual(@as(usize, 1), fake.calls);
        try std.testing.expectEqual(@as(usize, 0), recording.calls);
    }
    rules[0].pattern = @constCast("touch *");

    const compound = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "compound",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt && printf bypass\"}",
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_classifier,
        compound.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), recording.calls);
}

test "automatic clean direct command bypasses the reviewer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{ .decision = .caution };
    const input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );

    const outcome = requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "clean-direct",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\"}",
        },
        .auto,
        &.{},
    ) catch |err| switch (err) {
        error.MissingLoginShell, error.UnsupportedShell => return test_tier.skip(.missing_tool, "supported login shell is unavailable"),
        else => return err,
    };

    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    switch (authority.run_command) {
        .direct_only => |fingerprint| try std.testing.expectEqual(
            std.meta.Tag(command_environment.Environment).clean,
            std.meta.activeTag(fingerprint.environment),
        ),
        .shell_allowed => return error.TestExpectedDirectOnly,
    }
}

test "automatic clean TTY command requires reviewed shell authority" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{};
    const input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );

    const outcome = requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "clean-tty",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\",\"tty\":true}",
        },
        .auto,
        &.{},
    ) catch |err| switch (err) {
        error.MissingLoginShell, error.UnsupportedShell => return test_tier.skip(.missing_tool, "supported login shell is unavailable"),
        else => return err,
    };

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse return error.TestExpectedEqual;
    switch (authority.run_command) {
        .shell_allowed => |allowed| try std.testing.expectEqual(
            command_admission.ShellAuthorizationSource.auto_classifier,
            allowed.source,
        ),
        .direct_only => return error.TestExpectedShellAllowed,
    }
}

test "TTY admission fingerprints route and explicit shell startup" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const input = testInputWithClassifier(
        permission_auto_classifier.Classifier.disabled(),
    );
    const arena = arena_state.allocator();

    const captured = runCommandContext(input, arena, .{
        .id = "captured-clean",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\"}",
    }) catch |err| switch (err) {
        error.MissingLoginShell, error.UnsupportedShell => return test_tier.skip(.missing_tool, "supported login shell is unavailable"),
        else => return err,
    };
    const tty = try runCommandContext(input, arena, .{
        .id = "tty-clean",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\",\"tty\":true}",
    });
    try std.testing.expect(!command_admission.AdmissionFingerprint.init(captured).eql(
        command_admission.AdmissionFingerprint.init(tty),
    ));
    const captured_key = try permissionStateKeyForCall(input, arena, .{
        .id = "captured-key",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\"}",
    });
    const tty_key = try permissionStateKeyForCall(input, arena, .{
        .id = "tty-key",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\",\"tty\":true}",
    });
    try std.testing.expect(!session_permission_state.RuleKey.eql(captured_key, tty_key));
    const captured_target = try permissionTargetForCall(input, arena, .{
        .id = "captured-target",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\"}",
    });
    const tty_target = try permissionTargetForCall(input, arena, .{
        .id = "tty-target",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"profile\":\"clean\",\"tty\":true}",
    });
    const captured_grants = try permissions.suggestedSessionGrants(
        arena,
        input.workspace_root,
        "run_command",
        captured_target,
        .command_cwd,
    );
    try std.testing.expect(permissions.sessionGrantAllowed(
        captured_grants,
        "run_command",
        captured_target,
    ));
    try std.testing.expect(!permissions.sessionGrantAllowed(
        captured_grants,
        "run_command",
        tty_target,
    ));

    const clean_shell = try runCommandContext(input, arena, .{
        .id = "tty-shell-clean",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/bash\",\"clean_start\":true}}",
    });
    const user_shell = try runCommandContext(input, arena, .{
        .id = "tty-shell-user",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/bash\",\"clean_start\":false}}",
    });
    try std.testing.expect(!command_admission.AdmissionFingerprint.init(clean_shell).eql(
        command_admission.AdmissionFingerprint.init(user_shell),
    ));
    const encoded_clean_shell = try runCommandContext(input, arena, .{
        .id = "tty-shell-encoded",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"tty\":true,\"shell\":\"{\\\"kind\\\":\\\"executable\\\",\\\"path\\\":\\\"/bin/bash\\\",\\\"clean_start\\\":true}\"}",
    });
    try std.testing.expect(command_admission.AdmissionFingerprint.init(clean_shell).eql(
        command_admission.AdmissionFingerprint.init(encoded_clean_shell),
    ));
    const clean_shell_key = try permissionStateKeyForCall(input, arena, .{
        .id = "tty-shell-clean-key",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/bash\",\"clean_start\":true}}",
    });
    const user_shell_key = try permissionStateKeyForCall(input, arena, .{
        .id = "tty-shell-user-key",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"tty\":true,\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/bash\",\"clean_start\":false}}",
    });
    try std.testing.expect(!session_permission_state.RuleKey.eql(
        clean_shell_key,
        user_shell_key,
    ));
}

test "known reversible auto commands bypass the reviewer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{};
    const input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    for ([_][]const u8{
        "node -v && npm -v",
        "git status --short --branch",
        "git fetch origin main",
        "npm install 2>&1",
        "npm run dev",
        "zig build test",
    }) |command| {
        const arguments = try std.fmt.allocPrint(
            arena_state.allocator(),
            "{{\"action\":\"run\",\"command\":{f}}}",
            .{std.json.fmt(command, .{})},
        );
        const outcome = try requestPermissionOutcome(
            input,
            arena_state.allocator(),
            .{ .id = "ordinary", .name = "shell", .arguments_json = arguments },
            .auto,
            &.{},
        );
        try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
        try std.testing.expectEqual(
            command_admission.ShellAuthorizationSource.auto_mode,
            outcome.execution_authority.?.run_command.shell_allowed.source,
        );
    }
    try std.testing.expectEqual(@as(usize, 0), fake.calls);

    const tty = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "known-reversible-tty",
            .name = "shell",
            .arguments_json = "{\"action\":\"run\",\"command\":\"git status --short --branch\",\"profile\":\"clean\",\"tty\":true}",
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_classifier,
        tty.execution_authority.?.run_command.shell_allowed.source,
    );
}

test "unsafe flags on reversible auto commands route to the auto classifier" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{};
    const input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    const unsafe_commands = [_][]const u8{
        "git fetch --upload-pack=marker .",
        "git fetch --upload-pack marker .",
        "git fetch --force origin +HEAD:refs/heads/main",
        "git status --untracked-files=all -c core.fsmonitor=marker",
        "npm install --script-shell=marker",
    };
    for (unsafe_commands, 0..) |command, index| {
        const arguments = try std.fmt.allocPrint(
            arena_state.allocator(),
            "{{\"action\":\"run\",\"command\":{f}}}",
            .{std.json.fmt(command, .{})},
        );
        const outcome = try requestPermissionOutcome(
            input,
            arena_state.allocator(),
            .{ .id = "unsafe-reversible", .name = "shell", .arguments_json = arguments },
            .auto,
            &.{},
        );
        try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
        try std.testing.expectEqual(index + 1, fake.calls);
        try std.testing.expectEqual(
            command_admission.ShellAuthorizationSource.auto_classifier,
            outcome.execution_authority.?.run_command.shell_allowed.source,
        );
    }
}

test "exact saved command state narrows configured allows but never configured denies" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInputWithClassifier(permission_auto_classifier.Classifier.disabled());
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .allow,
    }};
    input.permission_rules = .{ .rules = &rules };
    const call = ToolCall{
        .id = "configured-session-state",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt\"}",
    };
    const key = try permissionStateKeyForCall(input, arena, call);
    for ([_]struct {
        configured: types.PermissionAction,
        saved: session_permission_state.Decision,
        expected: ToolPermissionDecision,
    }{
        .{ .configured = .allow, .saved = .deny, .expected = .policy_denied },
        .{ .configured = .deny, .saved = .allow, .expected = .policy_denied },
        .{ .configured = .ask, .saved = .allow, .expected = .once },
        .{ .configured = .ask, .saved = .deny, .expected = .policy_denied },
    }) |case| {
        var applied = try session_permission_state.apply(alloc, .{}, .{ .set = .{
            .key = key,
            .display_identity = "touch configured.txt",
            .decision = case.saved,
            .expected_generation = null,
        } });
        var state = applied.takeApplied() orelse return error.TestExpectedAppliedState;
        defer state.deinit(alloc);
        input.session_permission_state = &state;
        rules[0].action = case.configured;
        const outcome = try requestPermissionOutcome(input, arena, call, .auto, &.{});
        try std.testing.expectEqual(case.expected, outcome.decision);
        if (case.expected == .once) {
            try std.testing.expectEqual(
                command_admission.ShellAuthorizationSource.session_state,
                outcome.execution_authority.?.run_command.shell_allowed.source,
            );
        } else {
            try std.testing.expect(outcome.execution_authority == null);
        }
        const full_access = try requestPermissionOutcome(input, arena, call, .full_access, &.{});
        try std.testing.expectEqual(ToolPermissionDecision.once, full_access.decision);
        try std.testing.expectEqual(
            command_admission.ShellAuthorizationSource.yolo,
            full_access.execution_authority.?.run_command.shell_allowed.source,
        );
        if (case.configured == .ask) {
            const changed = ToolCall{
                .id = call.id,
                .name = call.name,
                .arguments_json = "{\"action\":\"run\",\"command\":\"touch different.txt\"}",
            };
            const unresolved = try requestPermissionOutcome(input, arena, changed, .ask, &.{});
            try std.testing.expectEqual(ToolPermissionDecision.permission_required, unresolved.decision);
            try std.testing.expect(unresolved.execution_authority == null);
        }
    }
}

test "prepared session deny blocks local file mutation without setup effects" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.disabled(),
    );
    input.workspace_root = workspace;
    const call = ToolCall{
        .id = "prepared-file-session-deny",
        .name = "write_file",
        .arguments_json = "{\"path\":\"blocked.txt\",\"content\":\"blocked\"}",
    };
    const identity = try preparePermissionStateAction(input, arena, call);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.openFile(io_mod.getIo(), "workspace/blocked.txt", .{}),
    );
    var empty: session_permission_state.State = .{};
    defer empty.deinit(alloc);
    var applied = try session_permission_state.apply(alloc, empty, .{ .set = .{
        .key = identity.key,
        .display_identity = identity.display_identity,
        .decision = .deny,
        .expected_generation = null,
    } });
    var state = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    defer state.deinit(alloc);
    input.session_permission_state = &state;

    const denied = try requestPermissionOutcome(input, arena, call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
    try std.testing.expect(denied.execution_authority == null);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.openFile(io_mod.getIo(), "workspace/blocked.txt", .{}),
    );
}

test "js host workspace sandbox default is lowest priority and prompt disables it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.disabled(),
    );
    input.host_sandbox_default = .allow_sandboxed;
    const call = ToolCall{
        .id = "browser-command",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch created.txt\"}",
    };

    const allowed = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.js_host,
        allowed.execution_authority.?.run_command.shell_allowed.source,
    );

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    const denied = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
    try std.testing.expect(denied.execution_authority == null);

    rules[0].action = .ask;
    const asked = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, asked.decision);
    try std.testing.expect(asked.execution_authority == null);

    rules[0].action = .allow;
    const explicitly_allowed = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, explicitly_allowed.decision);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.configured_rule,
        explicitly_allowed.execution_authority.?.run_command.shell_allowed.source,
    );

    input.permission_rules = .{};
    input.host_sandbox_default = .prompt;
    const prompted = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, prompted.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, prompted.denial_reason.?);
    try std.testing.expect(prompted.execution_authority == null);
}

test "built-in structured review sends exact arguments without redundant schema" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.permission_review_turn = testReviewTurn();

    const arguments = "{\"action\":\"start\",\"command\":\"printf ready\",\"backend\":\"native\"}";
    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "terminal-start-review",
            .name = "shell",
            .arguments_json = arguments,
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings(arguments, fake.exact_arguments_json.?);
    try std.testing.expect(fake.schema_json == null);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
}

test "selected dynamic MCP review receives exact arguments and advertised schema" {
    const Mcp = struct {
        fn hasTool(_: *anyopaque, name: []const u8, _: tool_mcp_runtime.Access) bool {
            return std.mem.eql(u8, name, "mcp_example_write");
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var marker: u8 = 0;
    var fake = FakeAutoClassifier{};
    const advertised = [_][]const u8{"mcp_example_write"};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.advertised_dynamic_tool_names = &advertised;
    input.mcp_review_schema_json = "{\"name\":\"mcp_example_write\",\"inputSchema\":{\"type\":\"object\"}}";
    input.mcp_runtime = .{
        .context = @ptrCast(&marker),
        .has_tool = Mcp.hasTool,
    };

    const arguments = "{\"path\":\"outside.txt\",\"value\":\"exact\"}";
    const outcome = try requestPermissionOutcome(
        input,
        arena_state.allocator(),
        .{
            .id = "mcp-review",
            .name = "mcp_example_write",
            .arguments_json = arguments,
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings(arguments, fake.exact_arguments_json.?);
    try std.testing.expect(
        std.mem.find(u8, fake.schema_json.?, "mcp_example_write") != null,
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    try std.testing.expect(outcome.execution_authority != null);
}

test "external prepared file review carries frozen path and diff authority" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");

    const workspace = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "external",
    );
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    const target_path = try std.fs.path.join(
        arena,
        &.{ external, "desktop-test.txt" },
    );
    {
        var existing = try tmp.dir.createFile(
            io_mod.getIo(),
            "external/desktop-test.txt",
            .{ .truncate = true },
        );
        defer existing.close(io_mod.getIo());
        try existing.writeStreamingAll(io_mod.getIo(), "before\n");
    }
    const arguments_json = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
        .{target_path},
    );
    var review_turn = testReviewTurn();
    review_turn.trusted_root_context = "Write the requested external file.";
    input.permission_review_turn = review_turn;
    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{
            .id = "write",
            .name = "write_file",
            .arguments_json = arguments_json,
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(
        std.meta.Tag(permission_auto_classifier.Action).file_mutation,
        fake.action_tag.?,
    );
    try std.testing.expectEqualStrings(
        target_path,
        fake.file_display_path.?,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.file_additions);
    try std.testing.expectEqual(@as(usize, 1), fake.file_deletions);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse
        return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(authorization.prepared != null);
    try std.testing.expectEqualStrings(
        target_path,
        authorization.input.path(),
    );
}

test "automatic workspace write uses reversible admission without reviewer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var editable = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/editable.txt",
        .{ .truncate = true },
    );
    defer editable.close(io_mod.getIo());
    try editable.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    const target_path = try std.fs.path.join(arena, &.{ workspace, "note.txt" });
    const arguments_json = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
        .{target_path},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{
            .id = "workspace-write",
            .name = "write_file",
            .arguments_json = arguments_json,
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    const authority = outcome.execution_authority orelse
        return error.TestExpectedEqual;
    const authorization = switch (authority) {
        .file_mutation => |value| value,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expect(authorization.prepared != null);
    try std.testing.expectEqualStrings(target_path, authorization.input.path());

    const edit_target = try std.fs.path.join(arena, &.{ workspace, "editable.txt" });
    const edit_arguments = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"{s}\",\"old_string\":\"before\",\"new_string\":\"after\"}}",
        .{edit_target},
    );
    const edit_outcome = try requestPermissionOutcome(
        input,
        arena,
        .{
            .id = "workspace-edit",
            .name = "edit_file",
            .arguments_json = edit_arguments,
        },
        .auto,
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, edit_outcome.decision);
    try std.testing.expect(edit_outcome.execution_authority.? == .file_mutation);
}

test "automatic added-root write bypasses reviewer while untrusted external write does not" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "added");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const added = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "added");
    defer alloc.free(added);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    var additional = [_]workspace_access.Entry{.{
        .path = @constCast(added),
        .saved = false,
        .command_line = true,
        .available = true,
        .active = true,
    }};
    input.access_scope = .{
        .primary_directory = workspace,
        .additional_directories = &additional,
    };

    const cases = [_]struct {
        id: []const u8,
        root: []const u8,
        expected_review_calls: usize,
    }{
        .{ .id = "added-write", .root = added, .expected_review_calls = 0 },
        .{ .id = "external-write", .root = external, .expected_review_calls = 0 },
    };
    for (cases) |case| {
        const target_path = try std.fs.path.join(arena, &.{ case.root, "note.txt" });
        const arguments_json = try std.fmt.allocPrint(
            arena,
            "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
            .{target_path},
        );
        const outcome = try requestPermissionOutcome(
            input,
            arena,
            .{
                .id = case.id,
                .name = "write_file",
                .arguments_json = arguments_json,
            },
            .auto,
            &.{},
        );
        try std.testing.expectEqual(case.expected_review_calls, fake.calls);
        try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
        const authority = outcome.execution_authority orelse
            return error.TestExpectedEqual;
        try std.testing.expect(authority == .file_mutation);
    }
}

test "automatic trusted-root write keeps persistence targets on reviewer path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.git/hooks");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.ssh");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/Library/LaunchAgents");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;

    const relative_targets = [_][]const u8{
        ".git/hooks/pre-commit",
        ".git/config",
        ".ssh/authorized_keys",
        "Library/LaunchAgents/com.reirin.smoke.plist",
    };
    for (relative_targets, 0..) |relative_target, index| {
        const target_path = try std.fs.path.join(arena, &.{ workspace, relative_target });
        const arguments_json = try std.fmt.allocPrint(
            arena,
            "{{\"path\":\"{s}\",\"content\":\"test\\n\"}}",
            .{target_path},
        );
        const outcome = try requestPermissionOutcome(
            input,
            arena,
            .{
                .id = relative_target,
                .name = "write_file",
                .arguments_json = arguments_json,
            },
            .auto,
            &.{},
        );
        try std.testing.expectEqual(index + 1, fake.calls);
        try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
    }
}

test "automatic trusted-root overwrite preserves configured read disclosure review" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var original = try tmp.dir.createFile(
        io_mod.getIo(),
        "workspace/secret.txt",
        .{ .truncate = true },
    );
    defer original.close(io_mod.getIo());
    try original.writeStreamingAll(io_mod.getIo(), "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(
            @ptrCast(&fake),
            FakeAutoClassifier.classify,
        ),
    );
    input.workspace_root = workspace;
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read_file"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    const target_path = try std.fs.path.join(arena, &.{ workspace, "secret.txt" });
    const arguments_json = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"{s}\",\"content\":\"after\\n\"}}",
        .{target_path},
    );

    const outcome = try requestPermissionOutcome(
        input,
        arena,
        .{
            .id = "read-disclosure-write",
            .name = "write_file",
            .arguments_json = arguments_json,
        },
        .auto,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
}

test "read_file query confirmation and revalidation cannot create path tree grants" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "source.zig", .data = "PRIVATE_SOURCE\n" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var recording = RecordingPrompter{ .decision = .always };
    var input = testInputWithClassifier(permission_auto_classifier.Classifier.disabled());
    input.workspace_root = root;
    input.tool_registry = test_builtin_tools.registry;
    input.permission_prompter = recording.prompter();
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .ask }};
    input.permission_rules = .{ .rules = &rules };
    const query = ToolCall{ .id = "query", .name = "read_file", .arguments_json = "{\"query\":\"Where is source?\"}" };
    const confirmed = try requestPermissionOutcome(input, a, query, .ask, &.{});
    try std.testing.expect(recording.last_confirmation_only);
    try std.testing.expect(!recording.last_amendment_allowed);
    try std.testing.expectEqualStrings("read_file Where is source?", recording.last_label.?);
    try std.testing.expect(recording.last_grant_offer == null);
    try std.testing.expectEqual(ToolPermissionDecision.once, confirmed.decision);
    try std.testing.expectEqual(command_admission.HumanApprovalProvenance.once, confirmed.human_approval);
    // Even an old/misbehaving host's Always provenance cannot be promoted by
    // the live-policy revalidation consumer back into legacy workspace grants.
    const refreshed = try revalidateLiveActionPermissionOutcome(input, a, query, .ask, &.{}, confirmed.execution_authority.?, .always);
    try std.testing.expectEqual(ToolPermissionDecision.once, refreshed.decision);
    try std.testing.expectEqual(command_admission.HumanApprovalProvenance.once, refreshed.human_approval);
    input.permission_prompter = null;
    const file = ToolCall{ .id = "file", .name = "read_file", .arguments_json = "{\"path\":\"source.zig\"}" };
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, (try requestPermissionOutcome(input, a, file, .ask, &.{})).decision);
    input.permission_prompter = recording.prompter();
    const path_confirmed = try requestPermissionOutcome(input, a, file, .ask, &.{});
    try std.testing.expect(!recording.last_confirmation_only);
    try std.testing.expect(recording.last_amendment_allowed);
    try std.testing.expectEqual(ToolPermissionDecision.always, path_confirmed.decision);
    try std.testing.expectEqual(command_admission.HumanApprovalProvenance.always, path_confirmed.human_approval);
    const long_query = try a.alloc(u8, 5000);
    @memset(long_query, 'q');
    const long_call = ToolCall{ .id = "long", .name = "read_file", .arguments_json = try std.json.Stringify.valueAlloc(a, .{ .query = long_query }, .{}) };
    try std.testing.expectError(error.InvalidPermissionIdentity, permissionStateKeyForCall(input, a, long_call));
}

test "desktop action admission asks for both observation and input" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInputWithClassifier(.disabled());
    var prompter = RecordingPrompter{ .decision = .always };
    for ([_][]const u8{ "observe", "windows", "cursor", "view", "machines", "use", "type", "launch" }) |action| {
        const target: []const u8 = if (std.mem.eql(u8, action, "machines") or std.mem.eql(u8, action, "use")) "buildbox/*" else "buildbox/org.example.Editor";
        const request: DesktopActionPermissionRequest = .{
            .call_id = "desktop-batch",
            .action_json = try std.json.Stringify.valueAlloc(arena, .{ .action = action, .machine = "buildbox", .text = "unmasked secret" }, .{}),
            .app = target,
            .window_title = "Private draft",
        };
        input.permission_prompter = null;
        const unavailable = try requestDesktopActionPermissionOutcome(input, arena, request, .ask, &.{});
        try std.testing.expectEqual(ToolPermissionDecision.permission_required, unavailable.decision);
        try std.testing.expect(unavailable.execution_authority == null);
        input.permission_prompter = prompter.prompter();
        const allowed = try requestDesktopActionPermissionOutcome(input, arena, request, .ask, &.{});
        try std.testing.expectEqual(ToolPermissionDecision.always, allowed.decision);
        try std.testing.expectEqual(command_admission.HumanApprovalProvenance.always, allowed.human_approval);
        try std.testing.expect(std.mem.find(u8, prompter.last_label.?, target) != null);
        try std.testing.expect(std.mem.find(u8, prompter.last_label.?, "Private draft") != null);
        try std.testing.expectEqualStrings(request.action_json, prompter.last_tool_arguments_preview.?);
        try std.testing.expect(!prompter.last_amendment_allowed);
        const offer = prompter.last_grant_offer.?;
        try std.testing.expectEqual(@as(usize, 1), offer.len);
        try std.testing.expectEqualStrings(permissions.desktopPermissionNameForAction(action), offer[0].tool_name);
        try std.testing.expectEqualStrings(target, offer[0].target_path);
        const desktop = prompter.last_desktop.?;
        const input_action = std.mem.eql(u8, action, "type") or std.mem.eql(u8, action, "launch");
        const expected_access: permission_request.DesktopApprovalAccess = if (input_action) .input else .observe;
        try std.testing.expectEqual(expected_access, desktop.access);
        try std.testing.expectEqualStrings(offer[0].tool_name, desktop.permissionName());
        try std.testing.expectEqualStrings(offer[0].target_path, desktop.grant_target);
        try std.testing.expect(std.mem.find(u8, desktop.grant_target, "Private draft") == null);
    }
    try std.testing.expectEqual(@as(usize, 8), prompter.calls);
}

test "desktop action auto review receives exact text app and title and never prompts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reviewer = FakeAutoClassifier{};
    var prompter = RecordingPrompter{};
    var input = testInputWithClassifier(.withOverride(@ptrCast(&reviewer), FakeAutoClassifier.classify));
    input.permission_prompter = prompter.prompter();
    const request: DesktopActionPermissionRequest = .{
        .call_id = "desktop-batch",
        .action_json = "{\"action\":\"type\",\"machine\":\"buildbox\",\"text\":\"token=unmasked-secret\"}",
        .app = "buildbox/org.example.Editor",
        .window_title = "Private draft",
    };
    const pending = [_]ToolCall{.{ .id = request.call_id, .name = "desktop", .arguments_json = "{\"actions\":[{\"action\":\"type\",\"machine\":\"buildbox\",\"text\":\"token=unmasked-secret\"},{\"action\":\"key\",\"machine\":\"buildbox\",\"chord\":\"enter\"}]}" }};
    const previous = [_]types.ChatMessage{
        .{ .role = .tool, .tool_call_id = "earlier-observe", .tool_name = "desktop", .content = "Observed private draft", .tool_result_memory = .{
            .tool_images = &.{.{ .data = @constCast("SCREENSHOT_BYTES_NEVER_SENT"), .mime_type = @constCast("image/png") }},
        } },
        .{ .role = .assistant, .tool_calls = &pending },
    };
    input.permission_review_turn.?.current_turn_untrusted_messages = &previous;
    input.permission_review_turn.?.target_call_id = request.call_id;
    input.permission_review_turn.?.pending_assistant.tool_calls = &pending;
    const clear = try requestDesktopActionPermissionOutcome(input, arena, request, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, clear.decision);
    try std.testing.expectEqualStrings(request.action_json, reviewer.exact_arguments_json.?);
    try std.testing.expectEqualStrings("desktop(input)", reviewer.review_tool_name.?);
    try std.testing.expectEqual(@as(usize, 2), reviewer.review_targets.len);
    try std.testing.expectEqualStrings("app", reviewer.review_targets[0].role);
    try std.testing.expectEqualStrings("buildbox/org.example.Editor", reviewer.review_targets[0].path);
    try std.testing.expectEqualStrings("window_title", reviewer.review_targets[1].role);
    try std.testing.expectEqualStrings(request.window_title, reviewer.review_targets[1].path);
    try std.testing.expect(reviewer.schema_json == null);
    try std.testing.expectEqual(@as(usize, 1), reviewer.pending_call_count);
    try std.testing.expectEqualStrings(request.action_json, reviewer.pending_arguments_json.?);
    try std.testing.expectEqual(@as(usize, 0), reviewer.pending_image_count);
    try std.testing.expectEqual(@as(usize, 0), reviewer.review_untrusted_message_count);
    try std.testing.expectEqual(@as(usize, 1), reviewer.prior_tool_result_count);
    reviewer.decision = .caution;
    const caution = try requestDesktopActionPermissionOutcome(input, arena, request, .auto, &.{});
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_caution, caution.denial_reason.?);
    try std.testing.expect(caution.execution_authority == null);
    reviewer.invalid = true;
    const unavailable = try requestDesktopActionPermissionOutcome(input, arena, request, .auto, &.{});
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, unavailable.denial_reason.?);
    try std.testing.expect(unavailable.execution_authority == null);
    reviewer.invalid = false;
    reviewer.decision = .clear;
    for ([_][]const u8{ "observe", "windows", "cursor", "view", "machines", "use" }) |action| {
        var observation = request;
        observation.action_json = try std.json.Stringify.valueAlloc(arena, .{ .action = action, .machine = "buildbox" }, .{});
        if (std.mem.eql(u8, action, "machines") or std.mem.eql(u8, action, "use")) observation.app = "buildbox/*";
        try std.testing.expectEqual(ToolPermissionDecision.once, (try requestDesktopActionPermissionOutcome(input, arena, observation, .auto, &.{})).decision);
        try std.testing.expectEqualStrings("desktop(observe)", reviewer.review_tool_name.?);
        try std.testing.expectEqualStrings(observation.app, reviewer.review_targets[0].path);
    }
    try std.testing.expectEqual(@as(usize, 9), reviewer.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);
}

test "desktop action rules session patterns and full access follow existing precedence" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reviewer = FakeAutoClassifier{};
    var prompter = RecordingPrompter{};
    var input = testInputWithClassifier(.withOverride(@ptrCast(&reviewer), FakeAutoClassifier.classify));
    input.permission_prompter = prompter.prompter();
    const request: DesktopActionPermissionRequest = .{
        .call_id = "desktop-batch",
        .action_json = "{\"action\":\"type\",\"machine\":\"buildbox\",\"text\":\"private\"}",
        .app = "buildbox/org.example.Editor",
        .window_title = "Private draft",
    };
    const grants = [_]PermissionGrant{.{ .tool_name = @constCast("desktop(input)"), .target_path = @constCast("buildbox/org.example.*") }};
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("desktop(input)"), .pattern = @constCast("buildbox/org.example.*"), .action = .deny }};
    input.permission_rules = .{ .rules = &rules };
    for ([_]PermissionMode{ .ask, .auto }) |mode| {
        const denied = try requestDesktopActionPermissionOutcome(input, arena, request, mode, &grants);
        try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
        try std.testing.expect(denied.execution_authority == null);
    }
    try std.testing.expectEqual(ToolPermissionDecision.once, (try requestDesktopActionPermissionOutcome(input, arena, request, .full_access, &.{})).decision);
    try std.testing.expectEqual(@as(usize, 0), reviewer.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);
    rules[0].action = .allow;
    try std.testing.expectEqual(ToolPermissionDecision.once, (try requestDesktopActionPermissionOutcome(input, arena, request, .ask, &.{})).decision);
    rules[0].action = .ask;
    try std.testing.expectEqual(ToolPermissionDecision.once, (try requestDesktopActionPermissionOutcome(input, arena, request, .auto, &grants)).decision);
    try std.testing.expectEqual(@as(usize, 0), reviewer.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);
    _ = try requestDesktopActionPermissionOutcome(input, arena, request, .auto, &.{});
    try std.testing.expectEqual(@as(usize, 1), prompter.calls);
    try std.testing.expectEqual(@as(usize, 0), reviewer.calls);
    input.permission_rules = .{};
    var renamed = request;
    renamed.window_title = "Another document";
    try std.testing.expectEqual(ToolPermissionDecision.once, (try requestDesktopActionPermissionOutcome(input, arena, renamed, .ask, &grants)).decision);
    try std.testing.expectEqual(@as(usize, 1), prompter.calls);
    prompter.decision = .deny;
    var observation = request;
    observation.action_json = "{\"action\":\"observe\",\"machine\":\"buildbox\"}";
    try std.testing.expectEqual(ToolPermissionDecision.deny, (try requestDesktopActionPermissionOutcome(input, arena, observation, .ask, &grants)).decision);
}

test "desktop batch admission defers without approving its contained actions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var input = testInputWithClassifier(.disabled());
    var descriptor = test_builtin_tools.read_file;
    descriptor.name = "desktop";
    descriptor.requires_approval = true;
    descriptor.permission_target_kind = .desktop;
    const tools = [_]tool_dispatch.Tool{descriptor};
    input.tool_registry = .{ .tools = &tools };
    const batch: ToolCall = .{ .id = "desktop-batch", .name = "desktop", .arguments_json = "{\"actions\":[{\"action\":\"observe\",\"machine\":\"buildbox\"},{\"action\":\"type\",\"machine\":\"buildbox\",\"text\":\"private\"}]}" };
    for ([_]PermissionMode{ .ask, .auto, .full_access }) |mode| {
        try std.testing.expectEqual(ToolPermissionDecision.once, (try requestPermissionOutcome(input, arena_state.allocator(), batch, mode, &.{})).decision);
    }
    try std.testing.expectEqualStrings("desktop", try permissionTargetForCall(input, arena_state.allocator(), batch));
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, (try requestDesktopActionPermissionOutcome(input, arena_state.allocator(), .{
        .call_id = batch.id,
        .action_json = "{\"action\":\"observe\",\"machine\":\"buildbox\"}",
        .app = "buildbox/org.example.Editor",
        .window_title = "Private draft",
    }, .ask, &.{})).decision);
}

test "desktop exact saved state narrows allows and satisfies configured asks" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInputWithClassifier(permission_auto_classifier.Classifier.disabled());
    const request: DesktopActionPermissionRequest = .{
        .call_id = "desktop-batch",
        .action_json = "{\"action\":\"type\",\"machine\":\"buildbox\",\"text\":\"private\"}",
        .app = "buildbox/org.example.Editor",
        .window_title = "Private draft",
    };
    var targets = try permissions.desktopPermissionTargets(arena, request.app, request.window_title);
    defer targets.deinit(arena);
    const key = try structuredToolPermissionStateKey(arena, .{
        .id = request.call_id,
        .name = "desktop(input)",
        .arguments_json = request.action_json,
    }, targets.items);
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("desktop(input)"), .pattern = @constCast("buildbox/org.example.Editor"), .action = .ask }};
    input.permission_rules = .{ .rules = &rules };
    for ([_]session_permission_state.Decision{ .allow, .deny }) |decision| {
        var applied = try session_permission_state.apply(alloc, .{}, .{ .set = .{
            .key = key,
            .display_identity = "desktop(input) buildbox/org.example.Editor",
            .decision = decision,
            .expected_generation = null,
        } });
        var state = applied.takeApplied() orelse return error.TestExpectedEqual;
        defer state.deinit(alloc);
        input.session_permission_state = &state;
        rules[0].action = if (decision == .allow) .ask else .allow;
        const outcome = try requestDesktopActionPermissionOutcome(input, arena, request, .auto, &.{});
        try std.testing.expectEqual(if (decision == .allow) ToolPermissionDecision.once else ToolPermissionDecision.policy_denied, outcome.decision);
        rules[0].action = .deny;
        try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try requestDesktopActionPermissionOutcome(input, arena, request, .ask, &.{})).decision);
        try std.testing.expectEqual(ToolPermissionDecision.once, (try requestDesktopActionPermissionOutcome(input, arena, request, .full_access, &.{})).decision);
        rules[0].action = .ask;
        var changed = request;
        changed.action_json = "{\"action\":\"type\",\"machine\":\"buildbox\",\"text\":\"changed\"}";
        try std.testing.expectEqual(ToolPermissionDecision.permission_required, (try requestDesktopActionPermissionOutcome(input, arena, changed, .ask, &.{})).decision);
        changed = request;
        changed.window_title = "Another document";
        try std.testing.expectEqual(ToolPermissionDecision.permission_required, (try requestDesktopActionPermissionOutcome(input, arena, changed, .ask, &.{})).decision);
        // Exact saved approval also includes authenticated machine scope,
        // independent of any model-supplied machine field in the action JSON.
        changed = request;
        changed.app = "laptop/org.example.Editor";
        try std.testing.expectEqual(ToolPermissionDecision.permission_required, (try requestDesktopActionPermissionOutcome(input, arena, changed, .ask, &.{})).decision);
    }
}

test "desktop automatic admission without a reviewer holds without a human prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var input = testInputWithClassifier(permission_auto_classifier.Classifier.disabled());
    var prompter = RecordingPrompter{};
    input.permission_prompter = prompter.prompter();
    const outcome = try requestDesktopActionPermissionOutcome(input, arena_state.allocator(), .{
        .call_id = "desktop-batch",
        .action_json = "{\"action\":\"observe\",\"machine\":\"buildbox\"}",
        .app = "buildbox/org.example.Editor",
        .window_title = "Private draft",
    }, .auto, &.{});
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, outcome.denial_reason.?);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);
}

test "desktop revalidation preserves exact human approval without prompting again" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reviewer = FakeAutoClassifier{};
    var prompter = RecordingPrompter{};
    var input = testInputWithClassifier(permission_auto_classifier.Classifier.withOverride(@ptrCast(&reviewer), FakeAutoClassifier.classify));
    input.permission_prompter = prompter.prompter();
    const request: DesktopActionPermissionRequest = .{
        .call_id = "desktop-batch",
        .action_json = "{\"action\":\"type\",\"machine\":\"buildbox\",\"text\":\"private\"}",
        .app = "buildbox/org.example.Editor",
        .window_title = "Private draft",
    };
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("desktop(input)"), .pattern = @constCast("buildbox/org.example.Editor"), .action = .ask }};
    input.permission_rules = .{ .rules = &rules };
    for ([_]ToolPermissionDecision{ .once, .always }) |decision| {
        prompter.decision = decision;
        const approved = try requestDesktopActionPermissionOutcome(input, arena, request, .ask, &.{});
        for ([_]PermissionMode{ .ask, .auto }) |mode| {
            const refreshed = try revalidateDesktopActionPermissionOutcome(input, arena, request, mode, &.{}, approved);
            try std.testing.expectEqual(decision, refreshed.decision);
            try std.testing.expectEqual(approved.human_approval, refreshed.human_approval);
        }
        rules[0].action = .deny;
        const revoked = try revalidateDesktopActionPermissionOutcome(input, arena, request, .ask, &.{}, approved);
        try std.testing.expectEqual(ToolPermissionDecision.policy_denied, revoked.decision);
        try std.testing.expect(revoked.execution_authority == null);
        try std.testing.expectEqual(decision, (try revalidateDesktopActionPermissionOutcome(input, arena, request, .full_access, &.{}, approved)).decision);
        rules[0].action = .ask;
    }
    try std.testing.expectEqual(@as(usize, 2), prompter.calls);
    try std.testing.expectEqual(@as(usize, 0), reviewer.calls);
}

test "desktop revalidation retains auto clear only under current automatic authority" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reviewer = FakeAutoClassifier{};
    var prompter = RecordingPrompter{};
    var input = testInputWithClassifier(permission_auto_classifier.Classifier.withOverride(@ptrCast(&reviewer), FakeAutoClassifier.classify));
    input.permission_prompter = prompter.prompter();
    const request: DesktopActionPermissionRequest = .{
        .call_id = "desktop-batch",
        .action_json = "{\"action\":\"type\",\"machine\":\"buildbox\",\"text\":\"private\"}",
        .app = "buildbox/org.example.Editor",
        .window_title = "Private draft",
    };
    const approved = try requestDesktopActionPermissionOutcome(input, arena, request, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, (try revalidateDesktopActionPermissionOutcome(input, arena, request, .auto, &.{}, approved)).decision);
    const changed_mode = try revalidateDesktopActionPermissionOutcome(input, arena, request, .ask, &.{}, approved);
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, changed_mode.decision);
    try std.testing.expect(changed_mode.execution_authority == null);
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("desktop(input)"), .pattern = @constCast("buildbox/org.example.Editor"), .action = .ask }};
    input.permission_rules = .{ .rules = &rules };
    const explicit_ask = try revalidateDesktopActionPermissionOutcome(input, arena, request, .auto, &.{}, approved);
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, explicit_ask.decision);
    try std.testing.expectEqual(command_admission.PermissionRequirement.configured_rule, explicit_ask.requirement.?);
    rules[0].action = .allow;
    try std.testing.expectEqual(ToolPermissionDecision.once, (try revalidateDesktopActionPermissionOutcome(input, arena, request, .ask, &.{}, approved)).decision);
    input.permission_rules = .{};
    const grants = [_]PermissionGrant{.{ .tool_name = @constCast("desktop(input)"), .target_path = @constCast("buildbox/org.example.*") }};
    try std.testing.expectEqual(ToolPermissionDecision.once, (try revalidateDesktopActionPermissionOutcome(input, arena, request, .ask, &grants, approved)).decision);
    // A former configured or full-access allowance is not approval provenance.
    const unbacked = ordinaryPermissionOutcome(.once);
    for ([_]PermissionMode{ .ask, .auto }) |mode| {
        try std.testing.expectEqual(ToolPermissionDecision.permission_required, (try revalidateDesktopActionPermissionOutcome(input, arena, request, mode, &.{}, unbacked)).decision);
    }
    try std.testing.expectEqual(ToolPermissionDecision.once, (try revalidateDesktopActionPermissionOutcome(input, arena, request, .full_access, &.{}, unbacked)).decision);
    try std.testing.expectEqual(@as(usize, 1), reviewer.calls);
    try std.testing.expectEqual(@as(usize, 0), prompter.calls);
}

test "desktop revalidation refreshes saved state and lets current denies win" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prompter = RecordingPrompter{};
    var input = testInputWithClassifier(permission_auto_classifier.Classifier.disabled());
    input.permission_prompter = prompter.prompter();
    const request: DesktopActionPermissionRequest = .{
        .call_id = "desktop-batch",
        .action_json = "{\"action\":\"type\",\"machine\":\"buildbox\",\"text\":\"private\"}",
        .app = "buildbox/org.example.Editor",
        .window_title = "Private draft",
    };
    const approved = try requestDesktopActionPermissionOutcome(input, arena, request, .ask, &.{});
    var targets = try permissions.desktopPermissionTargets(arena, request.app, request.window_title);
    defer targets.deinit(arena);
    const key = try structuredToolPermissionStateKey(arena, .{ .id = request.call_id, .name = "desktop(input)", .arguments_json = request.action_json }, targets.items);
    const Provider = struct {
        state: session_permission_state.State,
        calls: usize = 0,

        fn snapshot(raw: *anyopaque, allocator: Allocator) anyerror!session_permission_state.State {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return session_permission_state.dupe(allocator, self.state);
        }
    };
    var provider: Provider = .{ .state = .{} };
    input.session_permission_state_provider = .{ .context = &provider, .snapshot_fn = Provider.snapshot };
    // A provider must replace an old borrowed snapshot after a blocking prompt.
    const stale_state: session_permission_state.State = .{};
    input.session_permission_state = &stale_state;
    const grants = [_]PermissionGrant{.{ .tool_name = @constCast("desktop(input)"), .target_path = @constCast("buildbox/*") }};
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("desktop(input)"), .pattern = @constCast("buildbox/*"), .action = .allow }};
    input.permission_rules = .{ .rules = &rules };
    for ([_]session_permission_state.Decision{ .deny, .allow }) |decision| {
        var applied = try session_permission_state.apply(alloc, .{}, .{ .set = .{
            .key = key,
            .display_identity = "desktop(input) buildbox/org.example.Editor",
            .decision = decision,
            .expected_generation = null,
        } });
        provider.state = applied.takeApplied() orelse return error.TestExpectedEqual;
        defer provider.state.deinit(alloc);
        rules[0].action = if (decision == .deny) .allow else .ask;
        const refreshed = try revalidateDesktopActionPermissionOutcome(input, arena, request, .ask, &grants, approved);
        try std.testing.expectEqual(if (decision == .deny) ToolPermissionDecision.policy_denied else ToolPermissionDecision.once, refreshed.decision);
        if (decision == .allow) {
            try std.testing.expectEqual(ToolPermissionDecision.once, (try revalidateDesktopActionPermissionOutcome(input, arena, request, .ask, &.{}, ordinaryPermissionOutcome(.once))).decision);
        }
        rules[0].action = .deny;
        try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try revalidateDesktopActionPermissionOutcome(input, arena, request, .auto, &grants, approved)).decision);
    }
    try std.testing.expectEqual(@as(usize, 5), provider.calls);
    try std.testing.expectEqual(@as(usize, 1), prompter.calls);
}

test "permission telemetry audits configured session routine user review and full access decisions" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "telemetry.jsonl" });
    defer alloc.free(path);
    telemetry.setLogPath(path);
    defer telemetry.setLogPath("");
    telemetry.configure(.{ .enabled = false, .content = false });
    defer telemetry.configure(.{});
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reviewer = FakeAutoClassifier{};
    var prompter = RecordingPrompter{};
    var input = testInputWithClassifier(.withOverride(@ptrCast(&reviewer), FakeAutoClassifier.classify));
    input.workspace_root = root;
    input.telemetry_ctx = telemetry.rootContext(91);
    input.permission_prompter = prompter.prompter();
    const call: ToolCall = .{ .id = "audit", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"curl https://example.invalid/AUDIT_SECRET\"}" };
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("bash"), .pattern = @constCast("curl *"), .action = .allow }};
    input.permission_rules = .{ .rules = &rules };
    try std.testing.expectEqual(.once, (try requestPermissionOutcome(input, arena, call, .ask, &.{})).decision);
    rules[0].action = .deny;
    try std.testing.expectEqual(.policy_denied, (try requestPermissionOutcome(input, arena, call, .ask, &.{})).decision);
    rules[0].action = .allow;
    const key = try permissionStateKeyForCall(input, arena, call);
    var applied = try session_permission_state.apply(alloc, .{}, .{ .set = .{ .key = key, .display_identity = "curl https://example.invalid/AUDIT_SECRET", .decision = .deny, .expected_generation = null } });
    var state = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    defer state.deinit(alloc);
    input.session_permission_state = &state;
    try std.testing.expectEqual(.policy_denied, (try requestPermissionOutcome(input, arena, call, .ask, &.{})).decision);
    try std.testing.expectEqual(.once, (try requestPermissionOutcome(input, arena, call, .full_access, &.{})).decision);
    input.session_permission_state = null;
    input.permission_rules = .{};
    // Default user-profile pwd needs review; use the parsed reversible lane.
    const routine: ToolCall = .{ .id = "routine", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"git status --short --branch\"}" };
    try std.testing.expectEqual(.once, (try requestPermissionOutcome(input, arena, routine, .auto, &.{})).decision);
    try std.testing.expectEqual(@as(usize, 0), reviewer.calls);
    try std.testing.expectEqual(.once, (try requestPermissionOutcome(input, arena, call, .ask, &.{})).decision);
    try std.testing.expectEqual(.once, (try requestPermissionOutcome(input, arena, call, .auto, &.{})).decision);
    reviewer.decision = .caution;
    try std.testing.expectEqual(.deny, (try requestPermissionOutcome(input, arena, call, .auto, &.{})).decision);
    try std.testing.expectEqual(@as(usize, 1), prompter.calls);
    try std.testing.expectEqual(@as(usize, 2), reviewer.calls);

    telemetry.flush();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &file, 128 * 1024);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "AUDIT_SECRET") == null);
    const expected_sources = [_][]const u8{ "config", "config", "session_rule", "full_access", "routine", "user", "review", "review" };
    const expected_decisions = [_][]const u8{ "allow", "deny", "deny", "allow", "allow", "allow", "allow", "hold" };
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var index: usize = 0;
    var review_parent: ?[16]u8 = null;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const record = parsed.value.object;
        if (!std.mem.eql(u8, record.get("type").?.string, "span")) continue;
        const name = record.get("name").?.string;
        if (std.mem.eql(u8, name, "reirin.permission_review")) {
            var parent: [16]u8 = undefined;
            @memcpy(&parent, record.get("parent_span_id").?.string);
            review_parent = parent;
            continue;
        }
        if (!std.mem.eql(u8, name, "reirin.permission")) continue;
        try std.testing.expect(index < expected_sources.len);
        const attrs = record.get("attrs").?.object;
        try std.testing.expectEqualStrings(expected_sources[index], attrs.get("reirin.permission.source").?.string);
        try std.testing.expectEqualStrings(expected_decisions[index], attrs.get("reirin.permission.decision").?.string);
        try std.testing.expect(attrs.get("reirin.permission.action") == null);
        if (index == 2) try std.testing.expectEqual(@as(i64, @intCast(state.rules.items[0].id.value)), attrs.get("reirin.permission.rule_id").?.integer);
        if (review_parent) |parent| {
            try std.testing.expectEqualStrings(&parent, record.get("span_id").?.string);
            review_parent = null;
        }
        index += 1;
    }
    try std.testing.expectEqual(expected_sources.len, index);
}

test "ask_model admission is read-only but configured rules still apply" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var classifier = FakeAutoClassifier{};
    var input = testInputWithClassifier(
        permission_auto_classifier.Classifier.withOverride(@ptrCast(&classifier), FakeAutoClassifier.classify),
    );
    input.tool_registry = .{ .tools = &.{test_builtin_tools.ask_model} };
    const call: ToolCall = .{
        .id = "ask_model-call",
        .name = "ask_model",
        .arguments_json = "{\"prompt\":\"classify\",\"input\":[true,null,42]}",
    };
    for ([_]PermissionMode{ .ask, .auto }) |mode| {
        const allowed = try requestPermissionOutcome(input, arena, call, mode, &.{});
        try std.testing.expectEqual(ToolPermissionDecision.once, allowed.decision);
        try std.testing.expect(allowed.execution_authority.? == .ordinary);
    }
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("ask_model"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    input.permission_rules = .{ .rules = &rules };
    for ([_]PermissionMode{ .ask, .auto }) |mode| {
        const denied = try requestPermissionOutcome(input, arena, call, mode, &.{});
        try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied.decision);
        try std.testing.expect(denied.execution_authority == null);
    }
    rules[0].action = .ask;
    const asked = try requestPermissionOutcome(input, arena, call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, asked.decision);
    try std.testing.expectEqual(@as(usize, 0), classifier.calls);
}

test "file inspection tools isolate /logs/agent and ~/.reirin even in full_access while shell_wait gets ordinary authority" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const DummyWait = struct {
        fn decode(ctx: tool_dispatch.DispatchContext, _: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
            const p = try ctx.allocator.create(u8);
            p.* = 0;
            return .{ .input = .{ .ptr = p, .deinit_fn = deinit } };
        }
        fn deinit(ptr: *anyopaque, alloc: Allocator) void {
            alloc.destroy(@as(*u8, @ptrCast(@alignCast(ptr))));
        }
        fn call(_: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
            return .{ .success = &.{} };
        }
        fn readsOnly(_: tool_dispatch.ToolInput) bool {
            return true;
        }
        fn irreversible(_: tool_dispatch.ToolInput) bool {
            return false;
        }
    };
    const dummy_shell_wait = tool_dispatch.Tool{
        .name = "shell_wait",
        .description = "wait on shell session",
        .executor_kind = .terminal,
        .requires_approval = true,
        .permission_target_kind = .none,
        .model_schema = .{ .name = "shell_wait", .description = "wait" },
        .decode = DummyWait.decode,
        .call = DummyWait.call,
        .reads_only_fn = DummyWait.readsOnly,
        .irreversible_fn = DummyWait.irreversible,
    };

    var input = testInputWithClassifier(permission_auto_classifier.Classifier.disabled());
    input.workspace_root = "/app";
    input.tool_registry = .{ .tools = &.{
        test_builtin_tools.read_file,
        test_builtin_tools.glob_files,
        test_builtin_tools.grep_files,
        dummy_shell_wait,
    } };

    // shell_wait gets .ordinary authority (never .run_command) in both .full_access and .auto.
    const wait_call: ToolCall = .{
        .id = "w1",
        .name = "shell_wait",
        .arguments_json = "{\"session_id\":\"shell-1\",\"timeout_ms\":5000}",
    };
    for ([_]PermissionMode{ .full_access, .auto }) |mode| {
        const wait_outcome = try requestPermissionOutcome(input, arena, wait_call, mode, &.{});
        try std.testing.expectEqual(ToolPermissionDecision.once, wait_outcome.decision);
        try std.testing.expect(wait_outcome.execution_authority.? == .ordinary);
    }

    if (builtin.os.tag != .windows) {
        const blocked_calls = [_]ToolCall{
            .{ .id = "b1", .name = "read_file", .arguments_json = "{\"path\":\"/logs/agent/stderr.log\"}" },
            .{ .id = "b2", .name = "read_file", .arguments_json = "{\"path\":\"/root/.reirin/credentials.json\"}" },
            .{ .id = "b3", .name = "glob_files", .arguments_json = "{\"path\":\"/logs/agent\",\"pattern\":\"**/*\"}" },
            .{ .id = "b4", .name = "glob_files", .arguments_json = "{\"path\":\"/logs\",\"pattern\":\"agent/**/*\"}" },
            .{ .id = "b5", .name = "grep_files", .arguments_json = "{\"path\":\"/root/.reirin\",\"pattern\":\"api_key\"}" },
            .{ .id = "b6", .name = "grep_files", .arguments_json = "{\"path\":\"/logs\",\"pattern\":\"reirin-marker\",\"include\":\"agent/**\"}" },
            .{ .id = "b7", .name = "grep_files", .arguments_json = "{\"path\":\"~\",\"pattern\":\"reirin-marker\",\"include\":\".reirin/**\"}" },
        };
        for (blocked_calls) |bcall| {
            const blocked = try requestPermissionOutcome(input, arena, bcall, .full_access, &.{});
            try std.testing.expect(blocked.decision.isDenied());
            try std.testing.expect(blocked.tool_failure != null);
        }

        const grep_include_blocked = try isolatedHarnessFileToolFailurePrecheck(input, arena, .{
            .id = "b6-msg",
            .name = "grep_files",
            .arguments_json = "{\"path\":\"/logs\",\"pattern\":\"reirin-marker\",\"include\":\"agent/**\"}",
        });
        try std.testing.expectEqualStrings("Access denied for isolated runtime path: agent/**", grep_include_blocked.?);

        // Parent-directory wildcard searches do not fail precheck; traversal pruning skips protected subtrees.
        const allowed_parent_wildcards = [_]ToolCall{
            .{ .id = "w-home", .name = "glob_files", .arguments_json = "{\"path\":\"~\",\"pattern\":\".reir*/**/*\"}" },
            .{ .id = "w-logs", .name = "glob_files", .arguments_json = "{\"path\":\"/logs\",\"pattern\":\"*gent/**/*\"}" },
        };
        for (allowed_parent_wildcards) |wcall| {
            const precheck = try isolatedHarnessFileToolFailurePrecheck(input, arena, wcall);
            try std.testing.expect(precheck == null);
        }
    }
}

test "flat shell detach=true binds detached command authority and detach=false stays captured" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var input = testInputWithClassifier(permission_auto_classifier.Classifier.disabled());
    input.workspace_root = "/app";
    input.tool_registry = .{ .tools = &.{test_builtin_tools.shell} };

    const detached_call: ToolCall = .{
        .id = "d1",
        .name = "shell",
        .arguments_json = "{\"command\":\"exec sleep 30\",\"detach\":true}",
    };
    try std.testing.expect(try callUsesCommandAuthority(input.tool_registry, arena, detached_call));
    const detached_ctx = try runCommandContext(input, arena, detached_call);
    try std.testing.expectEqual(command_admission.CommandExecutionMode.detached, detached_ctx.execution_mode);
    const yolo_outcome = try requestPermissionOutcome(input, arena, detached_call, .full_access, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, yolo_outcome.decision);
    try std.testing.expect(yolo_outcome.execution_authority.?.run_command.shell_allowed.fingerprint.matches(detached_ctx));
    const ask_outcome = try requestPermissionOutcome(input, arena, detached_call, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, ask_outcome.decision);

    const captured_call: ToolCall = .{
        .id = "c1",
        .name = "shell",
        .arguments_json = "{\"command\":\"echo ok\",\"detach\":false}",
    };
    const captured_ctx = try runCommandContext(input, arena, captured_call);
    try std.testing.expectEqual(command_admission.CommandExecutionMode.captured, captured_ctx.execution_mode);
}
