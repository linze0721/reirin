const std = @import("std");
const skill_invocation = @import("../../skills/skill_invocation.zig");
const types = @import("../../shared/types.zig");
const tool_result_limits = @import("../../tooling/tool_result_limits.zig");
const session_child_store = @import("../../session/session_child_store.zig");
const command_replay_store = @import("../../session/command_replay_store.zig");
const context_limits = @import("../../config/context_limits.zig");
const compaction_strategy = @import("../../config/compaction_strategy.zig");
const snapcompact_overflow = @import("../../config/snapcompact_overflow.zig");
const tool_call_mode = @import("../../config/tool_call_mode.zig");
const computer_native_tools = @import("../../config/computer_native_tools.zig");
const code_language = @import("../../config/code_language.zig");
const i18n = @import("../../i18n/i18n.zig");
const workspace_access = @import("../../workspace/workspace_access.zig");
const model_response_recovery = @import("model_response_recovery.zig");
const provider_set = @import("../../providers/provider_set.zig");
const model_tool_schema = @import("../../tooling/model_tool_schema.zig");
const stream_provider = @import("../stream_provider.zig");
const telemetry = @import("../../telemetry/telemetry.zig");
const review_scope = @import("review_scope.zig");

const ReasoningEffort = types.ReasoningEffort;

/// Who owns the prompt driving this run. A root turn's prompt is real user
/// input; a subagent turn's prompt is assistant-authored delegation and can
/// never establish user authorization for the automatic reviewer.
pub const TurnOrigin = enum { root, subagent };

pub const Config = struct {
    pub const default_step_limit_notice = "Agent step limit reached; continue with a follow-up prompt if needed.";
    /// Active invocation span for child turns; root turns create a fresh trace.
    telemetry_ctx: telemetry.Context = .{},
    turn_kind: enum { root, side, background } = .root,
    /// Borrowed turn-local counter used by the step loop.
    telemetry_steps: ?*usize = null,

    system_prompt: []const u8,
    /// Enabled only for a negotiated orchestration connection.
    orchestration: bool = false,
    /// Root-turn style overlays; empty for subagent turns.
    output_style_prompt: []const u8 = "",
    git_style_prompt: []const u8 = "",
    language: i18n.Language = .auto,
    /// Locale for host-rendered presentation; independent of model instructions.
    locale: i18n.Locale = .en,
    model_prompt_overlay: ?[]const u8 = null,
    /// How older history is compacted when the context window fills.
    compaction_strategy: compaction_strategy.Strategy = .summary,
    auto_compaction: bool = true,
    compaction_trigger_tokens: ?usize = null,
    /// What snapcompact does with the oldest history that does not fit.
    snapcompact_overflow: snapcompact_overflow.Policy = .summarize,
    tool_call_mode: tool_call_mode.Mode = .native,
    speculation: bool = true,
    computer_use: bool = false,
    computer_native_tools: computer_native_tools.ComputerNativeTools = .off,
    code_language: code_language.Language = .javascript,
    host_instructions: []const u8 = "",
    skill_catalog: skill_invocation.Catalog = .{ .skills = &.{} },
    skill_bindings: []const skill_invocation.ExplicitBinding = &.{},
    /// Hosted admission already resolved explicit references and bans. Do not
    /// reinterpret corrected text or a refreshed catalog as a new selection.
    skill_selection_captured: bool = false,
    skill_ambiguities: []const []const u8 = &.{},
    gateway_retry_count: usize,
    max_provider_attempts: usize = model_response_recovery.default_max_provider_attempts,
    /// Interactive hosts may request a durable "try later" pause separately
    /// from cancellation. Headless hosts leave this null.
    recovery_pause_flag: ?*std.atomic.Value(bool) = null,
    gateway_chat_url: []const u8,
    advertised_tool_names: []const []const u8 = &.{},
    advertised_functions: []const model_tool_schema.FunctionSchema = &.{},
    initial_dynamic_tools: []const stream_provider.DynamicFunctionTool = &.{},
    provider_capabilities: provider_set.Bundle.Capabilities = .{
        .reirin_search = true,
        .vision_fallback = true,
    },
    custom_tool_guidance: []const u8 = "",
    agent_step_limit: usize,
    /// Optional monotonic `awakeMillis` deadline for this turn. Exposed
    /// objectively on settled observations and used to bound sub-calls.
    turn_deadline_ms: ?i64 = null,
    /// When true on a root turn that mutated workspace files, runs one
    /// clean-context read-only counterexample audit before finishing.
    closeout_audit: bool = false,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    step_limit_notice: []const u8 = default_step_limit_notice,
    cancel_flag: *std.atomic.Value(bool),
    /// Interactive root hosts retain the final request for `/review`. Headless
    /// hosts and child agents never allocate or send scope-selection forks.
    retain_review_scope: bool = false,
    /// Borrowed frozen parent request snapshot for cache-safe forked one-shot
    /// subagents sharing the parent's `(provider, model)` prefix.
    forked_parent_prefix: ?*const review_scope.Snapshot = null,
    fast_mode: bool = false,
    effort: ReasoningEffort = .auto,
    workspace_root: []const u8 = "",
    access_scope: ?workspace_access.AccessScope = null,
    origin: TurnOrigin = .root,
    /// Root-user evidence inherited by a subagent turn. Unused for root turns.
    root_user_intent_context: []const u8 = "",
    /// Exact ordered root-user authority inherited by a child. The child task
    /// prompt is intentionally excluded.
    root_user_messages: []const []const u8 = &.{},
    root_user_evidence_complete: bool = false,
    /// True only for a real external user prompt appended to a resumed
    /// persistent child. Internal assistant-authored delegations leave this
    /// false.
    current_prompt_is_root_authority: bool = false,
    /// Whether to include instructions about who can choose the reply language.
    guide_response_language: bool = true,
    tool_result_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    subagent_id: u64 = 0,
    context_limits: context_limits.Values = .{},
};
