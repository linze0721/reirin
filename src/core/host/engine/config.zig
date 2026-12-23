const config_runtime = @import("../../config/config_runtime.zig");
const process_provider = @import("../../execution/process_provider.zig");
const provider_set = @import("../../providers/provider_set.zig");
const credentials = @import("../../auth/credentials.zig");
const mode_registry = @import("../../modes/mode_registry.zig");
const prompt_policy = @import("../../config/prompt_policy.zig");
const context_contract = @import("../../workspace/context_contract.zig");
const model_provider = @import("../../config/model_provider.zig");
const types = @import("../../shared/types.zig");

pub const Config = struct {
    pub const LaunchOverrides = struct {
        provider: ?model_provider.ProviderId = null,
        model: ?[]const u8 = null,
        effort: ?types.ReasoningEffort = null,
        fast: ?bool = null,
        output_style: ?config_runtime.output_style.Style = null,
        language: ?config_runtime.i18n.Language = null,
        permission_mode: ?types.PermissionMode = null,
    };

    /// Ephemeral launch flags. Borrowed strings must outlive the runtime.
    launch: LaunchOverrides = .{},
    auth_mode: credentials.AuthMode = .local,
    debug_options: @import("../../app/debug_options.zig").DebugOptions = .{},
    /// Only metadata-aware native sessions may defer provider/key admission.
    interactive_admission: bool = false,
    /// Fresh native creates may run in memory; explicit loads and ACP stay strict.
    allow_non_durable_create: bool = false,
    /// Plain ACP borrows its connection's captured startup policy during initialize.
    startup_snapshot: ?*const @import("startup_config.zig").StartupState = null,
    default_model: []const u8,
    default_agent_step_limit: usize,
    gateway_retry_count: usize,
    gateway_chat_url: []const u8,
    gateway_models_path: []const u8,
    provider_set: provider_set.Set,
    process_provider: process_provider.Provider = process_provider.unavailable_provider,
    prompt_policy: prompt_policy.Policy,
    ignored_list_entries: []const []const u8,
    max_list_entries: usize,
    max_read_file_bytes: usize,
    max_read_file_lines: usize,
    max_read_file_line_len: usize,
    max_command_output_bytes: usize,
    max_tool_result_bytes: usize,
    context_registry: context_contract.Registry,
    mode_registry: mode_registry.Registry,
    model_override: ?[]const u8 = null,
    /// Raw reasoning-effort override using the kernel's ReasoningEffort.parse
    /// vocabulary. Borrowed; must outlive the runtime.
    effort_override: ?[]const u8 = null,
    /// Fast-lane override matching --fast/--no-fast. Null leaves the startup
    /// and session defaults untouched.
    fast_override: ?bool = null,
    /// Per-connection language override; null resolves the profile language.
    locale: ?[]const u8 = null,
    home_override: ?[]const u8 = null,
    workspace_root_override: ?[]const u8 = null,
    log_file: ?[]const u8 = null,
    context_limit_overrides: []const config_runtime.context_limits.Override = &.{},
    additional_directories: []const []const u8 = &.{},
    saved_directories_suppressed: bool = false,
    allow_acp_mcp: bool = true,
    allow_native_tools: bool = true,
    minimal_kernel: bool = false,
    /// Restricted terminal product profile, separate from the minimal SDK core.
    browser_terminal: bool = false,
    /// Validated JS workspace capability; metadata is borrowed from the embedding.
    workspace_host: ?@import("../../hosts/js_host_workspace.zig").Capability = null,
    /// Single-threaded embeddings admit work immediately and execute it in Host.poll.
    cooperative: bool = @import("builtin").single_threaded,
    cooperative_transport_pulse: ?@import("../../agent/stream_provider.zig").CooperativePulse = null,
};
