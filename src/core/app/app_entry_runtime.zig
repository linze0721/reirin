const std = @import("std");
const DebugOptions = @import("debug_options.zig").DebugOptions;
const acp_runner = @import("../cli/acp_runner.zig");
const cli_surface = @import("../cli/cli_surface.zig");
const credentials = @import("../auth/credentials.zig");
const i18n = @import("../i18n/i18n.zig");
const output_messages = @import("../i18n/messages/output.zig");
const process_provider = @import("../execution/process_provider.zig");
const provider_set = @import("../providers/provider_set.zig");
const host = @import("../hosts/host.zig");
const io_mod = @import("../shared/io.zig");
const prompt_policy = @import("../config/prompt_policy.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const context_contract = @import("../workspace/context_contract.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const mcp_command_provider = @import("../mcp/command_provider.zig");
const mcp_health = @import("../mcp/health.zig");
const mcp_runtime = @import("../mcp/mcp_runtime.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");

const Allocator = std.mem.Allocator;

pub const Config = struct {
    version: []const u8 = "",
    auth_mode: credentials.AuthMode = .local,
    debug_options: DebugOptions = .{},
    command_catalog: command_specs.TopLevelRegistry,
    default_agent_step_limit: usize,
    models_path: []const u8,
    gateway_retry_count: usize,
    provider_set: provider_set.Set,
    process_provider: process_provider.Provider = process_provider.unavailable_provider,
    url_opener: host.UrlOpener,
    prompt_policy: prompt_policy.Policy,
    skill_root_policy: skill_contract.RootPolicy,
    ignored_list_entries: []const []const u8,
    max_list_entries: usize,
    max_read_file_bytes: usize,
    max_read_file_lines: usize,
    max_read_file_line_len: usize,
    max_command_output_bytes: usize,
    max_tool_result_bytes: usize,
    context_registry: context_contract.Registry,
    mode_registry: mode_registry.Registry,
    tool_set: tool_set_contract.ToolSet,
    inspect_mcp_profile_config: mcp_contract.InspectProfileConfigFn,
    inspect_mcp_local_config: mcp_health.InspectLocalConfigFn =
        mcp_health.inspectLocalConfigUnavailable,
    load_mcp_runtime: mcp_runtime.LoadRuntimeFn,
    add_mcp_profile_server: mcp_command_provider.AddProfileServerFn =
        mcp_command_provider.addProfileServerUnavailable,
    remove_mcp_profile_server: mcp_command_provider.RemoveProfileServerFn =
        mcp_command_provider.removeProfileServerUnavailable,
    acp_runner: acp_runner.Runner,
};

const BeforeInteractiveResult = union(enum) {
    interactive: cli_surface.InteractiveLaunch,
    returned,
    exit: u8,
};

const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;
const RunDeps = struct {
    stderr_ctx: ?*anyopaque = null,
    write_stderr: WriteFn = writeRealStderr,
};

pub fn runBeforeInteractive(alloc: Allocator, args: []const [:0]const u8, cfg: Config) !BeforeInteractiveResult {
    const run_result = cli_surface.runIfRequested(alloc, args, cliSurfaceConfig(cfg)) catch |err| switch (err) {
        // The command already printed its own localized diagnostic.
        error.UnknownCliCommand, error.FailureReported => return .{ .exit = 1 },
        else => {
            tryWriteErrorMessage(.{}, err);
            return .{ .exit = 1 };
        },
    };

    return beforeInteractiveResultFromRunResult(alloc, run_result, cfg.debug_options.bench);
}

fn beforeInteractiveResultFromRunResult(alloc: Allocator, run_result: cli_surface.RunResult, bench: bool) BeforeInteractiveResult {
    switch (run_result) {
        .interactive => |launch| {
            if (bench) {
                var mutable_launch = launch;
                mutable_launch.deinit(alloc);
                return .returned;
            }
            return .{ .interactive = launch };
        },
        .handled_success => return .returned,
        .handled_failure => return .{ .exit = 1 },
        .handled_exit => |code| return if (code == 0) .returned else .{ .exit = code },
    }
}

fn cliSurfaceConfig(cfg: Config) cli_surface.Config {
    return .{
        .version = cfg.version,
        .auth_mode = cfg.auth_mode,
        .debug_options = cfg.debug_options,
        .command_catalog = cfg.command_catalog,
        .default_agent_step_limit = cfg.default_agent_step_limit,
        .models_path = cfg.models_path,
        .gateway_retry_count = cfg.gateway_retry_count,
        .provider_set = cfg.provider_set,
        .process_provider = cfg.process_provider,
        .url_opener = cfg.url_opener,
        .prompt_policy = cfg.prompt_policy,
        .skill_root_policy = cfg.skill_root_policy,
        .ignored_list_entries = cfg.ignored_list_entries,
        .max_list_entries = cfg.max_list_entries,
        .max_read_file_bytes = cfg.max_read_file_bytes,
        .max_read_file_lines = cfg.max_read_file_lines,
        .max_read_file_line_len = cfg.max_read_file_line_len,
        .max_command_output_bytes = cfg.max_command_output_bytes,
        .max_tool_result_bytes = cfg.max_tool_result_bytes,
        .context_registry = cfg.context_registry,
        .mode_registry = cfg.mode_registry,
        .tool_set = cfg.tool_set,
        .inspect_mcp_profile_config = cfg.inspect_mcp_profile_config,
        .inspect_mcp_local_config = cfg.inspect_mcp_local_config,
        .load_mcp_runtime = cfg.load_mcp_runtime,
        .add_mcp_profile_server = cfg.add_mcp_profile_server,
        .remove_mcp_profile_server = cfg.remove_mcp_profile_server,
        .acp_runner = cfg.acp_runner,
    };
}

fn writeRealStderr(_: ?*anyopaque, text: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text);
}

fn writeStderr(deps: RunDeps, text: []const u8) void {
    deps.write_stderr(deps.stderr_ctx, text) catch {};
}

fn tryWriteErrorMessage(deps: RunDeps, err: anyerror) void {
    writeStderr(deps, "reirin: ");
    writeStderr(deps, if (err == error.InvalidAuth)
        output_messages.text(i18n.resolve(.auto), .config_invalid_credential_auth)
    else
        @errorName(err));
    writeStderr(deps, "\n");
}
