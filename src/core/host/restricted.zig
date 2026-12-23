//! Shared in-process profile for SDK and terminal WASM compositions.
//! The embedding owns provider transport, credentials, tools, and persistence.
const std = @import("std");
const engine_config = @import("engine/config.zig");
const provider_set = @import("../providers/provider_set.zig");
const context_contract = @import("../workspace/context_contract.zig");
const builtin_modes = @import("../../builtins/modes.zig");
const js_host_workspace = @import("../hosts/js_host_workspace.zig");
const host_target = @import("../hosts/target.zig");
const config_runtime = @import("../config/config_runtime.zig");
const config_store = @import("../config/js_host_config_store.zig");
const telemetry = @import("../telemetry/telemetry.zig");

pub const Options = struct {
    providers: provider_set.Set,
    effort: ?[]const u8 = null,
    fast: ?bool = null,
    browser_terminal: bool = false,
    workspace_host: ?js_host_workspace.Capability = null,
};

/// Borrowed option strings/provider state must outlive the Host or ACP runtime.
pub fn config(options: Options) engine_config.Config {
    const workspace = if (options.browser_terminal) options.workspace_host else null;
    return .{
        .auth_mode = .host_managed,
        .default_model = "",
        .default_agent_step_limit = 64,
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .gateway_models_path = "",
        .provider_set = options.providers,
        .prompt_policy = .{ .system_prompt = "" },
        .ignored_list_entries = &.{},
        .max_list_entries = 0,
        .max_read_file_bytes = 0,
        .max_read_file_lines = 0,
        .max_read_file_line_len = 0,
        .max_command_output_bytes = 0,
        .max_tool_result_bytes = 64 * 1024,
        .context_registry = .{ .default_provider = context_contract.empty_provider },
        .mode_registry = builtin_modes.registry,
        .effort_override = options.effort,
        .fast_override = options.fast,
        .workspace_root_override = if (workspace) |host| host.info.root() else "/",
        .home_override = if (workspace) |host| host.info.home() else null,
        .browser_terminal = options.browser_terminal,
        .workspace_host = workspace,
        .allow_acp_mcp = false,
        .allow_native_tools = false,
        .minimal_kernel = true,
    };
}

/// SDK WASI arguments precede the terminal's CLI arguments (and follow the
/// core's `acp` marker). The argument backing storage outlives the runtime.
pub const WasmInputs = struct {
    provider_settings: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    fast: ?bool = null,

    pub fn consume(self: *WasmInputs, arg: []const u8) !bool {
        const settings_prefix = "--host-provider-settings=";
        const effort_prefix = "--host-effort=";
        if (std.mem.startsWith(u8, arg, settings_prefix)) {
            self.provider_settings = arg[settings_prefix.len..];
        } else if (std.mem.startsWith(u8, arg, effort_prefix)) {
            self.effort = arg[effort_prefix.len..];
        } else if (std.mem.startsWith(u8, arg, "--host-fast=")) {
            self.fast = if (std.mem.eql(u8, arg, "--host-fast=true")) true else if (std.mem.eql(u8, arg, "--host-fast=false")) false else return error.InvalidHostFast;
        } else return false;
        return true;
    }
};

test "restricted profile leaves native transports and native capabilities unavailable" {
    const cfg = config(.{ .providers = .{}, .effort = "high", .fast = true });
    try std.testing.expectEqual(.host_managed, cfg.auth_mode);
    try std.testing.expect(cfg.minimal_kernel);
    try std.testing.expect(!cfg.allow_acp_mcp);
    try std.testing.expect(!cfg.allow_native_tools);
    try std.testing.expectEqualStrings("high", cfg.effort_override.?);
    try std.testing.expectEqual(@as(?bool, true), cfg.fast_override);
    try std.testing.expectEqual(@as(usize, 0), cfg.max_list_entries);
    try std.testing.expectEqual(@as(usize, 0), cfg.max_command_output_bytes);
    try std.testing.expectEqualStrings("/", cfg.workspace_root_override.?);
    try std.testing.expect(!cfg.browser_terminal);
    try std.testing.expect(cfg.workspace_host == null);
}

test "restricted workspace metadata applies only to the terminal profile" {
    const Boundary = struct {
        fn execute(_: std.mem.Allocator, _: []const u8, _: []const u8, _: u32) @typeInfo(@typeInfo(@FieldType(js_host_workspace.Executor, "execute_fn")).pointer.child).@"fn".return_type.? {
            return error.WorkspaceUnavailable;
        }
    };
    var info: js_host_workspace.Info = .{
        .root_span = .{ .offset = 0, .len = 10 },
        .cwd_span = .{ .offset = 0, .len = 10 },
        .home_span = .{ .offset = 10, .len = 13 },
        .git_available = false,
        .ephemeral = true,
        .permission = .prompt,
    };
    @memcpy(info.storage[0..10], "/workspace");
    @memcpy(info.storage[10..23], "/home/visitor");
    const workspace: js_host_workspace.Capability = .{ .info = &info, .executor = .{ .execute_fn = Boundary.execute } };
    const terminal = config(.{ .providers = .{}, .browser_terminal = true, .workspace_host = workspace });
    try std.testing.expectEqualStrings("/workspace", terminal.workspace_root_override.?);
    try std.testing.expectEqualStrings("/home/visitor", terminal.home_override.?);
    try std.testing.expect(terminal.workspace_host.?.info.permission == .prompt);
    try std.testing.expect(!terminal.allow_native_tools);
    try std.testing.expect(!terminal.allow_acp_mcp);
    const core = config(.{ .providers = .{}, .workspace_host = workspace });
    try std.testing.expect(core.workspace_host == null);
    try std.testing.expect(core.home_override == null);
    try std.testing.expectEqualStrings("/", core.workspace_root_override.?);
}

test "restricted WASM arguments carry explicit settings and leave terminal arguments alone" {
    var inputs: WasmInputs = .{};
    try std.testing.expectEqual(@as(?bool, null), inputs.fast);
    try std.testing.expect(try inputs.consume("--host-provider-settings={\"model\":\"test/model\"}"));
    try std.testing.expect(try inputs.consume("--host-effort=high"));
    try std.testing.expect(try inputs.consume("--host-fast=false"));
    try std.testing.expect(!try inputs.consume("--model"));
    try std.testing.expect(!try inputs.consume("--"));
    try std.testing.expectError(error.InvalidHostFast, inputs.consume("--host-fast=1"));
    try std.testing.expectEqualStrings("{\"model\":\"test/model\"}", inputs.provider_settings.?);
    try std.testing.expectEqualStrings("high", inputs.effort.?);
    try std.testing.expectEqual(@as(?bool, false), inputs.fast);
}

/// Only the terminal profile calls the existing SDK configuration ABI. Core
/// embeddings continue to take their complete configuration from their caller.
pub fn restoreConfig(state: anytype) !void {
    if (comptime host_target.is_wasm) {
        if (!state.cfg.browser_terminal) return;
        if (try loadConfig(state.alloc, "model")) |model| {
            defer state.alloc.free(model);
            if (state.cfg.model_override == null and state.cfg.launch.model == null and state.cfg.launch.provider == null) {
                if (validStoredModel(model)) {
                    const argument = config_runtime.resolveModelArgument(state.configured_providers, model);
                    const selected = try state.alloc.dupe(u8, argument.model);
                    state.alloc.free(state.selected_model);
                    state.selected_model = selected;
                    if (argument.provider) |provider| state.provider = provider;
                } else telemetry.log(.warn, "host_config", .{}, "restore_ignored id=model reason=invalid_value", .{});
            }
        }
        if (try loadConfig(state.alloc, "mode")) |mode| {
            defer state.alloc.free(mode);
            if (state.cfg.mode_registry.lookup(mode)) |registered| {
                state.cfg.mode_registry.default_mode_id = registered.id;
                state.permission_mode = registered.permission_mode;
            } else telemetry.log(.warn, "host_config", .{}, "restore_ignored id=mode reason=invalid_value", .{});
        }
    }
}

fn loadConfig(alloc: std.mem.Allocator, id: []const u8) !?[]u8 {
    return config_store.load(alloc, id) catch |err| {
        if (err == error.OutOfMemory) return err;
        telemetry.log(.warn, "host_config", .{}, "restore_ignored id={s} reason=host_failure", .{id});
        return null;
    };
}

fn validStoredModel(value: []const u8) bool {
    @import("../config/settings_store.zig").validateModel(value) catch return false;
    return true;
}

/// Accepted runtime state remains authoritative when an optional host store
/// fails. The SDK reports config.persist_error; keep the established diagnostic.
pub fn persistAccepted(id: []const u8, value: []const u8) void {
    if (comptime host_target.is_wasm) {
        config_store.setAccepted(id, value) catch {
            telemetry.log(.warn, "host_config", .{}, "persist_ignored id={s} reason=host_failure", .{id});
        };
    }
}
