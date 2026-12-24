const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const command_admission = @import("../permissions/command_admission.zig");
const core_permissions = @import("../permissions/permissions.zig");
const core_types = @import("../shared/types.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const command_environment = @import("../execution/command_environment.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const io_mod = @import("../shared/io.zig");
const message = @import("../shared/message.zig");
const mod_registry = @import("../mods/registry.zig");
const permission_gate = @import("../permissions/permission_gate.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const read_tracker_mod = @import("../workspace/read_tracker.zig");
const session_child_store = @import("../session/session_child_store.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const command_runner = @import("../execution/command_runner.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const subagent_tool_provider = @import("../subagent/tool_provider.zig");
const web_fetch_runtime = @import("web_fetch_runtime.zig");
const web_fetch_artifacts = @import("../session/web_fetch_artifacts.zig");
const model_tool_schema = @import("model_tool_schema.zig");
const host = @import("../hosts/host.zig");
const tool_result_errors = @import("tool_result_errors.zig");
const tool_result_limits = @import("tool_result_limits.zig");
const tool_mcp_runtime = @import("tool_mcp_runtime.zig");
const web_search_contract = @import("web_search_contract.zig");
const context_limits = @import("../config/context_limits.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const workspace_files = @import("../workspace/workspace_files.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const terminal_contracts = @import("../terminal/contracts.zig");
const tool_args = @import("tool_args.zig");
const result_commit = @import("result_commit.zig");
const computer_runtime = @import("../computer/runtime.zig");
const turn_capture = @import("../agent/runtime/turn_capture.zig");
const visual_store = @import("../visual/store.zig");

const Allocator = std.mem.Allocator;

/// Exact basenames omitted by default from directory listings and search fallbacks.
pub const default_ignored_list_entries = [_][]const u8{
    ".git",
    ".zig-cache",
    "zig-out",
    "node_modules",
    ".next",
    "dist",
    "build",
    "coverage",
    ".cache",
    ".vite",
    ".turbo",
    ".venv",
    "venv",
    "__pycache__",
    "target",
    "vendor",
    ".gradle",
    ".idea",
    ".pytest_cache",
    ".mypy_cache",
};
pub const default_max_list_entries: usize = 100;
pub const default_max_read_file_bytes: usize = 20 * 1024;
pub const default_max_read_file_lines: usize = 400;
pub const default_max_read_file_line_len: usize = 2000;

pub const web_search_unavailable_message = "web_search is unavailable: no local runtime with a configured Gateway transport policy is installed";
pub const gateway_unavailable_message = "reirin gateway is unavailable: sign in with /login";
pub const desktop_unavailable_message = if (@import("../hosts/target.zig").is_wasm)
    "Desktop control requires the native reirin host; open a root session there with Computer use enabled."
else
    "Desktop control is unavailable in this session: enable Computer use in /settings for a root session.";
pub const terminal_unavailable_message =
    "<tool_error tool=\"shell\" code=\"unsupported_host\" retryable=\"false\"/>";
const terminal_saved_session_required_message =
    "TTY shell actions require a saved reirin session.";
const terminal_saved_session_required_suggestion =
    "Use shell.run with tty=false, or rerun without --no-save.";

pub const ToolCapabilities = struct {
    web_search_runtime_ready: bool = false,
    terminal: host.TerminalSupport = .unsupported,

    pub fn for_host(host_capabilities: host.Capabilities) ToolCapabilities {
        return .{ .terminal = host_capabilities.terminal };
    }

    pub fn terminalAvailable(self: ToolCapabilities) bool {
        return self.terminal.isSupported();
    }
};

pub const WebSearchProgressFn = *const fn (*anyopaque, []const u8, core_types.WebSearchProgress) anyerror!void;
pub const WebFetchProgressFn = *const fn (*anyopaque, []const u8, core_types.WebFetchProgress) anyerror!void;

pub const WebSearchBackendFn = *const fn (
    *anyopaque,
    DispatchContext,
    web_search_contract.Request,
) anyerror!web_search_contract.ExecutionOutput;

pub const WebSearchBackend = struct {
    ctx: *anyopaque,
    execute_fn: WebSearchBackendFn,

    pub fn execute(
        self: WebSearchBackend,
        ctx: DispatchContext,
        request: web_search_contract.Request,
    ) !web_search_contract.ExecutionOutput {
        return self.execute_fn(self.ctx, ctx, request);
    }
};

pub const LookProviderFn = *const fn (
    ?*anyopaque,
    DispatchContext,
    ToolInput,
) DispatchError!ToolResult;

pub const LookProvider = struct {
    ctx: ?*anyopaque = null,
    execute_fn: LookProviderFn,

    pub fn execute(
        self: LookProvider,
        ctx: DispatchContext,
        input: ToolInput,
    ) DispatchError!ToolResult {
        return self.execute_fn(self.ctx, ctx, input);
    }
};

pub const AskModelProviderFn = *const fn (
    ?*anyopaque,
    DispatchContext,
    ToolInput,
) DispatchError!ToolResult;

pub const AskModelProvider = struct {
    ctx: ?*anyopaque = null,
    execute_fn: AskModelProviderFn,

    pub fn execute(
        self: AskModelProvider,
        ctx: DispatchContext,
        input: ToolInput,
    ) DispatchError!ToolResult {
        return self.execute_fn(self.ctx, ctx, input);
    }
};

pub const VisualRequest = union(enum) {
    /// `sources` ownership moves to the bridge whatever the outcome.
    create: visual_store.CreateParams,
    update: struct { visual_id: []const u8, params: visual_store.UpdateParams },
    patch: struct { visual_id: []const u8, ops: std.json.Value, base_rev: ?u64 = null },
    close: []const u8,

    pub fn visualId(self: VisualRequest) []const u8 {
        return switch (self) {
            .create => |value| value.visual_id,
            .update => |value| value.visual_id,
            .patch => |value| value.visual_id,
            .close => |value| value,
        };
    }
};

/// Strings are owned by the `DispatchContext.allocator` passed to `execute_fn`.
pub const VisualOutcome = union(enum) {
    ok: struct {
        state_rev: u64,
        summary: []const u8,
        /// Blocking visuals only: the validated response JSON, secrets masked.
        interaction_response: ?[]const u8 = null,
    },
    rejected: struct { path: []const u8, message: []const u8 },
};

/// Host-owned visual store, transcript and interaction surface, borrowed for
/// one synchronous dispatch. Snapshots are allocated with `allocator` so the
/// host store can own them.
pub const VisualHostBridge = struct {
    context: *anyopaque,
    allocator: Allocator,
    /// Owning root turn for blocking interactions; set by the tool runtime.
    root_turn_id: u64 = 0,
    execute_fn: *const fn (*anyopaque, DispatchContext, VisualRequest) anyerror!VisualOutcome,
};

pub const SelectedDynamicToolSinkFn = *const fn (
    ?*anyopaque,
    []const u8,
    []const u8,
    ?tool_mcp_runtime.Binding,
) error{OutOfMemory}!void;

pub const ContextNoticeSinkFn = *const fn (?*anyopaque, []const u8) error{OutOfMemory}!void;

/// Erased, owned typed input decoded by a concrete tool.
pub const ToolInput = struct {
    ptr: *anyopaque,
    deinit_fn: *const fn (ptr: *anyopaque, alloc: Allocator) void,

    /// Casts the erased input back to the tool's concrete input type.
    pub fn as(self: ToolInput, comptime T: type) *T {
        return @ptrCast(@alignCast(self.ptr));
    }

    /// Frees the concrete input through the tool-provided destructor.
    pub fn deinit(self: ToolInput, alloc: Allocator) void {
        self.deinit_fn(self.ptr, alloc);
    }
};

/// Destructor for a heap-allocated input whose type owns a `deinit(alloc)`.
pub fn deinitInput(comptime T: type) *const fn (ptr: *anyopaque, alloc: Allocator) void {
    return struct {
        fn deinit(ptr: *anyopaque, alloc: Allocator) void {
            const input: *T = @ptrCast(@alignCast(ptr));
            input.deinit(alloc);
            alloc.destroy(input);
        }
    }.deinit;
}

/// Destructor for borrowed inputs the caller owns (stack fixtures, borrowed views).
pub fn noopInputDeinit(_: *anyopaque, _: Allocator) void {}

/// Validator for tools whose decoded input needs no further checks.
pub fn noopValidate(_: DispatchContext, _: ToolInput) DispatchError!?[]u8 {
    return null;
}

/// Test helper: asserts `decode` rejects `args_json` with exactly `expected` failure text.
pub fn expectDecodeFailure(decode: DecodeFn, args_json: []const u8, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, args_json);
    switch (decoded) {
        .failure => |body| {
            defer mem_utils.free(alloc, body);
            try std.testing.expectEqualStrings(expected, body);
        },
        .input => |input| {
            defer input.deinit(alloc);
            return error.TestExpectedEqual;
        },
    }
}

/// Owned success or failure text returned by a tool call.
pub const ToolResult = union(enum) {
    success: []u8,
    failure: []u8,
    rich: struct { text: []u8, images: []core_types.ToolImage, is_error: bool = false },

    /// Frees the owned result text and media.
    pub fn deinit(self: ToolResult, alloc: Allocator) void {
        switch (self) {
            .success => |body| mem_utils.free(alloc, body),
            .failure => |body| mem_utils.free(alloc, body),
            .rich => |content| {
                mem_utils.free(alloc, content.text);
                core_types.freeToolImages(alloc, content.images);
            },
        }
    }

    pub fn intoAuthorized(self: ToolResult) AuthorizedDispatchResult {
        return switch (self) {
            .success => |body| .{ .status = .success, .body = body },
            .failure => |body| .{ .status = .failure, .body = body },
            .rich => |content| .{ .status = if (content.is_error) .failure else .success, .body = content.text, .images = content.images },
        };
    }
};

pub const ModelContentKind = enum { ordinary, complete_skill };

pub const HostToolProviderFn = *const fn (
    *anyopaque,
    Allocator,
    []const u8,
    []const u8,
    usize,
    ?*std.atomic.Value(bool),
) DispatchError!ToolResult;

pub const HostToolProvider = struct {
    context: *anyopaque,
    call_fn: HostToolProviderFn,

    pub fn call(
        self: HostToolProvider,
        alloc: Allocator,
        name: []const u8,
        arguments_json: []const u8,
        max_result_bytes: usize,
        cancel_flag: ?*std.atomic.Value(bool),
    ) DispatchError!ToolResult {
        return self.call_fn(
            self.context,
            alloc,
            name,
            arguments_json,
            max_result_bytes,
            cancel_flag,
        );
    }
};

/// Result of decoding a raw JSON argument buffer into a typed input.
pub const DecodeResult = union(enum) {
    input: ToolInput,
    failure: []u8,
};

/// Errors that stop local dispatch before a model-recoverable result is built.
pub const DispatchError = std.json.ParseError(std.json.Scanner) || error{
    OutOfMemory,
    RequestIdExhausted,
    ToolProgressPublicationFailed,
    InvalidToolArguments,
    InvalidPath,
    FileNotFound,
    HomeNotSet,
    PathOutsideWorkspace,
    WorkspaceUnavailable,
    Cancelled,
};

/// Core-owned execution backend used by the registered run_command callback.
pub const RunCommandRequest = struct {
    command: []const u8,
    resolved_cwd: []const u8,
    environment: command_environment.Environment,
    timeout_ms: u64,
};

pub const RunCommandBackendFn = *const fn (
    ?*anyopaque,
    DispatchContext,
    RunCommandRequest,
) DispatchError!ToolResult;

pub const RunCommandBackend = struct {
    ctx: ?*anyopaque = null,
    execute_fn: RunCommandBackendFn,

    pub fn execute(
        self: RunCommandBackend,
        ctx: DispatchContext,
        request: RunCommandRequest,
    ) DispatchError!ToolResult {
        return self.execute_fn(self.ctx, ctx, request);
    }
};

/// Host-owned read-policy authority, borrowed only for one synchronous dispatch.
/// This authorizes a logical path; the reader still owns containment and no-follow.
pub const ReadAuthority = struct {
    context: *anyopaque,
    authorize_fn: *const fn (*anyopaque, Allocator, []const u8) anyerror!bool,
};

/// Context shared by core tool dispatch, validation, and execution.
pub const DispatchContext = struct {
    allocator: Allocator,
    telemetry_ctx: telemetry.Context = .{},
    /// Only supplied by the owning negotiated orchestration turn.
    turn_capture: ?*turn_capture.TurnCapture = null,
    permission_action: ?[]const u8 = null,
    /// Host-derived identity; children cannot record the root turn's evidence.
    is_root: bool = true,
    current_turn_messages: []const core_types.ChatMessage = &.{},
    permission_mode: permission_gate.PermissionMode = .ask,
    tool_call_mode: @import("../config/tool_call_mode.zig").Mode = .native,
    permission_decider: ?PermissionDecider = null,
    read_authority: ?ReadAuthority = null,
    execution_authority: ?command_admission.ToolExecutionAuthority = null,
    workspace_root: []const u8 = "",
    access_scope: ?workspace_access.AccessScope = null,
    /// Borrowed immutable discovery results shared only by one native group.
    workspace_discovery_memo: ?*workspace_files.DiscoveryMemo = null,
    ignored_list_entries: []const []const u8 = &default_ignored_list_entries,
    max_list_entries: usize = default_max_list_entries,
    max_read_file_bytes: usize = default_max_read_file_bytes,
    max_read_file_lines: usize = default_max_read_file_lines,
    max_read_file_line_len: usize = default_max_read_file_line_len,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    max_command_output_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    skills_dir: []const u8 = "",
    skill_locations: ?*const skill_contract.Locations = null,
    resolved_skill: ?*const skill_contract.PreparedSkill = null,
    /// Borrowed from the current request only, including direct skill calls.
    banned_skill_names: []const []const u8 = &.{},
    context_limits: context_limits.Values = .{},
    read_tracker: ?*read_tracker_mod.ReadTracker = null,
    change_tracker: ?*change_tracker.ChangeTracker = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    output_chunk_lifecycle_id: ?core_types.ToolLifecycleId = null,
    output_chunk_ctx: ?*anyopaque = null,
    on_output_chunk: ?command_runner.CommandOutputCallback = null,
    command_artifact_dir: ?[]const u8 = null,
    managed_executions: ?*managed_execution.Runtime = null,
    tool_result_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    terminal_client: ?*terminal_client_runtime.Runtime = null,
    computer_runtime: ?*computer_runtime.Runtime = null,
    computer_admission: ?computer_runtime.Admission = null,
    computer_turn_id: u64 = 0,
    /// Native pixel tools own screenshots and pointer input; desktop is reduced.
    native_computer: bool = false,
    /// True when the active root model supports native image input.
    native_vision: bool = false,
    terminal_owner_session_id: ?[]const u8 = null,
    terminal_transport_role: terminal_contracts.TransportRole = .interactive,
    lifecycle_allocator: Allocator = std.heap.c_allocator,
    command_timeout_ms: ?usize = null,
    captured_command_host: command_environment.Host = .native,
    run_command_backend: ?RunCommandBackend = null,
    subagent_provider: ?subagent_tool_provider.Provider = null,
    look_provider: ?LookProvider = null,
    ask_model_provider: ?AskModelProvider = null,
    host_tool_provider: ?HostToolProvider = null,
    visual_host: ?VisualHostBridge = null,
    ask_question_ctx: ?*anyopaque = null,
    ask_question_batch: ?AskQuestionBatchFn = null,
    tool_capabilities: ToolCapabilities = .{},
    web_fetch_runtime: ?*web_fetch_runtime.Runtime = null,
    web_fetch_artifact_store: ?*web_fetch_artifacts.Store = null,
    web_fetch_artifact_error: ?anyerror = null,
    web_search_backend: ?WebSearchBackend = null,
    /// Host-selected absolute roots; empty leaves the workspace unconfined.
    /// Action paths stay workspace-relative, never relative to these roots.
    read_action_search_roots: []const []const u8 = &.{},
    read_action_scanned_files: ?*std.atomic.Value(u64) = null,
    read_action_failure_sink: ?*?anyerror = null,
    tool_call_id: []const u8 = "",
    tool_call_name: []const u8 = "",
    web_search_progress_ctx: ?*anyopaque = null,
    on_web_search_progress: ?WebSearchProgressFn = null,
    web_fetch_progress_ctx: ?*anyopaque = null,
    on_web_fetch_progress: ?WebFetchProgressFn = null,
    mcp_ctx: ?*anyopaque = null,
    mcp_call_tool: ?tool_mcp_runtime.CallToolFn = null,
    mcp_search_tools: ?tool_mcp_runtime.SearchToolsFn = null,
    mcp_tool_schema: ?tool_mcp_runtime.ToolSchemaFn = null,
    mcp_call_feature: ?tool_mcp_runtime.FeatureCallFn = null,
    mcp_access: tool_mcp_runtime.Access = .unrestricted,
    mcp_input_responder: ?tool_mcp_runtime.InputResponder = null,
    mcp_call_options: tool_mcp_runtime.CallOptions = .{},
    mcp_call_status_sink: ?*?tool_mcp_runtime.CallStatus = null,
    mcp_execution_error_sink: ?*?anyerror = null,
    mcp_permission_rules: core_types.PermissionRuleSet = .{},
    selected_dynamic_tool_ctx: ?*anyopaque = null,
    on_selected_dynamic_tool: ?SelectedDynamicToolSinkFn = null,
    context_notice_ctx: ?*anyopaque = null,
    on_context_notice: ?ContextNoticeSinkFn = null,
    on_skill_discovery_notice: ?*const fn (?*anyopaque, skill_contract.DiscoveryNotice) error{OutOfMemory}!void = null,
    inner_usage_sink: ?*?core_types.ToolUsage = null,
    web_search_completion_sink: ?*?core_types.WebSearchCompletion = null,
    web_fetch_completion_sink: ?*?core_types.WebFetchCompletion = null,
    tool_result_memory_sink: ?*?core_types.ToolResultMemory = null,
    /// Code-mode child call: tools also report ToolResultMemory.code_result.
    structured_result: bool = false,
    model_content_kind_sink: ?*ModelContentKind = null,
    command_result_json_sink: ?*?[]const u8 = null,
    result_commit_sink: ?*?result_commit.Token = null,

    /// Absence is not permission: collectors must never fall back to read-only
    /// classification when the host has not supplied its configured policy.
    pub fn authorizeRead(self: *const DispatchContext, alloc: Allocator, path: []const u8) !bool {
        const authority = self.read_authority orelse return false;
        return authority.authorize_fn(authority.context, alloc, path);
    }
};

/// Function pointer used by ask_user_question to request live user answers.
pub const AskQuestionBatchFn = *const fn (
    ?*anyopaque,
    Allocator,
    []const core_types.QuestionBatchEntry,
) anyerror!?[][]u8;

/// Function pointer used to override permission decisions in tests and callers.
pub const PermissionDecider = *const fn (*const Tool, ToolInput, DispatchContext) permission_gate.Decision;

/// Function pointer that decodes JSON arguments into a concrete input.
pub const DecodeFn = *const fn (DispatchContext, []const u8) DispatchError!DecodeResult;

/// Optional pure validation step run before the permission gate.
pub const ValidateFn = *const fn (DispatchContext, ToolInput) DispatchError!?[]u8;

/// Function pointer that executes a validated and allowed tool input.
pub const CallFn = *const fn (DispatchContext, ToolInput) DispatchError!ToolResult;

/// Optional Core adapter selected by a registered tool descriptor when the
/// ordinary decode/validate/call path needs a focused lifecycle wrapper.
pub const AuthorizedCallAdapterFn = *const fn (
    DispatchContext,
    Registry,
    message.ToolCall,
) DispatchError!AuthorizedDispatchResult;

/// Optional Core mapper selected by a registered tool descriptor after an
/// authorized call has produced its structured dispatch result.
pub const AuthorizedResultMapperFn = *const fn (
    Allocator,
    AuthorizedDispatchResult,
    *?[]u8,
) Allocator.Error!AuthorizedDispatchResult;

pub const RunCommandCompatibility = struct {
    matches: *const fn ([]const u8) bool,
    /// Returns success or failure text owned by `ctx.allocator`.
    execute: *const fn (DispatchContext, []const u8) DispatchError!ToolResult,
};

/// Consumes a decoded tool input and transfers its owned fields into Core's
/// canonical file-mutation contract. The caller owns the returned input and
/// must not deinitialize the consumed ToolInput.
pub const TakeFileMutationInputFn = *const fn (
    ToolInput,
    Allocator,
) file_mutation_contract.FileMutationInput;

/// Function pointer classifying whether an input is read-only.
pub const ReadsOnlyFn = *const fn (ToolInput) bool;

/// Function pointer classifying whether an input is irreversible.
pub const IrreversibleFn = *const fn (ToolInput) bool;

/// Absolute local path a decoded call will create or overwrite, or null when
/// this call writes no local file. Owned by `arena`. Admission evaluates it
/// against configured file-write rules and shows it as a permission target.
pub const LocalWritePathFn = *const fn (Allocator, []const u8, ToolInput) ?[]const u8;

pub const ProviderAdvertisementError = std.mem.Allocator.Error || std.Io.Writer.Error || error{
    InvalidWebSearchBackend,
    ConflictingDomainFilters,
    InvalidGatewayAdvertisement,
};

pub const WriteProviderAdvertisementFn = *const fn (
    std.mem.Allocator,
    *std.Io.Writer,
) ProviderAdvertisementError!void;

pub const LabelArgKind = enum {
    none,
    name,
    path,
    pattern,
    url,
    command,
    description,
    source,
    resource,
    action,
    query,
    server,
    selector,
    session_id,
};

pub const PermissionTargetKind = core_permissions.PermissionTargetKind;

pub const ExecutorKind = enum {
    glob_files,
    grep_files,
    read_file,
    read_tool_result,
    write_file,
    edit_file,
    web_fetch,
    web_search,
    run_command,
    terminal,
    desktop,
    skill,
    install_skill,
    subagent,
    find_tool,
    mcp_select_tool,
    mcp_features,
    ask_user_question,
    finish,
    look,
    ask_model,
    plan,
    review,
    host,
    /// reirin gateway tools (shinu, architecture); available only with a
    /// usable `DispatchContext.rr_gateway`.
    gateway,
    visual,
};

pub const ApprovalPolicy = enum {
    standard,
    ask_only,
    auto_deny_on_ask,
};

pub const RuntimeProviderKind = enum {
    none,
    run_command,
    subagent,
    look,
    ask_model,
};

pub const CapturedCommandFn = *const fn (ToolInput) bool;
pub const ProcessLocalFn = *const fn (ToolInput) bool;

pub const CallPresentation = struct {
    activity_kind: core_types.ToolActivityKind,
    action_label: []const u8,
    completed_action_label: []const u8,
    label_arg_kind: LabelArgKind,
    label_arg_default: []const u8,
};

/// Optional call-aware presentation override. Returned strings must outlive the
/// parsed arguments supplied to the callback.
pub const PresentationFn = *const fn (std.json.ObjectMap) ?CallPresentation;

/// Descriptor for a core tool's model-facing metadata and runtime callbacks.
pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    model_schema: model_tool_schema.FunctionSchema,
    model_visible: bool = true,
    /// Replaces `model_schema` in the advertisement when the reirin gateway
    /// is usable (see tool_projection.Options.gateway_available).
    gateway_model_schema: ?model_tool_schema.FunctionSchema = null,
    write_provider_advertisement_fn: ?WriteProviderAdvertisementFn = null,
    /// Set when the provider runs the tool instead of reirin dispatch. Such a tool
    /// never reaches a call-time permission check, so advertisement is its only
    /// enforcement point and requires an already-settled allow.
    provider_executed: bool = false,
    /// May execute early only after non-interactive permission admission.
    speculation_eligible: bool = false,
    executor_kind: ExecutorKind = .read_file,
    activity_kind: core_types.ToolActivityKind = .read,
    requires_approval: bool = false,
    approval_policy: ApprovalPolicy = .standard,
    action_label: []const u8 = "Working",
    completed_action_label: []const u8 = "Completed",
    label_arg_kind: LabelArgKind = .none,
    label_arg_default: []const u8 = "",
    presentation_fn: ?PresentationFn = null,
    permission_target_kind: PermissionTargetKind = .none,
    decode: DecodeFn,
    validate: ?ValidateFn = null,
    call: CallFn,
    runtime_provider: RuntimeProviderKind = .none,
    captured_command_host: command_environment.Host = .native,
    captured_command_action: ?[]const u8 = null,
    captured_command_fn: ?CapturedCommandFn = null,
    process_local_fn: ?ProcessLocalFn = null,
    authorized_call_adapter: ?AuthorizedCallAdapterFn = null,
    authorized_result_mapper: ?AuthorizedResultMapperFn = null,
    cancel_if_requested_after_call: bool = false,
    run_command_compatibility: ?RunCommandCompatibility = null,
    take_file_mutation_input_fn: ?TakeFileMutationInputFn = null,
    prepare_skill_call_fn: ?*const fn (DispatchContext, []const u8) DispatchError!skill_contract.CallPreparation = null,
    /// When set, admission decodes the call and skips approval for inputs
    /// `reads_only_fn` classifies as read-only (other inputs still need it).
    approval_skips_read_only_input: bool = false,
    /// Local file a call writes; admission applies file-write rules to it.
    local_write_path_fn: ?LocalWritePathFn = null,
    reads_only_fn: ReadsOnlyFn,
    irreversible_fn: IrreversibleFn,
};

pub const Registry = mod_registry.ToolRegistry(Tool);

pub const ProgressLabelKind = enum {
    none,
    started,
    completed,
};

/// Classifies rendered tool progress through the registered presentation labels.
pub fn classifyProgressLabel(registry: Registry, text: []const u8) ProgressLabelKind {
    for (registry.tools) |tool| {
        if (startsWithProgressLabel(text, tool.action_label)) return .started;
        if (startsWithProgressLabel(text, tool.completed_action_label)) return .completed;
    }
    return .none;
}

fn startsWithProgressLabel(text: []const u8, label: []const u8) bool {
    if (!std.mem.startsWith(u8, text, label)) return false;
    if (text.len == label.len) return true;
    return text[label.len] == ' ';
}

pub const RunCommandCompatibilityMatch = struct {
    tool: *const Tool,
    compatibility: RunCommandCompatibility,
};

pub const RunCommandCompatibilityMatchError = error{AmbiguousRunCommandCompatibility};

pub fn matchRunCommandCompatibility(
    registry: Registry,
    command: []const u8,
) RunCommandCompatibilityMatchError!?RunCommandCompatibilityMatch {
    var matched: ?RunCommandCompatibilityMatch = null;
    for (registry.tools) |*tool| {
        const compatibility = tool.run_command_compatibility orelse continue;
        if (!compatibility.matches(command)) continue;
        if (matched != null) return error.AmbiguousRunCommandCompatibility;
        matched = .{
            .tool = tool,
            .compatibility = compatibility,
        };
    }
    return matched;
}

pub fn dispatchRunCommandCompatibility(
    ctx: DispatchContext,
    registry: Registry,
    request: RunCommandRequest,
) (DispatchError || RunCommandCompatibilityMatchError)!?ToolResult {
    if (std.meta.activeTag(request.environment) != .legacy) return null;
    const matched = (try matchRunCommandCompatibility(
        registry,
        request.command,
    )) orelse return null;
    if (std.mem.indexOfAny(u8, request.command, "|;&\n") != null) return null;
    return try matched.compatibility.execute(ctx, request.command);
}

pub fn toolActivityKind(registry: Registry, tool_name: []const u8) core_types.ToolActivityKind {
    return if (registry.lookup(tool_name)) |tool| tool.activity_kind else .command;
}

pub fn staticPresentation(tool: Tool) CallPresentation {
    return .{
        .activity_kind = tool.activity_kind,
        .action_label = tool.action_label,
        .completed_action_label = tool.completed_action_label,
        .label_arg_kind = tool.label_arg_kind,
        .label_arg_default = tool.label_arg_default,
    };
}

pub fn presentationForArgs(tool: Tool, args: std.json.ObjectMap) CallPresentation {
    if (tool.presentation_fn) |resolve| {
        if (resolve(args)) |presentation| return presentation;
    }
    return staticPresentation(tool);
}

pub fn toolCallPresentation(
    alloc: Allocator,
    registry: Registry,
    call: core_types.ToolCall,
) ?CallPresentation {
    const tool = registry.lookup(call.name) orelse return null;
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const args = tool_args.parseToolArgsObject(
        scratch_state.allocator(),
        call.arguments_json,
    ) catch return staticPresentation(tool.*);
    return presentationForArgs(tool.*, args);
}

pub fn toolActivityKindForCall(
    alloc: Allocator,
    registry: Registry,
    call: core_types.ToolCall,
) core_types.ToolActivityKind {
    const presentation = toolCallPresentation(alloc, registry, call) orelse
        return .command;
    return presentation.activity_kind;
}

pub fn presentationLabelValue(presentation: CallPresentation, args: std.json.ObjectMap) ?[]const u8 {
    return labelValueForKind(presentation.label_arg_kind, args);
}

fn labelValueForKind(kind: LabelArgKind, args: std.json.ObjectMap) ?[]const u8 {
    return switch (kind) {
        .none => null,
        .name => tool_args.optionalStringArg(args, "name"),
        .path => tool_args.optionalStringArg(args, "path"),
        .pattern => tool_args.optionalStringArg(args, "pattern"),
        .url => tool_args.optionalStringArg(args, "url"),
        .command => tool_args.optionalStringArg(args, "command"),
        .description => tool_args.optionalStringArg(args, "description"),
        .source => tool_args.optionalStringArg(args, "source"),
        .resource => tool_args.optionalStringArg(args, "resource"),
        .action => tool_args.optionalStringArg(args, "action"),
        .query => tool_args.optionalStringArg(args, "query"),
        .server => tool_args.optionalStringArg(args, "server"),
        .selector => tool_args.optionalStringArg(args, "selector"),
        .session_id => tool_args.optionalStringArg(args, "session_id"),
    };
}

/// Side-effect-free admission result for a registered tool call.
pub const ValidationResult = union(enum) {
    not_registered,
    valid,
    failure: []u8,
};

const ValidatedToolCall = union(enum) {
    not_registered,
    failure: []u8,
    input: struct {
        tool: *const Tool,
        value: ToolInput,
    },
};

/// Decodes and validates registered input without resolving permission or executing the tool.
pub fn validateRegisteredToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!ValidationResult {
    const validated = try decodeAndValidateRegisteredToolCall(ctx, registry, call);
    return switch (validated) {
        .not_registered => .not_registered,
        .failure => |reason| .{ .failure = reason },
        .input => |input| blk: {
            input.value.deinit(ctx.allocator);
            break :blk .valid;
        },
    };
}

fn decodeAndValidateRegisteredToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!ValidatedToolCall {
    const tool = registry.lookup(call.name) orelse return .not_registered;
    return decodeAndValidateToolCall(ctx, tool, call.arguments_json);
}

fn decodeAndValidateToolCall(
    ctx: DispatchContext,
    tool: *const Tool,
    arguments_json: []const u8,
) DispatchError!ValidatedToolCall {
    const decoded = try tool.decode(ctx, arguments_json);
    return switch (decoded) {
        .failure => |reason| .{ .failure = reason },
        .input => |input| blk: {
            errdefer input.deinit(ctx.allocator);
            if (tool.validate) |validate| {
                if (try validate(ctx, input)) |reason| {
                    input.deinit(ctx.allocator);
                    break :blk .{ .failure = reason };
                }
            }
            break :blk .{ .input = .{ .tool = tool, .value = input } };
        },
    };
}

/// A registered call that passed local availability and permission admission.
pub const AdmittedToolCall = struct {
    tool: *const Tool,
    input: ToolInput,
    context: DispatchContext,
    permission_decision: permission_gate.Decision,

    pub fn deinit(self: AdmittedToolCall) void {
        var permission_decision = self.permission_decision;
        permission_decision.deinit(self.context.allocator);
        self.input.deinit(self.context.allocator);
    }
};

/// Result of generic tool lookup, validation, availability, and permission admission.
pub const AdmissionResult = union(enum) {
    not_registered,
    failure: []u8,
    admitted: AdmittedToolCall,
};

/// Admits one model-requested registered call without executing it.
pub fn admitToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!AdmissionResult {
    var call_ctx = ctx;
    call_ctx.permission_action = call.arguments_json;
    const validated = try decodeAndValidateRegisteredToolCall(call_ctx, registry, call);
    switch (validated) {
        .not_registered => return .not_registered,
        .failure => |reason| return .{ .failure = reason },
        .input => |input| {
            var input_transferred = false;
            defer if (!input_transferred) input.value.deinit(call_ctx.allocator);

            if (try localToolAvailabilityFailure(call_ctx, input.tool, input.value)) |reason| {
                return .{ .failure = reason };
            }

            var decision: permission_gate.Decision = if (input.tool.executor_kind == .finish)
                .{ .action = .allow, .reason = "non-mutating turn state" }
            else
                permission_gate.decideOrdinary(input.tool, input.value, call_ctx);
            var decision_transferred = false;
            defer if (!decision_transferred) decision.deinit(call_ctx.allocator);

            switch (decision.action) {
                .allow => {},
                .deny => {
                    traceDeniedWebSearch(call_ctx.telemetry_ctx, call, decision.denial_reason orelse .policy_denied);
                    return .{ .failure = try deniedToolResultBody(call_ctx.allocator, input.tool.name, decision) };
                },
                .ask => {
                    traceDeniedWebSearch(call_ctx.telemetry_ctx, call, .permission_required);
                    return .{ .failure = try tool_result_errors.toolPermissionDeniedJson(call_ctx.allocator, input.tool.name, .permission_required) };
                },
            }

            const captured_command = input.tool.executor_kind == .run_command or
                if (input.tool.captured_command_fn) |classify|
                    classify(input.value)
                else
                    false;
            if (captured_command) {
                const authority = decision.execution_authority orelse {
                    return .{ .failure = try call_ctx.allocator.dupe(u8, "captured command permission allowed without execution authority") };
                };
                call_ctx.execution_authority = switch (authority) {
                    .run_command => |command_authority| .{ .run_command = command_authority },
                    else => {
                        return .{ .failure = try call_ctx.allocator.dupe(u8, "captured command permission returned invalid execution authority") };
                    },
                };
            } else {
                if (decision.execution_authority != null) {
                    return .{ .failure = try call_ctx.allocator.dupe(u8, "non-command permission returned command execution authority") };
                }
                call_ctx.execution_authority = .ordinary;
            }

            if (core_permissions.isFilesystemMutationTool(input.tool.name)) {
                var execution_decision = permission_gate.decideOrdinary(input.tool, input.value, call_ctx);
                defer execution_decision.deinit(call_ctx.allocator);
                switch (execution_decision.action) {
                    .allow => {},
                    .deny => {
                        return .{ .failure = try deniedToolResultBody(call_ctx.allocator, input.tool.name, execution_decision) };
                    },
                    .ask => {
                        return .{ .failure = try tool_result_errors.toolPermissionDeniedJson(call_ctx.allocator, input.tool.name, .permission_required) };
                    },
                }
            }

            const admitted = AdmissionResult{ .admitted = .{
                .tool = input.tool,
                .input = input.value,
                .context = call_ctx,
                .permission_decision = decision,
            } };
            input_transferred = true;
            decision_transferred = true;
            return admitted;
        },
    }
}

/// Owned tool-result message body produced by dispatch.
pub const DispatchResult = struct {
    model_content_kind: ModelContentKind = .ordinary,
    status: Status,
    body: []u8,
    images: []core_types.ToolImage = &.{},
    status_detail: ?[]u8 = null,
    inner_usage: ?core_types.ToolUsage = null,
    web_search_completion: ?core_types.WebSearchCompletion = null,
    web_fetch_completion: ?core_types.WebFetchCompletion = null,
    tool_result_memory: ?core_types.ToolResultMemory = null,
    command_result_json: ?[]const u8 = null,

    /// Tool-result status used only by tests and diagnostics.
    pub const Status = enum {
        success,
        failure,
    };

    /// Frees the owned tool-result body and optional diagnostic detail.
    pub fn deinit(self: DispatchResult, alloc: Allocator) void {
        mem_utils.free(alloc, self.body);
        core_types.freeToolImages(alloc, self.images);
        if (self.status_detail) |detail| mem_utils.free(alloc, detail);
        if (self.command_result_json) |json| mem_utils.free(alloc, @constCast(json));
        if (self.tool_result_memory) |memory| {
            if (memory.command_output_replay) |replay| switch (replay) {
                .available => |descriptor| mem_utils.free(alloc, @constCast(descriptor.handle)),
                .unavailable => {},
            };
            if (memory.code_result) |json| mem_utils.free(alloc, @constCast(json));
            if (memory.partial_read_paths) |paths| {
                for (paths) |path| mem_utils.free(alloc, path);
                mem_utils.free(alloc, paths);
            }
        }
    }
};

/// Owned authorized-dispatch result. Runtime metadata is published through
/// the caller-provided sinks in `DispatchContext` instead of being copied into
/// this transport result.
pub const AuthorizedDispatchResult = struct {
    status: DispatchResult.Status,
    body: []u8,
    images: []core_types.ToolImage = &.{},

    pub fn deinit(self: AuthorizedDispatchResult, alloc: Allocator) void {
        mem_utils.free(alloc, self.body);
        core_types.freeToolImages(alloc, self.images);
    }
};

/// Runs one model-requested tool call through lookup, validation, gate, and call.
pub fn dispatchToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!DispatchResult {
    var captured_usage: ?core_types.ToolUsage = null;
    var captured_web_search_completion: ?core_types.WebSearchCompletion = null;
    var captured_web_fetch_completion: ?core_types.WebFetchCompletion = null;
    var captured_tool_result_memory: ?core_types.ToolResultMemory = null;
    var captured_model_content_kind: ModelContentKind = .ordinary;
    var captured_command_result_json: ?[]const u8 = null;
    var call_ctx = ctx;
    if (call_ctx.inner_usage_sink == null) call_ctx.inner_usage_sink = &captured_usage;
    if (call_ctx.web_search_completion_sink == null) call_ctx.web_search_completion_sink = &captured_web_search_completion;
    if (call_ctx.web_fetch_completion_sink == null) call_ctx.web_fetch_completion_sink = &captured_web_fetch_completion;
    if (call_ctx.tool_result_memory_sink == null) call_ctx.tool_result_memory_sink = &captured_tool_result_memory;
    if (call_ctx.model_content_kind_sink == null) call_ctx.model_content_kind_sink = &captured_model_content_kind;
    call_ctx.model_content_kind_sink.?.* = .ordinary;
    if (call_ctx.command_result_json_sink == null) call_ctx.command_result_json_sink = &captured_command_result_json;

    const admission = try admitToolCall(call_ctx, registry, call);
    switch (admission) {
        .not_registered => return failure(try std.fmt.allocPrint(call_ctx.allocator, "unknown tool: {s}", .{call.name})),
        .failure => |reason| return failure(reason),
        .admitted => |admitted| {
            defer admitted.deinit();

            const result = try admitted.tool.call(admitted.context, admitted.input);
            const inner_usage = admitted.context.inner_usage_sink.?.*;
            const web_search_completion = admitted.context.web_search_completion_sink.?.*;
            const web_fetch_completion = admitted.context.web_fetch_completion_sink.?.*;
            const tool_result_memory = admitted.context.tool_result_memory_sink.?.*;
            const command_result_json = admitted.context.command_result_json_sink.?.*;
            const output = result.intoAuthorized();
            return .{
                .status = output.status,
                .model_content_kind = if (output.status == .success)
                    admitted.context.model_content_kind_sink.?.*
                else
                    .ordinary,
                .body = output.body,
                .images = output.images,
                .inner_usage = inner_usage,
                .web_search_completion = web_search_completion,
                .web_fetch_completion = web_fetch_completion,
                .tool_result_memory = tool_result_memory,
                .command_result_json = command_result_json,
            };
        },
    }
}

/// Runs one already-authorized registered tool call through lookup, validation, and call.
pub fn dispatchAuthorizedToolCall(
    ctx: DispatchContext,
    registry: Registry,
    call: message.ToolCall,
    status_detail: *?[]u8,
) DispatchError!AuthorizedDispatchResult {
    const tool = registry.lookup(call.name) orelse return .{
        .status = .failure,
        .body = try std.fmt.allocPrint(ctx.allocator, "unknown tool: {s}", .{call.name}),
    };
    const result = if (tool.authorized_call_adapter) |adapter|
        try adapter(ctx, registry, call)
    else
        try dispatchAuthorizedToolCallDefault(ctx, registry, call);
    if (tool.authorized_result_mapper) |mapper| {
        return mapper(ctx.allocator, result, status_detail) catch |err| {
            result.deinit(ctx.allocator);
            return err;
        };
    }
    return result;
}

/// Runs the ordinary authorized decode/validate/call path without consulting a
/// descriptor's lifecycle adapter. Focused adapters use this to wrap one call
/// without recursively selecting themselves again.
pub fn dispatchAuthorizedToolCallDefault(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!AuthorizedDispatchResult {
    const validated = try decodeAndValidateRegisteredToolCall(ctx, registry, call);
    switch (validated) {
        .not_registered => return .{ .status = .failure, .body = try std.fmt.allocPrint(ctx.allocator, "unknown tool: {s}", .{call.name}) },
        .failure => |reason| return .{ .status = .failure, .body = reason },
        .input => |input| {
            defer input.value.deinit(ctx.allocator);

            const result = try input.tool.call(ctx, input.value);
            if (input.tool.cancel_if_requested_after_call and
                ctx.cancel_flag != null and
                ctx.cancel_flag.?.load(.seq_cst))
            {
                result.deinit(ctx.allocator);
                return error.Cancelled;
            }
            return result.intoAuthorized();
        },
    }
}

pub fn reportInnerUsage(ctx: DispatchContext, usage: core_types.ToolUsage) void {
    const sink = ctx.inner_usage_sink orelse return;
    sink.* = usage;
}

pub fn reportWebSearchCompletion(ctx: DispatchContext, completion: core_types.WebSearchCompletion) void {
    const sink = ctx.web_search_completion_sink orelse return;
    sink.* = completion;
}

pub fn reportWebFetchCompletion(ctx: DispatchContext, completion: core_types.WebFetchCompletion) void {
    const sink = ctx.web_fetch_completion_sink orelse return;
    sink.* = completion;
}

pub fn reportToolResultMemory(ctx: DispatchContext, memory: core_types.ToolResultMemory) void {
    const sink = ctx.tool_result_memory_sink orelse return;
    sink.* = memory;
}

pub fn reportCommandResultJson(ctx: DispatchContext, json: []const u8) void {
    const sink = ctx.command_result_json_sink orelse return;
    sink.* = json;
}

pub fn reportResultCommit(ctx: DispatchContext, token: result_commit.Token) void {
    const sink = ctx.result_commit_sink orelse return;
    sink.* = token;
}

pub fn reportSelectedDynamicTool(
    ctx: DispatchContext,
    name: []const u8,
    schema_json: []const u8,
    binding: ?tool_mcp_runtime.Binding,
) error{OutOfMemory}!void {
    const sink = ctx.on_selected_dynamic_tool orelse return;
    try sink(ctx.selected_dynamic_tool_ctx, name, schema_json, binding);
}

pub fn reportContextNotice(ctx: DispatchContext, notice: []const u8) error{OutOfMemory}!void {
    const sink = ctx.on_context_notice orelse return;
    try sink(ctx.context_notice_ctx, notice);
}

pub fn reportSkillDiscoveryNotice(ctx: DispatchContext, notice: skill_contract.DiscoveryNotice) error{OutOfMemory}!void {
    const sink = ctx.on_skill_discovery_notice orelse return;
    try sink(ctx.context_notice_ctx, notice);
}

pub fn localToolAvailabilityFailure(
    _: DispatchContext,
    _: *const Tool,
    _: ToolInput,
) DispatchError!?[]u8 {
    return null;
}

pub fn localToolAvailabilityFailureForCall(
    ctx: DispatchContext,
    registry: Registry,
    call: message.ToolCall,
) DispatchError!?[]u8 {
    const validated = try decodeAndValidateRegisteredToolCall(ctx, registry, call);
    return switch (validated) {
        .not_registered, .failure => null,
        .input => |input| blk: {
            defer input.value.deinit(ctx.allocator);
            break :blk try localToolAvailabilityFailure(ctx, input.tool, input.value);
        },
    };
}

fn failure(body: []u8) DispatchResult {
    return .{ .status = .failure, .body = body };
}

fn deniedToolResultBody(alloc: Allocator, tool_name: []const u8, decision: permission_gate.Decision) ![]u8 {
    if (decision.structured_model_output) return mem_utils.dupe(alloc, decision.reason);
    return tool_result_errors.toolPermissionDeniedJson(alloc, tool_name, decision.denial_reason orelse .policy_denied);
}

pub fn traceDeniedWebSearch(ctx: telemetry.Context, call: message.ToolCall, reason: core_types.ToolPermissionDenialReason) void {
    if (!core_permissions.isWebSearchToolName(call.name)) return;
    telemetry.event(.warn, "permission", "web_search_denied", ctx, "call_id={s} tool_name={s} reason={s}", .{ call.id, call.name, @tagName(reason) });
}

const MockInput = struct {
    read_only: bool = true,
};

fn mockInputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *MockInput = @ptrCast(@alignCast(ptr));
    alloc.destroy(input);
}

fn decodeMock(ctx: DispatchContext, args_json: []const u8) DispatchError!DecodeResult {
    const input = try ctx.allocator.create(MockInput);
    input.* = .{
        .read_only = !std.mem.eql(u8, args_json, "deny"),
    };
    return .{ .input = .{ .ptr = input, .deinit_fn = mockInputDeinit } };
}

fn callMock(ctx: DispatchContext, input: ToolInput) DispatchError!ToolResult {
    _ = input;
    return .{ .success = try mem_utils.dupe(ctx.allocator, "mock ok") };
}

fn mockReadsOnly(input: ToolInput) bool {
    return input.as(MockInput).read_only;
}

fn mockIrreversible(_: ToolInput) bool {
    return false;
}

fn askDecision(_: *const Tool, _: ToolInput, _: DispatchContext) permission_gate.Decision {
    return .{ .action = .ask, .reason = "side effect requires confirmation" };
}

var unavailable_web_search_permission_count: usize = 0;
var unavailable_web_search_execution_count: usize = 0;

fn denyWebSearchPermission(_: *const Tool, _: ToolInput, _: DispatchContext) permission_gate.Decision {
    unavailable_web_search_permission_count += 1;
    return .{ .action = .deny, .reason = "test deny", .denial_reason = .user_denied };
}

fn countWebSearchExecution(ctx: DispatchContext, _: ToolInput) DispatchError!ToolResult {
    unavailable_web_search_execution_count += 1;
    return .{ .success = try mem_utils.dupe(ctx.allocator, "unexpected execution") };
}

const mock_tool = Tool{
    .name = "mock_tool",
    .description = "Mock tool used by dispatch tests.",
    .model_schema = .{
        .name = "mock_tool",
        .description = "Mock tool used by dispatch tests.",
    },
    .decode = decodeMock,
    .validate = noopValidate,
    .call = callMock,
    .reads_only_fn = mockReadsOnly,
    .irreversible_fn = mockIrreversible,
};

test "host read authorization fails closed without an authority even in full access" {
    const ctx = DispatchContext{ .allocator = std.testing.allocator, .permission_mode = .full_access };
    try std.testing.expect(!try ctx.authorizeRead(std.testing.allocator, "/repo/private.zig"));
}

test "dispatchToolCall turns deny and ask permission decisions into denied results" {
    const registry = Registry{ .tools = &.{mock_tool} };
    const cases = [_]struct { decider: ?PermissionDecider, arguments_json: []const u8 }{
        .{ .decider = null, .arguments_json = "deny" },
        .{ .decider = askDecision, .arguments_json = "{}" },
    };
    for (cases) |case| {
        const result = try dispatchToolCall(.{
            .allocator = std.testing.allocator,
            .permission_decider = case.decider,
        }, registry, .{
            .id = "c1",
            .name = "mock_tool",
            .arguments_json = case.arguments_json,
        });
        defer result.deinit(std.testing.allocator);

        try std.testing.expectEqual(.failure, result.status);
        try expectPermissionDeniedBody(result.body, "mock_tool", .permission_required);
    }
}

fn checkAdmitToolCallAskFailureAllocationFailures(alloc: Allocator) !void {
    const registry = Registry{ .tools = &.{mock_tool} };
    const admission = try admitToolCall(.{
        .allocator = alloc,
        .permission_decider = askDecision,
    }, registry, .{
        .id = "c1",
        .name = "mock_tool",
        .arguments_json = "{}",
    });

    switch (admission) {
        .failure => |body| {
            defer mem_utils.free(alloc, body);
            try expectPermissionDeniedBody(body, "mock_tool", .permission_required);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "admitToolCall cleans decoded input across ask failure-body allocation failures" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkAdmitToolCallAskFailureAllocationFailures,
        .{},
    );
}

test "dispatchToolCall traces denied web_search without content or execution" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.fs.path.join(alloc, &.{ root, "telemetry.jsonl" });
    defer alloc.free(trace_path);

    telemetry.configure(.{ .enabled = false, .content = false });
    defer telemetry.configure(.{});
    telemetry.setLogPath(trace_path);
    defer telemetry.setLogPath("");

    unavailable_web_search_permission_count = 0;
    unavailable_web_search_execution_count = 0;
    const web_search = Tool{
        .name = "web_search",
        .description = "Web search dispatch fixture.",
        .model_schema = .{
            .name = "web_search",
            .description = "Web search dispatch fixture.",
        },
        .executor_kind = .web_search,
        .decode = decodeMock,
        .call = countWebSearchExecution,
        .reads_only_fn = mockReadsOnly,
        .irreversible_fn = mockIrreversible,
    };
    const registry = Registry{ .tools = &.{web_search} };

    const result = try dispatchToolCall(.{
        .allocator = alloc,
        .permission_decider = denyWebSearchPermission,
        .tool_capabilities = .{ .web_search_runtime_ready = true },
    }, registry, .{
        .id = "c1",
        .name = "web_search",
        .arguments_json = "{\"query\":\"latest AI_GATEWAY_API_KEY=secret-value news\"}",
    });
    defer result.deinit(alloc);

    try expectPermissionDeniedBody(result.body, "web_search", .user_denied);
    try std.testing.expectEqual(@as(usize, 1), unavailable_web_search_permission_count);
    try std.testing.expectEqual(@as(usize, 0), unavailable_web_search_execution_count);

    telemetry.flush();
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "\"event\":\"web_search_denied\"") != null);
    try std.testing.expect(std.mem.find(u8, trace, "tool_name=web_search") != null);
    try std.testing.expect(std.mem.find(u8, trace, "latest AI_GATEWAY_API_KEY") == null);
    try std.testing.expect(std.mem.find(u8, trace, "secret-value") == null);
    try std.testing.expect(std.mem.find(u8, trace, "result body") == null);
}

fn expectPermissionDeniedBody(body: []const u8, tool_name: []const u8, reason: core_types.ToolPermissionDenialReason) !void {
    try std.testing.expect(try tool_result_errors.isToolPermissionDeniedOutput(body));
    try std.testing.expectEqual(
        @as(?core_types.ToolPermissionDenialReason, reason),
        try tool_result_errors.toolPermissionDenialReason(body),
    );
    var header_buf: [256]u8 = undefined;
    const expected_header = std.fmt.bufPrint(
        &header_buf,
        "<tool_error type=\"tool_permission_denied\" tool=\"{s}\" reason=\"{s}\">\n",
        .{ tool_name, @tagName(reason) },
    ) catch unreachable;
    try std.testing.expect(std.mem.startsWith(u8, body, expected_header));
    try std.testing.expect(std.mem.find(u8, body, "\nsuggestion: ") != null);
    try std.testing.expect(std.mem.endsWith(u8, body, "\n</tool_error>"));
}
