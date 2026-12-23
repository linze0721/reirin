const std = @import("std");
const command_specs = @import("../core/slash_commands/command_specs.zig");
const config_runtime = @import("../core/config/config_runtime.zig");

const TopLevelSpec = command_specs.TopLevelSpec;
const TopLevelHelpGroup = command_specs.TopLevelHelpGroup;
const TopLevelFlag = command_specs.TopLevelFlag;
const TopLevelExample = command_specs.TopLevelExample;
const TopLevelKeyGroup = command_specs.TopLevelKeyGroup;
const TopLevelRegistry = command_specs.TopLevelRegistry;
const SlashSpec = command_specs.SlashSpec;
const SlashRegistry = command_specs.SlashRegistry;

const json_option = command_specs.OptionDoc{ .flag = "--json", .description = "Emit machine-readable JSON instead of text", .description_key = .option_json };

const top_level_specs = [_]TopLevelSpec{
    command_specs.daemon_top_level_spec,
    .{
        .kind = .help,
        .token = "help",
        .aliases = &.{ "--help", "-h" },
        .usage = "help",
        .summary = "Show this help",
        .summary_key = .help_summary,
    },
    .{
        .kind = .ask,
        .token = "ask",
        .usage = "ask [--auto|--full-access] [--model <id>] [--effort <level>] [--fast|--no-fast] [--reply-style <id>] [--language <id>] [--image PATH] [--system TEXT] [--json] [--quiet] [--prompt-permissions] [--no-save] [--no-color] [--resume <last|id> | --resume-id <id>] [--continue-recovery] [--] [prompt...]",
        .summary = "Run one noninteractive request",
        .summary_key = .ask_summary,
        .options = &.{
            .{ .flag = "--auto", .description = "Automatically review unresolved permission requests", .description_key = .option_auto },
            .{ .flag = "--full-access", .description = "Disable reirin permission checks", .description_key = .option_full_access },
            .{ .flag = "--model <id>", .description = "Override the model for this request; <provider>/<model> also selects that configured provider", .description_key = .option_ask_model },
            .{ .flag = "--effort <level>", .description = "Override the reasoning effort for this request", .description_key = .option_ask_effort },
            .{ .flag = "--fast", .description = "Enable Fast mode for this request when the model supports it", .description_key = .option_ask_fast },
            .{ .flag = "--no-fast", .description = "Disable Fast mode for this request", .description_key = .option_ask_no_fast },
            .{ .flag = "--reply-style <id>", .description = "Override how replies are phrased for this request: " ++ config_runtime.output_style_choices, .description_key = .option_ask_output_style },
            .{ .flag = "--language <id>", .description = "Override interface and reply language for this request: " ++ config_runtime.language_choices, .description_key = .option_ask_language },
            .{ .flag = "--image PATH", .description = "Attach an image file; repeat for multiple images", .description_key = .option_image },
            .{ .flag = "--system TEXT", .description = "Replace the built-in system prompt for this request", .description_key = .option_system },
            json_option,
            .{ .flag = "--quiet", .description = "Suppress assistant output", .description_key = .option_quiet },
            .{ .flag = "--prompt-permissions", .description = "Prompt for Y/N permission approval when stdin is a TTY", .description_key = .option_prompt_permissions },
            .{ .flag = "--no-save", .description = "Do not save the session; incompatible with --resume and --resume-id", .description_key = .option_no_save },
            .{ .flag = "--no-color", .description = "Render TTY output without colors or hyperlinks", .description_key = .option_no_color },
            .{ .flag = "--resume <last|id>", .description = "Continue the last session or a session by id, including an omp session id", .description_key = .option_ask_resume },
            .{ .flag = "--resume-id <id>", .description = "Continue a session by exact id, or an omp session id", .description_key = .option_ask_resume_id },
            .{ .flag = "--continue-recovery", .description = "Resume the paused model response in the selected session", .description_key = .option_continue_recovery },
            .{ .flag = "--", .description = "Treat every following argument as prompt text", .description_key = .option_prompt_separator },
        },
        .detail_keys = &.{ .detail_ask_prompt, .detail_ask_tty, .detail_ask_json, .detail_ask_usage, .detail_ask_system, .detail_ask_permissions },
        .details = &.{
            "The prompt may be passed as arguments or piped on stdin when no prompt args are given.",
            "TTY stdout uses the Minimal transcript presentation; redirected stdout emits raw assistant Markdown.",
            "Operational progress and diagnostics are written to stderr. JSON `output` keeps accumulated assistant Markdown; `final_output` contains only the completed final response, or an empty string when absent.",
            "JSON usage sums reported main-agent input_tokens, output_tokens, cache_read_tokens, and cache_write_tokens, including with --no-save; unreported counts are null. Nested usage and dollar spend are excluded.",
            "--system replaces only the built-in base prompt for this request; tool, skill, project, and runtime context still apply.",
            "With --prompt-permissions, JSON and quiet requests may prompt on stderr only when stdin is a TTY.",
        },
    },
    .{
        .kind = .acp,
        .token = "acp",
        .usage = "acp [--auto|--full-access] [--model <id>] [--log-file <path>]",
        .summary = "Start an ACP server over stdio",
        .summary_key = .acp_summary,
        .options = &.{
            .{ .flag = "--auto", .description = "Automatically review unresolved permission requests", .description_key = .option_auto },
            .{ .flag = "--full-access", .description = "Disable reirin permission checks", .description_key = .option_full_access },
            .{ .flag = "--model <id>", .description = "Override the default model; <provider>/<model> also selects that configured provider", .description_key = .option_acp_model },
            .{ .flag = "--log-file <path>", .description = "Write ACP logs to a file", .description_key = .option_log_file },
        },
    },
    .{
        .kind = .pr,
        .token = "pr",
        .usage = "pr [--auto] [--create] [context]",
        .summary = "Draft or publish a pull request",
        .summary_key = .pr_summary,
        .options = &.{
            .{ .flag = "--auto", .description = "Automatically review unresolved permission requests", .description_key = .option_auto },
            .{ .flag = "--create", .description = "Publish the drafted pull request via the GitHub CLI", .description_key = .option_create_pr },
        },
        .detail_keys = &.{.detail_pr},
        .details = &.{
            "Must run inside a git repository. Without --create, the drafted PR is printed only.",
        },
    },
    .{
        .kind = .issue,
        .token = "issue",
        .usage = "issue [--auto] [--create] [context]",
        .summary = "Draft or publish a GitHub issue",
        .summary_key = .issue_summary,
        .options = &.{
            .{ .flag = "--auto", .description = "Automatically review unresolved permission requests", .description_key = .option_auto },
            .{ .flag = "--create", .description = "Publish the drafted issue via the GitHub CLI", .description_key = .option_create_issue },
        },
    },
    .{
        .kind = .status,
        .token = "status",
        .usage = "status [--json]",
        .summary = "Show configuration and runtime information",
        .summary_key = .status_summary,
        .options = &.{json_option},
    },
    .{
        .kind = .update,
        .token = "update",
        .usage = "update [--check] [--yes] [--json]",
        .summary = "Check for and install the latest reirin nightly",
        .summary_key = .update_summary,
        .options = &.{
            .{ .flag = "--check", .description = "Report current and nightly versions without installing", .description_key = .option_update_check },
            .{ .flag = "--yes", .description = "Install without prompting; required for noninteractive or JSON updates", .description_key = .option_update_yes },
            json_option,
        },
        .details = &.{
            "Without --yes, installation asks for y/n confirmation on a TTY. --json never prompts and requires --yes unless --check is used.",
            "After installation, restart reirin to use the new version.",
        },
        .detail_keys = &.{ .detail_update_confirmation, .detail_update_restart },
    },
    command_specs.computer_top_level_spec,
    .{
        .kind = .permissions,
        .token = "permissions",
        .usage = "permissions [--json]",
        .summary = "Show the permission mode and rules",
        .summary_key = .permissions_summary,
        .options = &.{json_option},
        .detail_keys = &.{ .heading_modes, .detail_mode_ask, .detail_mode_auto, .detail_mode_full_access, null, .detail_permissions_change, .detail_allowlist },
        .details = &.{
            "Modes:",
            "  ask          Prompt before sensitive tool calls",
            "  auto         Apply rules, then review unresolved sensitive tool calls (default)",
            "  full-access  Disable reirin permission checks",
            "",
            "Change the mode from the interactive shell with `/permissions [ask|auto|full-access|reset]`,",
            "and manage persistent allow rules with `/allowlist`.",
        },
    },
    .{
        .kind = .mcp,
        .token = "mcp",
        .usage = "mcp <command> ...",
        .summary = "Manage MCP servers without opening the interactive shell",
        .summary_key = .mcp_summary,
        .detail_keys = &.{ .heading_commands, null, null, null, null, null, null, null, null, null, null, .detail_mcp_list, .detail_mcp_connect },
        .details = &.{
            "Commands:",
            "  reirin mcp add NAME COMMAND [ARGS...]",
            "  reirin mcp add --transport http NAME URL",
            "  reirin " ++ command_specs.mcp_auth_usage,
            "  reirin mcp list [--connect]",
            "  reirin mcp logout NAME",
            "  reirin mcp path",
            "  reirin mcp remove NAME",
            "  reirin mcp trust approve|reject NAME",
            "  reirin mcp trust approve-all|reset",
            "",
            "By default, list reads configuration without opening MCP transports.",
            "Use --connect to connect and discover servers before rendering health.",
        },
    },
    .{
        .kind = .models,
        .token = "models",
        .usage = "models [--json]",
        .summary = "List available models",
        .summary_key = .models_summary,
        .options = &.{json_option},
    },
    .{
        .kind = .provider,
        .token = "provider",
        .usage = command_specs.provider_usage,
        .summary = "Choose the model provider used by reirin, or add a configured provider",
        .summary_key = .provider_summary,
        .options = &command_specs.provider_add_options,
        .details = &command_specs.provider_add_details,
        .detail_keys = &command_specs.provider_add_detail_keys,
    },
    .{
        .kind = .doctor,
        .token = "doctor",
        .usage = "doctor [--json]",
        .summary = "Run local health and preflight checks",
        .summary_key = .doctor_summary,
        .options = &.{json_option},
    },
    .{
        .kind = .diagnostics,
        .token = "diagnostics",
        .usage = "diagnostics [last|<session-id>] [--json]",
        .summary = "Summarize turn timing from telemetry",
        .summary_key = .diagnostics_summary,
        .options = &.{
            .{ .flag = "last", .description = "Summarize the latest session for this workspace (default)", .description_key = .option_diagnostics_last },
            .{ .flag = "<session-id>", .description = "Summarize a saved session by id", .description_key = .option_diagnostics_id },
            json_option,
        },
        .detail_keys = &.{ .detail_diagnostics_enable, .detail_diagnostics_spans, .detail_diagnostics_summary },
        .details = &.{
            "Turn timing is recorded automatically in the local telemetry log.",
            "Spans are read from ~/.reirin/sessions/<session-id>/logs/telemetry.jsonl; runs without a saved session write ~/.reirin/logs/telemetry.jsonl.",
            "The summary lists per-span totals, a per-turn split of model, rejected-action, tool, other, and idle time, and the slowest spans.",
        },
    },
    .{
        .kind = .session,
        .token = "session",
        .usage = "session <last|id>|--id <id> [--json] | session resume [last|<id>] | session resume --id <id> | session recover <id>|--id <id> [--json]",
        .summary = "Inspect, resume, or recover saved sessions",
        .summary_key = .session_summary,
        .options = &.{
            .{ .flag = "last", .description = "Inspect the current workspace session", .description_key = .option_session_last },
            .{ .flag = "--id <id>", .description = "Inspect a saved session by exact id, or an omp session id", .description_key = .option_session_id },
            .{ .flag = "resume [last|<id>]", .description = "Resume the latest workspace session or a session by id, including an omp session id", .description_key = .option_session_resume },
            .{ .flag = "recover <id>", .description = "Copy a recoverable corrupt session into a new session", .description_key = .option_session_recover },
            json_option,
        },
        .detail_keys = &.{.detail_session_omp},
        .details = &.{
            "An id of the form omp-<omp-id>, or an omp session id or unique id prefix with no matching reirin session, opens that omp (oh-my-pi) session through a linked reirin session; turns reirin adds are written back to the omp file.",
        },
    },
    .{
        .kind = .sessions,
        .token = "sessions",
        .usage = "sessions [--all] [--limit <1-100>] [--cursor <cursor>] [--json]",
        .summary = "List saved sessions for the current workspace",
        .summary_key = .sessions_summary,
        .options = &.{
            .{ .flag = "--all", .description = "List saved sessions across every workspace in this profile", .description_key = .option_sessions_all },
            .{ .flag = "--limit <1-100>", .description = "Set the maximum sessions returned per page", .description_key = .option_sessions_limit },
            .{ .flag = "--cursor <cursor>", .description = "Continue from a prior sessions result", .description_key = .option_sessions_cursor },
            json_option,
        },
        .detail_keys = &.{.detail_sessions_omp},
        .details = &.{
            "omp (oh-my-pi) sessions for the same workspace are listed alongside, marked [omp] in text and with source \"omp\" and omp_path in JSON; their ids open with `reirin session resume`.",
        },
    },
    .{
        .kind = .@"resume",
        .token = "resume",
        .aliases = &.{ "--resume", "-c", "-r" },
        .hidden_from_top_level_help = true,
        .usage = "session resume [last|<id>] | session resume --id <id> | resume [last|<id>] | resume --id <id> | --resume <last|id> | -c | -r",
        .summary = "Continue a saved interactive session",
        .summary_key = .resume_summary,
        .options = &.{
            .{ .flag = "-r", .description = "Choose the session to resume from a picker", .description_key = .option_resume_picker },
            .{ .flag = "last", .description = "Resume the most recent session", .description_key = .option_resume_last },
            .{ .flag = "<id>", .description = "Resume a session by id, including an omp session id or unique prefix", .description_key = .option_resume_id },
            .{ .flag = "--id <id>", .description = "Resume a session by exact id", .description_key = .option_resume_exact },
        },
    },
    .{
        .kind = .usage,
        .token = "usage",
        .usage = "usage [--period <24h|7d|30d>] [--json]",
        .summary = "Show local reirin token usage and spend",
        .summary_key = .usage_summary,
        .options = &.{
            .{ .flag = "--period <24h|7d|30d>", .description = "Select a rolling window (default: 30d)", .description_key = .option_period },
            json_option,
        },
        .detail_keys = &.{ .detail_usage_local, .detail_usage_no_network },
        .details = &.{
            "Reports only usage recorded by reirin on this machine.",
            "This command reads local state and does not query provider account reports.",
        },
    },
    .{
        .kind = .replay,
        .token = "replay",
        .usage = "replay <tape> [--frames] [--json] [--golden <path>] [--frames-dir <path>]",
        .summary = "Replay a recorded terminal session",
        .summary_key = .replay_summary,
        .hidden_from_top_level_help = true,
        .options = &.{
            .{ .flag = "--frames", .description = "Render each captured frame", .description_key = .option_frames },
            .{ .flag = "--golden <path>", .description = "Write the final rendered grid to a file", .description_key = .option_golden },
            .{ .flag = "--frames-dir <path>", .description = "Write rendered frames to a directory", .description_key = .option_frames_dir },
            json_option,
        },
    },
    .{
        .kind = .workspace,
        .token = "workspace",
        .usage = "workspace [list|add PATH|remove PATH|clear] [--json]",
        .summary = "Manage additional workspace directories",
        .summary_key = .workspace_summary,
        .options = &.{
            .{ .flag = "list", .description = "List the primary and additional directories (default)", .description_key = .option_workspace_list },
            .{ .flag = "add PATH", .description = "Persist an existing additional directory", .description_key = .option_workspace_add },
            .{ .flag = "remove PATH", .description = "Remove an additional directory", .description_key = .option_workspace_remove },
            .{ .flag = "clear", .description = "Remove all additional directories", .description_key = .option_workspace_clear },
            json_option,
        },
        .detail_keys = &.{.detail_workspace},
        .details = &.{
            "Additional directories are stored for the current primary workspace.",
        },
    },
};

pub const top_level_help_fast_buffer_bytes: usize = 32 * 1024;

const top_level_help_groups = [_]TopLevelHelpGroup{
    .{ .entries = &.{
        .{ .kind = .ask, .usage = "ask <prompt>" },
    } },
    .{ .entries = &.{
        .{ .kind = .pr, .usage = "pr [context]" },
        .{ .kind = .issue, .usage = "issue [context]" },
    } },
    .{ .entries = &.{
        .{ .kind = .sessions, .usage = "sessions" },
        .{ .kind = .session, .usage = "session <last|id>" },
        .{ .usage = "session resume [last|id]", .summary = "Resume the latest workspace session or a session by id", .summary_key = .help_session_resume },
        .{ .usage = "session recover <id>", .summary = "Copy a recoverable corrupt session", .summary_key = .help_session_recover },
    } },
    .{ .entries = &.{
        .{ .kind = .provider, .usage = "provider <name>", .summary = "Choose the active model provider", .summary_key = .help_provider },
        .{ .usage = "provider add <name> [options]", .summary = command_specs.provider_add_summary, .summary_key = .help_provider_add },
        .{ .kind = .models, .usage = "models" },
    } },
    .{ .entries = &.{
        .{ .kind = .usage, .usage = "usage [--period <24h|7d|30d>]", .summary = "Show locally recorded token usage and spend", .summary_key = .help_usage },
    } },
    .{ .entries = &.{
        .{ .kind = .status, .usage = "status" },
        .{ .kind = .computer, .usage = "computer status" },
        .{ .kind = .update, .usage = "update [--check]" },
        .{ .kind = .doctor, .usage = "doctor" },
        .{ .kind = .diagnostics, .usage = "diagnostics [last|id]" },
        .{ .kind = .mcp, .usage = "mcp <command> ..." },
        .{ .kind = .permissions, .usage = "permissions" },
        .{ .kind = .workspace, .usage = "workspace" },
        .{ .kind = .acp, .usage = "acp" },
        .{ .kind = .daemon, .usage = "daemon run|status|stop|autostart" },
        .{ .kind = .help, .usage = "help" },
    } },
};

const top_level_flags = [_]TopLevelFlag{
    .{
        .usage = "--context-limit <spec>",
        .description = "Set name=bytes|off; repeatable",
        .description_key = .flag_context_limit,
    },
    .{
        .usage = "--add-dir <path>",
        .description = "Add a workspace directory; repeatable",
        .description_key = .flag_add_dir,
    },
    .{
        .usage = "--no-additional-dirs",
        .description = "Ignore saved additional directories",
        .description_key = .flag_no_additional_dirs,
    },
    .{
        .usage = "--provider <name>",
        .description = "Override the model provider for an interactive session (a provider name from settings.json)",
        .description_key = .flag_provider,
    },
    .{
        .usage = "--model <id>",
        .description = "Override the model for an interactive session; <provider>/<model> also selects that configured provider",
        .description_key = .flag_model,
    },
    .{
        .usage = "--effort <level>",
        .description = "Override the reasoning effort for an interactive session",
        .description_key = .flag_effort,
    },
    .{
        .usage = "--fast, --no-fast",
        .description = "Turn Fast mode on or off for an interactive session",
        .description_key = .flag_fast,
    },
    .{
        .usage = "--reply-style <id>",
        .description = "Choose how replies are phrased for an interactive session: " ++ config_runtime.output_style_choices,
        .description_key = .flag_output_style,
    },
    .{
        .usage = "--language <id>",
        .description = "Choose interface and reply language for this interactive session: " ++ config_runtime.language_choices,
        .description_key = .flag_language,
    },
    .{
        .usage = "-c",
        .description = "Resume the remembered workspace session",
        .description_key = .flag_continue,
    },
    .{
        .usage = "-r",
        .description = "Open the saved-session picker",
        .description_key = .flag_picker,
    },
    .{
        .usage = "--resume <last|id>",
        .description = "Resume the latest workspace session or an exact ID",
        .description_key = .flag_resume,
    },
    .{
        .usage = "-h, --help",
        .description = "Display this help and exit",
        .description_key = .flag_help,
    },
    .{
        .usage = "-v, --version",
        .description = "Print the reirin version and exit",
        .description_key = .flag_version,
    },
};

const top_level_examples = [_]TopLevelExample{
    .{ .command = "reirin", .description = "Start a fresh interactive session", .description_key = .example_interactive },
    .{ .command = "reirin ask \"Explain the changes in this repository\"", .description = "Run one request and exit", .description_key = .example_ask },
    .{ .command = "reirin session resume last", .description = "Continue the latest session for this workspace", .description_key = .example_resume },
    .{ .command = "reirin status --json", .description = "Inspect the current configuration as JSON", .description_key = .example_status },
};

const top_level_key_groups = [_]TopLevelKeyGroup{
    .{ .title = "While a turn runs", .title_key = .keys_running, .keys = &.{
        .{ .usage = "Enter, Ctrl+S", .description = "Queue a message for the next model request; streaming continues", .description_key = .key_steer },
        .{ .usage = "Ctrl+Q", .description = "Queue a follow-up for when the turn would finish (Kitty: Ctrl+Enter)", .description_key = .key_follow_up },
        .{ .usage = "Ctrl+B", .description = "Move the turn to the background and start a new one", .description_key = .key_background },
        .{ .usage = "Esc Esc", .description = "Restore queued messages to the draft, then interrupt", .description_key = .key_interrupt },
    } },
    .{ .title = "While idle", .title_key = .keys_idle, .keys = &.{
        .{ .usage = "Enter, Ctrl+S", .description = "Submit the request", .description_key = .key_submit },
        .{ .usage = "Ctrl+B, Ctrl+F", .description = "Move the cursor left or right", .description_key = .key_cursor },
        .{ .usage = "Alt+Enter, Shift+Enter", .description = "Insert a newline", .description_key = .key_newline },
    } },
    .{ .title = "Transcript viewer (Ctrl+O)", .title_key = .keys_viewer, .keys = &.{
        .{ .usage = "↑ ↓ PgUp PgDn", .description = "Scroll the transcript", .description_key = .key_scroll },
        .{ .usage = "Tab, Shift+Tab", .description = "Select the next or previous task", .description_key = .key_select },
        .{ .usage = "Enter", .description = "Open the selected task read-only", .description_key = .key_open },
        .{ .usage = "x", .description = "Request cancellation of a running task; y confirms", .description_key = .key_cancel },
        .{ .usage = "Esc", .description = "Dismiss, leave a detail, then close the viewer", .description_key = .key_back },
    } },
};

const top_level_notes = [_][]const u8{
    "Run `reirin <command> --help` for command-specific usage and options.",
    "Run `/help` inside an interactive session for slash commands.",
};

pub const top_level_registry = TopLevelRegistry{
    .specs = top_level_specs[0..],
    .description = "Fast, native coding agent for the terminal.",
    .description_key = .product_description,
    .interactive_hint = "reirin starts an interactive session by default. Use `reirin ask` to run one noninteractive request.",
    .interactive_hint_key = .interactive_hint,
    .help_groups = top_level_help_groups[0..],
    .flags = top_level_flags[0..],
    .debugging_flags = &command_specs.debugging_flags,
    .key_groups = top_level_key_groups[0..],
    .examples = top_level_examples[0..],
    .notes = top_level_notes[0..],
    .note_keys = &.{ .note_command_help, .note_slash_help },
};

const slash_specs = [_]SlashSpec{
    .{ .kind = .help, .command = "/help", .help_entry = "/help", .completion_description = "show available slash commands", .description_key = .slash_help, .presentation_category = .general, .show_in_welcome = true },
    .{ .kind = .new_session, .command = "/new", .help_entry = "/new", .completion_description = "start a fresh session", .description_key = .slash_new, .presentation_category = .session, .show_in_welcome = true },
    .{ .kind = .resume_session, .command = "/resume", .help_entry = "/resume", .completion_description = "resume a saved session", .description_key = .slash_resume, .presentation_category = .session },
    .{ .kind = .fork_session, .command = "/fork", .help_entry = "/fork [entry-id]", .completion_description = "fork an earlier message into an independent session", .description_key = .slash_fork, .presentation_category = .session, .has_args = true, .accepts_payload = true },
    .{ .kind = .session_tree, .command = "/tree", .help_entry = "/tree [entry-id|label entry-id text|unlabel entry-id|recover [backup-id]]", .completion_description = "browse branches and restore a conversation or workspace", .description_key = .slash_tree, .presentation_category = .session, .has_args = true, .accepts_payload = true },

    .{ .kind = .rename_session, .command = "/rename", .help_entry = "/rename <title>", .completion_description = "rename the current session", .description_key = .slash_rename, .presentation_category = .session, .has_args = true, .accepts_payload = true },
    .{ .kind = .provider, .command = "/provider", .help_entry = "/provider", .completion_description = "choose or visually add a model provider", .description_key = .slash_provider, .presentation_category = .account, .has_args = true },
    .{ .kind = .usage, .command = "/usage", .aliases = &.{"/cost"}, .help_entry = "/usage (/cost)", .completion_description = "show turns, tokens, models, and spend", .description_key = .slash_usage, .presentation_category = .account },
    .{ .kind = .status, .command = "/status", .help_entry = "/status", .completion_description = "show runtime configuration", .description_key = .slash_status, .presentation_category = .general, .show_in_welcome = true },
    .{ .kind = .crew, .command = "/crew", .help_entry = "/crew [--json]", .completion_description = "watch your digital employees work", .description_key = .slash_crew, .presentation_category = .workspace, .has_args = true, .accepts_payload = true },
    .{ .kind = .whiteboard, .command = "/whiteboard", .aliases = &.{"/wb"}, .help_entry = "/whiteboard (/wb)", .completion_description = "open the shared voice and co-drawing whiteboard", .presentation_category = .workspace },
    .{ .kind = .image, .command = "/image", .aliases = &.{"/img"}, .help_entry = "/image [path|clear] (/img)", .completion_description = "paste an image from the clipboard, attach a file, or clear images", .description_key = .slash_image, .presentation_category = .media, .has_args = true, .accepts_payload = true },
    .{ .kind = .model, .command = "/model", .help_entry = "/model <id-or-query>", .completion_description = "choose what model and reasoning effort to use", .description_key = .slash_model, .presentation_category = .model, .has_args = true, .accepts_payload = true },
    .{ .kind = .permissions, .command = "/permissions", .help_entry = "/permissions [ask|auto|full-access|reset]", .completion_description = "choose what reirin is allowed to do", .description_key = .slash_permissions, .presentation_category = .security, .show_in_welcome = true, .has_args = true, .accepts_payload = true },
    .{ .kind = .allowlist, .command = "/allowlist", .help_entry = "/allowlist [view [effective|local|user]|[local|user] add|remove|reset ...]", .completion_description = "manage trusted commands, tools, and URLs", .description_key = .slash_allowlist, .presentation_category = .security, .show_in_welcome = true, .has_args = true, .accepts_payload = true },
    .{ .kind = .undo, .command = "/undo", .help_entry = "/undo", .completion_description = "undo the latest tracked file operation", .description_key = .slash_undo, .presentation_category = .session },
    .{ .kind = .mcp, .command = "/mcp", .help_entry = "/mcp [list|resource|prompt|add|remove|path|reload|auth|logout|trust]", .completion_description = "manage MCP servers, resources, prompts, and project trust", .description_key = .slash_mcp, .presentation_category = .extensions, .has_args = true, .accepts_payload = true },
    .{ .kind = .skills, .command = "/skills", .help_entry = "/skills [list|add|install|show|create|remove|path] [name|url|path] ($ opens skill search); use $name, forbid this request with !$name; leading /name still works", .help_entry_key = .skills_help_entry, .completion_description = "browse and manage skills", .description_key = .slash_skills, .presentation_category = .extensions, .has_args = true, .accepts_payload = true },
    .{ .kind = .copy, .command = "/copy", .help_entry = "/copy", .completion_description = "copy the last assistant response", .description_key = .slash_copy, .presentation_category = .session },
    .{ .kind = .trace, .command = "/trace", .help_entry = "/trace", .completion_description = "copy a private diagnostic trace", .description_key = .slash_trace, .presentation_category = .product },
    .{ .kind = .compact, .command = "/compact", .help_entry = "/compact", .completion_description = "summarize context into a fresh window", .description_key = .slash_compact, .presentation_category = .session },
    command_specs.computer_slash_spec,
    .{ .kind = .settings, .command = "/settings", .help_entry = command_specs.settings_help_entry, .completion_description = command_specs.settings_description, .description_key = .slash_settings, .presentation_category = .appearance, .has_args = true, .accepts_payload = true },
    .{ .kind = .fast, .command = "/fast", .help_entry = "/fast", .completion_description = "toggle Fast mode when supported", .description_key = .slash_fast, .presentation_category = .model },
    .{ .kind = .notifications, .command = "/sound", .help_entry = "/sound [on|off|max]", .completion_description = "toggle sounds and terminal bells", .description_key = .slash_sound, .presentation_category = .appearance, .has_args = true, .accepts_payload = true },
    .{ .kind = .workspace, .command = "/workspace", .help_entry = "/workspace [list|add PATH|remove PATH|clear]", .completion_description = "manage additional workspace directories", .description_key = .slash_workspace, .presentation_category = .workspace, .show_in_welcome = true, .has_args = true, .accepts_payload = true },
    .{ .kind = .version, .command = "/version", .help_entry = "/version", .completion_description = "show the reirin version", .description_key = .slash_version, .presentation_category = .general },
    .{ .kind = .update, .command = "/update", .help_entry = "/update", .completion_description = "check for and install a newer reirin nightly", .description_key = .slash_update, .presentation_category = .general },
    .{ .kind = .quit, .command = "/quit", .aliases = &.{"/exit"}, .help_entry = "/quit", .completion_description = "exit the interactive shell", .description_key = .slash_quit, .presentation_category = .general, .show_in_welcome = true },
};

pub const slash_registry = SlashRegistry{ .commands = slash_specs[0..] };

test "update remains a product command without an agent tool entry" {
    const tools = @import("tools.zig");
    try std.testing.expect(tools.lookup("update") == null);
    try std.testing.expect(tools.lookup("/update") == null);
}
