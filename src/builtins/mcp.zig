const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../core/shared/mem_utils.zig");

const builtin_tools = @import("tools.zig");
const telemetry = @import("../core/telemetry/telemetry.zig");
const io_mod = @import("../core/shared/io.zig");
const command_provider_contract = @import("../core/mcp/command_provider.zig");
const mcp_contract = @import("../core/mcp/mcp_contract.zig");
const mcp_health = @import("../core/mcp/health.zig");
const project_config = @import("../core/mcp/project_config.zig");
const workspace_config = @import("../core/mcp/workspace_config.zig");
const mcp_runtime = @import("../core/mcp/mcp_runtime.zig");
const config_runtime = @import("../core/config/config_runtime.zig");
const elicitation = @import("../core/mcp/elicitation.zig");
const profile_paths = @import("../core/shared/profile_paths.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const test_env = @import("../core/shared/test_env.zig");
const i18n = @import("../core/i18n/i18n.zig");
const messages = @import("../core/i18n/messages/mcp_commands.zig");
const localized = @import("../core/i18n/localized_text.zig");

const Allocator = std.mem.Allocator;
const CommandRequest = command_provider_contract.Request;
const CommandResult = command_provider_contract.Result;
const McpServerConfig = mcp_contract.McpServerConfig;
const McpTransport = mcp_contract.McpTransport;

const profile_lock_deadline_ms: u64 = 2_000;

pub const command_provider = command_provider_contract.Provider{ .handle_fn = handleCommand };

fn handleCommand(alloc: Allocator, rest: []const u8, command_request: CommandRequest) !CommandResult {
    const trimmed = std.mem.trim(u8, rest, " \t");
    if (trimmed.len == 0) {
        const summarize = command_request.summarize_servers orelse
            command_request.list_servers_and_tools;
        const summary = try summarize(command_request.list_ctx, alloc);
        errdefer summary.deinit(alloc);
        return .{
            .display = .{
                .block = try appendProfileWarning(
                    alloc,
                    profileHome(command_request.home),
                    summary,
                ),
            },
        };
    }
    if (std.mem.eql(u8, trimmed, "list")) {
        const listing = try command_request.list_servers_and_tools(
            command_request.list_ctx,
            alloc,
        );
        errdefer listing.deinit(alloc);
        return .{
            .display = .{
                .block = try appendProfileWarning(
                    alloc,
                    profileHome(command_request.home),
                    listing,
                ),
            },
        };
    }

    if (std.mem.startsWith(u8, trimmed, "resource ")) {
        return handleResourceCommand(alloc, std.mem.trimStart(u8, trimmed[9..], " \t"), command_request);
    }
    if (std.mem.startsWith(u8, trimmed, "prompt ")) {
        return handlePromptCommand(alloc, std.mem.trimStart(u8, trimmed[7..], " \t"), command_request);
    }

    const home = profileHome(command_request.home) orelse return lineText(alloc, .home_unavailable, false);
    const config_path = try profile_paths.mcpConfigPath(alloc, home);
    defer mem_utils.free(alloc, config_path);

    if (std.mem.eql(u8, trimmed, "path")) {
        return lineLiteral(alloc, config_path, false);
    }

    if (std.mem.eql(u8, trimmed, "reload")) {
        var maybe_document: ?project_config.ProfileParseResult =
            loadProfileDocumentFromPath(alloc, config_path) catch null;
        defer if (maybe_document) |*document| document.deinit(alloc);
        if (maybe_document) |document| if (document.diagnostic) |warning| {
            const warning_text = try profileWarning(alloc, warning);
            errdefer warning_text.deinit(alloc);
            const separator = try ownedLiteral(alloc, "\n");
            errdefer separator.deinit(alloc);
            const evaluation = try localized.text(.mcp_commands, "reload_evaluating").clone(alloc);
            errdefer evaluation.deinit(alloc);
            return .{
                .display = .{ .line = .{ .concat = try alloc.dupe(localized.LocalizedText, &.{ warning_text, separator, evaluation }) } },
                .reload = true,
                .report_reload = true,
            };
        };
        return .{
            .display = .{
                .line = try localized.text(.mcp_commands, "reload_evaluating").clone(alloc),
            },
            .reload = true,
            .report_reload = true,
        };
    }

    if (std.mem.startsWith(u8, trimmed, "trust ")) {
        var tokens = std.mem.tokenizeAny(u8, trimmed[6..], " \t");
        const operation = tokens.next() orelse
            return lineText(alloc, .trust_usage, false);
        if (std.mem.eql(u8, operation, "approve-all")) {
            if (tokens.next() != null) return lineText(alloc, .trust_approve_all_usage, false);
            return .{
                .display = .{ .line = try localized.text(.mcp_commands, "trust_approve_all").clone(alloc) },
                .project_action = .approve_all,
            };
        }
        if (std.mem.eql(u8, operation, "reset")) {
            if (tokens.next() != null) return lineText(alloc, .trust_reset_usage, false);
            return .{
                .display = .{ .line = try localized.text(.mcp_commands, "trust_reset").clone(alloc) },
                .project_action = .reset,
            };
        }
        const name = tokens.next() orelse
            return lineText(alloc, .trust_server_usage, false);
        if (tokens.next() != null) return lineText(alloc, .trust_server_usage, false);
        if (std.mem.eql(u8, operation, "approve")) {
            return .{
                .display = .{ .line = try localized.formatTuple(alloc, .mcp_commands, "trust_approve", .{name}) },
                .project_action = .{ .approve = name },
            };
        }
        if (std.mem.eql(u8, operation, "reject")) {
            return .{
                .display = .{ .line = try localized.formatTuple(alloc, .mcp_commands, "trust_reject", .{name}) },
                .project_action = .{ .reject = name },
            };
        }
        return lineText(alloc, .trust_usage, false);
    }

    if (std.mem.eql(u8, trimmed, "auth") or std.mem.startsWith(u8, trimmed, "auth ")) {
        var tokens = std.mem.tokenizeAny(u8, trimmed[4..], " \t");
        const name = tokens.next() orelse
            return lineText(alloc, .auth_usage, false);
        const confirmation = tokens.next();
        if (tokens.next() != null or
            (confirmation != null and !std.mem.eql(u8, confirmation.?, "--open")))
        {
            return lineText(alloc, .auth_usage, false);
        }
        const validate = command_request.validate_authentication_server orelse
            return lineText(alloc, .auth_unavailable, false);
        validate(command_request.auth_ctx orelse command_request.list_ctx, name) catch |err| {
            return lineMessage(alloc, .auth_failed, .{ name, @errorName(err) }, false);
        };
        if (confirmation == null) {
            return lineMessage(alloc, .auth_confirm, .{name}, false);
        }
        const authenticate = command_request.authenticate_server orelse
            return lineText(alloc, .auth_unavailable, false);
        const authentication = authenticate(
            command_request.auth_ctx orelse command_request.list_ctx,
            name,
        ) catch |err| {
            return lineMessage(alloc, .auth_failed, .{ name, @errorName(err) }, false);
        };
        return switch (authentication) {
            .started => lineMessage(alloc, .auth_started, .{name}, false),
            .busy => lineMessage(alloc, .auth_busy, .{name}, false),
        };
    }

    if (std.mem.startsWith(u8, trimmed, "logout ")) {
        const name = std.mem.trim(u8, trimmed[7..], " \t");
        if (name.len == 0 or std.mem.indexOfAny(u8, name, " \t") != null) {
            return lineText(alloc, .logout_usage, false);
        }
        const logout = command_request.logout_server orelse
            return lineText(alloc, .logout_unavailable, false);
        const result = logout(
            command_request.auth_ctx orelse command_request.list_ctx,
            name,
        ) catch |err| {
            return lineMessage(alloc, .logout_failed, .{ name, @errorName(err) }, false);
        };
        if (result.busy) {
            return lineMessage(alloc, .logout_busy, .{name}, false);
        }
        if (!result.removed) {
            return lineMessage(alloc, .logout_not_found, .{name}, false);
        }
        if (result.repaired_entries > 0) {
            const text = if (result.revocation_failed)
                try localized.formatTuple(
                    alloc,
                    .mcp_commands,
                    "logout_repaired_revocation_failed",
                    .{
                        name,
                        result.repaired_entries,
                        localized.text(.mcp_commands, if (result.repaired_entries == 1) "credential_entry" else "credential_entries"),
                    },
                )
            else
                try localized.formatTuple(
                    alloc,
                    .mcp_commands,
                    "logout_repaired",
                    .{
                        name,
                        result.repaired_entries,
                        localized.text(.mcp_commands, if (result.repaired_entries == 1) "credential_entry" else "credential_entries"),
                    },
                );
            return .{
                .display = .{ .line = text },
                .reload = false,
            };
        }
        if (result.revocation_failed) {
            return lineMessage(alloc, .logout_revocation_failed, .{name}, false);
        }
        return lineMessage(alloc, .logout_success, .{name}, false);
    }

    if (std.mem.startsWith(u8, trimmed, "remove ")) {
        const name = std.mem.trim(u8, trimmed[7..], " \t");
        if (name.len == 0) {
            return lineText(alloc, .remove_usage, false);
        }

        const removal = removeProfileServerFromPath(alloc, config_path, name) catch |err| {
            return lineMessage(alloc, .remove_failed, .{ name, @errorName(err) }, false);
        };
        if (!removal.removed) {
            return lineMessage(alloc, .server_not_found, .{name}, false);
        }
        return lineMessage(alloc, .removed, .{name}, true);
    }

    if (std.mem.startsWith(u8, trimmed, "add ")) {
        var tokens: std.ArrayList([]const u8) = .empty;
        defer tokens.deinit(alloc);

        var it = std.mem.tokenizeAny(u8, trimmed[4..], " \t");
        while (it.next()) |token| try tokens.append(alloc, token);

        var intent = command_provider_contract.parseAddIntent(tokens.items) catch |err| switch (err) {
            error.McpAddUsage => return lineText(alloc, .add_usage, false),
            else => return lineMessage(alloc, .saving_failed, .{@errorName(err)}, false),
        };
        if (command_request.add_env.len > 0) switch (intent) {
            .local => |*local| local.env = command_request.add_env,
            .http => return lineMessage(alloc, .saving_failed, .{@errorName(error.McpConfigInvalidEnvironment)}, false),
        };
        const warning = addProfileServerToPath(alloc, config_path, intent) catch |err| {
            return lineMessage(alloc, .saving_failed, .{@errorName(err)}, false);
        };
        const name = switch (intent) {
            .local => |local| local.name,
            .http => |http| http.name,
        };
        if (warning) |value| {
            const warning_text = try profileWarning(alloc, value);
            defer warning_text.deinit(alloc);
            return lineMessage(alloc, .warning_saved, .{ warning_text, name }, true);
        }
        return lineMessage(alloc, .saved, .{name}, true);
    }

    return lineText(alloc, .command_usage, false);
}

fn appendProfileWarning(
    alloc: Allocator,
    home: ?[]const u8,
    owned_body: localized.LocalizedText,
) !localized.LocalizedText {
    const home_path = home orelse return owned_body;
    const path = try profile_paths.mcpConfigPath(alloc, home_path);
    defer mem_utils.free(alloc, path);
    var document = loadProfileDocumentFromPath(alloc, path) catch |err| {
        telemetry.log(.warn, "mcp", .{}, "profile warning load failed err={s}", .{@errorName(err)});
        return owned_body;
    };
    defer document.deinit(alloc);
    const warning = document.diagnostic orelse return owned_body;
    const parts = try alloc.alloc(localized.LocalizedText, 4);
    errdefer alloc.free(parts);
    parts[1] = try ownedLiteral(alloc, "\n");
    errdefer parts[1].deinit(alloc);
    parts[2] = try profileWarning(alloc, warning);
    errdefer parts[2].deinit(alloc);
    parts[3] = try ownedLiteral(alloc, "\n");
    parts[0] = owned_body;
    return .{ .concat = parts };
}

fn profileWarning(alloc: Allocator, warning: project_config.ProfileDiagnostic) !localized.LocalizedText {
    const parts = try alloc.alloc(localized.LocalizedText, if (warning.key() != null) 3 else 2);
    errdefer alloc.free(parts);
    var initialized: usize = 0;
    errdefer for (parts[0..initialized]) |part| part.deinit(alloc);
    const cause = localized.text(.mcp_commands, @tagName(warning.cause));
    parts[initialized] = try localized.formatTuple(alloc, .mcp_commands, "warning_prefix", .{cause});
    initialized += 1;
    if (warning.key()) |key| {
        const encoded = try text_utils.encodeTerminalSafe(alloc, key, 128);
        defer mem_utils.free(alloc, encoded.bytes);
        parts[initialized] = try localized.formatTuple(alloc, .mcp_commands, "warning_key", .{encoded.bytes});
        initialized += 1;
    }
    parts[initialized] = try localized.formatTuple(alloc, .mcp_commands, "warning_additional_matches", .{warning.additional_matches});
    return .{ .concat = parts };
}

fn handleResourceCommand(alloc: Allocator, rest: []const u8, command_request: CommandRequest) !CommandResult {
    var input = rest;
    const action = takeToken(&input) orelse return lineText(alloc, .resource_usage, false);
    const context = command_request.feature_ctx orelse command_request.list_ctx;
    if (std.mem.eql(u8, action, "list") or std.mem.eql(u8, action, "templates")) {
        const server = takeToken(&input) orelse return lineText(alloc, .resource_list_usage, false);
        if (takeToken(&input) != null) return lineText(alloc, .resource_list_usage, false);
        const callback = command_request.list_resources orelse return lineText(alloc, .resources_unavailable, false);
        const text = callback(context, alloc, server, std.mem.eql(u8, action, "templates")) catch |err| {
            return lineMessage(alloc, .resource_listing_failed, .{@errorName(err)}, false);
        };
        return .{ .display = .{ .block = text } };
    }
    if (std.mem.eql(u8, action, "read")) {
        const server = takeToken(&input) orelse return lineText(alloc, .resource_read_usage, false);
        const uri = std.mem.trim(u8, input, " \t");
        if (uri.len == 0) return lineText(alloc, .resource_read_usage, false);
        const callback = command_request.read_resource orelse return lineText(alloc, .resource_reads_unavailable, false);
        const text = callback(context, alloc, server, uri) catch |err| {
            return lineMessage(alloc, .resource_read_failed, .{@errorName(err)}, false);
        };
        return .{ .display = .{ .block = text } };
    }
    if (std.mem.eql(u8, action, "complete")) {
        const server = takeToken(&input) orelse return lineText(alloc, .resource_completion_usage, false);
        const uri_template = takeToken(&input) orelse return lineText(alloc, .resource_completion_usage, false);
        const variable_name = takeToken(&input) orelse return lineText(alloc, .resource_completion_usage, false);
        const value = std.mem.trim(u8, input, " \t");
        const callback = command_request.complete_resource orelse return lineText(alloc, .resource_completion_unavailable, false);
        const text = callback(context, alloc, server, uri_template, variable_name, value) catch |err| {
            return lineMessage(alloc, .resource_completion_failed, .{@errorName(err)}, false);
        };
        return .{ .display = .{ .block = text } };
    }
    return lineText(alloc, .resource_usage, false);
}

fn handlePromptCommand(alloc: Allocator, rest: []const u8, command_request: CommandRequest) !CommandResult {
    var input = rest;
    const action = takeToken(&input) orelse return lineText(alloc, .prompt_usage, false);
    const context = command_request.feature_ctx orelse command_request.list_ctx;
    if (std.mem.eql(u8, action, "list")) {
        const server = takeToken(&input) orelse return lineText(alloc, .prompt_list_usage, false);
        if (takeToken(&input) != null) return lineText(alloc, .prompt_list_usage, false);
        const callback = command_request.list_prompts orelse return lineText(alloc, .prompts_unavailable, false);
        const text = callback(context, alloc, server) catch |err| {
            return lineMessage(alloc, .prompt_listing_failed, .{@errorName(err)}, false);
        };
        return .{ .display = .{ .block = text } };
    }
    if (std.mem.eql(u8, action, "get")) {
        const server = takeToken(&input) orelse return lineText(alloc, .prompt_get_usage, false);
        const prompt_name = takeToken(&input) orelse return lineText(alloc, .prompt_get_usage, false);
        const arguments_json = if (std.mem.trim(u8, input, " \t").len > 0)
            std.mem.trim(u8, input, " \t")
        else
            "{}";
        const callback = command_request.get_prompt orelse return lineText(alloc, .prompt_invocation_unavailable, false);
        const text = callback(context, alloc, server, prompt_name, arguments_json) catch |err| {
            return lineMessage(alloc, .prompt_invocation_failed, .{@errorName(err)}, false);
        };
        return .{ .display = .{ .block = text } };
    }
    if (std.mem.eql(u8, action, "complete")) {
        const server = takeToken(&input) orelse return lineText(alloc, .prompt_completion_usage, false);
        const prompt_name = takeToken(&input) orelse return lineText(alloc, .prompt_completion_usage, false);
        const argument_name = takeToken(&input) orelse return lineText(alloc, .prompt_completion_usage, false);
        const value = std.mem.trim(u8, input, " \t");
        const callback = command_request.complete_prompt orelse return lineText(alloc, .prompt_completion_unavailable, false);
        const text = callback(context, alloc, server, prompt_name, argument_name, value) catch |err| {
            return lineMessage(alloc, .prompt_completion_failed, .{@errorName(err)}, false);
        };
        return .{ .display = .{ .block = text } };
    }
    return lineText(alloc, .prompt_usage, false);
}

fn takeToken(input: *[]const u8) ?[]const u8 {
    input.* = std.mem.trimStart(u8, input.*, " \t");
    if (input.*.len == 0) return null;
    const end = std.mem.indexOfAny(u8, input.*, " \t") orelse input.*.len;
    const token = input.*[0..end];
    input.* = input.*[end..];
    return token;
}

fn lineLiteral(alloc: Allocator, text: []const u8, reload: bool) !CommandResult {
    return .{ .display = .{ .line = try ownedLiteral(alloc, text) }, .reload = reload };
}

fn lineMessage(alloc: Allocator, comptime message: messages.Msg, args: anytype, reload: bool) !CommandResult {
    return .{ .display = .{ .line = try localized.formatTuple(alloc, .mcp_commands, @tagName(message), args) }, .reload = reload };
}

/// HOME as the profile root. Empty or relative values name no profile: the
/// profile path must be absolute before any `*Absolute` file API sees it.
fn profileHome(value: ?[]const u8) ?[]const u8 {
    const home = value orelse return null;
    return if (home.len > 0 and std.fs.path.isAbsolute(home)) home else null;
}

fn mutableProfileHome() error{ HomeNotSet, InvalidHome }![]const u8 {
    const home = io_mod.getenv("HOME") orelse return error.HomeNotSet;
    if (home.len == 0) return error.HomeNotSet;
    if (!std.fs.path.isAbsolute(home)) return error.InvalidHome;
    return home;
}

fn loadProjectMcpChoices(alloc: Allocator, workspace_root: []const u8) !config_runtime.ProjectMcpChoiceLoad {
    const home = profileHome(io_mod.getenv("HOME")) orelse return .{};
    return config_runtime.loadProjectMcpChoicesFromHome(alloc, home, workspace_root);
}

fn lineText(alloc: Allocator, comptime message: messages.Msg, reload: bool) !CommandResult {
    return .{ .display = .{ .line = try localized.text(.mcp_commands, @tagName(message)).clone(alloc) }, .reload = reload };
}

fn ownedLiteral(alloc: Allocator, text: []const u8) !localized.LocalizedText {
    return .{ .literal = try mem_utils.dupe(alloc, text) };
}

pub fn addProfileServer(
    alloc: Allocator,
    intent: command_provider_contract.AddIntent,
) !command_provider_contract.ProfileAddResult {
    const home = try mutableProfileHome();
    const config_path = try profile_paths.mcpConfigPath(alloc, home);
    errdefer mem_utils.free(alloc, config_path);
    const warning = try addProfileServerToPath(alloc, config_path, intent);
    return .{ .profile_path = config_path, .warning = warning };
}

pub fn removeProfileServer(
    alloc: Allocator,
    name: []const u8,
) !command_provider_contract.ProfileRemoveResult {
    const home = try mutableProfileHome();
    const config_path = try profile_paths.mcpConfigPath(alloc, home);
    errdefer mem_utils.free(alloc, config_path);
    const result = try removeProfileServerFromPath(alloc, config_path, name);
    return .{
        .profile_path = config_path,
        .removed = result.removed,
        .warning = result.warning,
    };
}

pub fn loadRuntime(
    alloc: Allocator,
    workspace_root: []const u8,
    elicitation_capabilities: elicitation.Capabilities,
) !?*mcp_runtime.McpRuntime {
    var profile: std.ArrayList(McpServerConfig) = .empty;
    defer freeConfigs(alloc, &profile);
    if (profileHome(io_mod.getenv("HOME"))) |home| {
        const config_path = try profile_paths.mcpConfigPath(alloc, home);
        defer mem_utils.free(alloc, config_path);
        profile = try loadConfigFromPath(alloc, config_path);
    }

    var choice_load = loadProjectMcpChoices(alloc, workspace_root) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        telemetry.log(.warn, "mcp", .{}, "workspace MCP choices unavailable err={s}", .{@errorName(err)});
        return runtimeFromConfigs(alloc, workspace_root, &profile, elicitation_capabilities);
    };
    defer choice_load.deinit(alloc);
    for (choice_load.diagnostics.items) |diagnostic| {
        telemetry.log(
            .warn,
            "mcp",
            .{},
            "workspace MCP choice diagnostic cause={s} server={s}",
            .{
                @tagName(diagnostic.cause),
                diagnostic.server_name orelse "none",
            },
        );
    }

    var workspace = try workspace_config.load(
        alloc,
        workspace_root,
        .workspace,
        choice_load.choices,
    );
    defer workspace.deinit(alloc);
    traceWorkspaceDiagnostics(workspace.diagnostics.items);

    var configs = try project_config.mergeNative(alloc, &profile, &workspace.configs);
    defer freeConfigs(alloc, &configs);
    var runtime = try runtimeFromConfigs(alloc, workspace_root, &configs, elicitation_capabilities);
    if (runtime == null and workspace.diagnostics.items.len > 0) {
        runtime = try alloc.create(mcp_runtime.McpRuntime);
        runtime.?.* = mcp_runtime.McpRuntime.initWithElicitation(
            alloc,
            elicitation_capabilities,
        );
        runtime.?.setWorkspaceRoot(workspace_root) catch |err| {
            runtime.?.deinit();
            alloc.destroy(runtime.?);
            return err;
        };
    }
    if (runtime) |value| {
        value.takeWorkspaceDiagnostics(&workspace.diagnostics) catch |err| {
            value.deinit();
            alloc.destroy(value);
            return err;
        };
    }
    return runtime;
}

pub fn previewNativeWorkspaceAuthority(
    alloc: Allocator,
    workspace_root: []const u8,
) ![][]u8 {
    var choice_load = loadProjectMcpChoices(alloc, workspace_root) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        telemetry.log(.warn, "mcp", .{}, "workspace MCP authority unavailable err={s}", .{@errorName(err)});
        return alloc.alloc([]u8, 0);
    };
    defer choice_load.deinit(alloc);
    var workspace = try workspace_config.load(
        alloc,
        workspace_root,
        .workspace,
        choice_load.choices,
    );
    defer workspace.deinit(alloc);
    return project_config.authorityNames(alloc, workspace.configs.items, .all);
}

fn traceWorkspaceDiagnostics(diagnostics: []const project_config.WorkspaceDiagnostic) void {
    for (diagnostics) |diagnostic| {
        telemetry.log(
            .warn,
            "mcp",
            .{},
            "workspace MCP config skipped cause={s} server={s} field={s} variable={s}",
            .{
                @tagName(diagnostic.cause),
                diagnostic.server_name orelse "none",
                if (diagnostic.environment_field) |field| @tagName(field) else "none",
                diagnostic.environment_variable orelse "none",
            },
        );
    }
}

pub fn inspectProfileConfig(
    alloc: Allocator,
) error{OutOfMemory}!mcp_contract.ProfileConfigDiagnostic {
    const home = profileHome(io_mod.getenv("HOME")) orelse return .clear;
    const config_path = try profile_paths.mcpConfigPath(alloc, home);
    defer mem_utils.free(alloc, config_path);

    var document = loadProfileDocumentFromPath(alloc, config_path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failed = err };
    };
    defer document.deinit(alloc);
    return if (document.diagnostic) |warning|
        .{ .warning = warning }
    else
        .clear;
}

pub fn inspectLocalConfig(
    alloc: Allocator,
    workspace_root: []const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    var profile: std.ArrayList(McpServerConfig) = .empty;
    defer freeConfigs(alloc, &profile);
    var profile_diagnostic: mcp_contract.ProfileConfigDiagnostic = .clear;
    if (profileHome(io_mod.getenv("HOME"))) |home| {
        const config_path = try profile_paths.mcpConfigPath(alloc, home);
        defer mem_utils.free(alloc, config_path);
        var document = loadProfileDocumentFromPath(alloc, config_path) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return emptyLocalInspection(alloc, .{ .failed = err }, @errorName(err));
        };
        defer document.deinit(alloc);
        profile_diagnostic = if (document.diagnostic) |warning|
            .{ .warning = warning }
        else
            .clear;
        profile = document.configs;
        document.configs = .empty;
    }

    var choice_load = loadProjectMcpChoices(alloc, workspace_root) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return localInspectionFromConfigs(
            alloc,
            profile.items,
            &.{},
            profile_diagnostic,
            null,
        );
    };
    defer choice_load.deinit(alloc);
    var workspace = workspace_config.load(
        alloc,
        workspace_root,
        .workspace,
        choice_load.choices,
    ) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return emptyLocalInspection(
            alloc,
            profile_diagnostic,
            @errorName(err),
        );
    };
    defer workspace.deinit(alloc);
    var configs = project_config.mergeNative(
        alloc,
        &profile,
        &workspace.configs,
    ) catch return error.OutOfMemory;
    defer freeConfigs(alloc, &configs);
    return localInspectionFromConfigs(
        alloc,
        configs.items,
        workspace.diagnostics.items,
        profile_diagnostic,
        null,
    );
}

fn emptyLocalInspection(
    alloc: Allocator,
    profile_diagnostic: mcp_contract.ProfileConfigDiagnostic,
    inspection_error: ?[]const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    return localInspectionFromConfigs(
        alloc,
        &.{},
        &.{},
        profile_diagnostic,
        inspection_error,
    );
}

fn localInspectionFromConfigs(
    alloc: Allocator,
    configs: []const McpServerConfig,
    diagnostics: []const project_config.WorkspaceDiagnostic,
    profile_diagnostic: mcp_contract.ProfileConfigDiagnostic,
    inspection_error: ?[]const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    const servers = try alloc.alloc(mcp_health.ConfiguredServerSnapshot, configs.len);
    var servers_initialized: usize = 0;
    errdefer {
        for (servers[0..servers_initialized]) |*server| server.deinit(alloc);
        mem_utils.free(alloc, servers);
    }
    for (configs, 0..) |config, index| {
        var encoded_name = try text_utils.encodeTerminalSafe(alloc, config.name, 256);
        servers[index] = .{
            .configured_name = encoded_name.bytes,
            .source = config.source,
            .scope = config.scope,
            .workspace_admission = config.workspace_admission,
            .required = config.required,
            .transport = config.transport,
        };
        encoded_name = undefined;
        servers_initialized += 1;
    }

    const issues = try alloc.alloc(mcp_health.ConfigurationIssue, diagnostics.len);
    var issues_initialized: usize = 0;
    errdefer {
        for (issues[0..issues_initialized]) |*issue| issue.deinit(alloc);
        mem_utils.free(alloc, issues);
    }
    for (diagnostics, 0..) |diagnostic, index| {
        issues[index] = try mcp_health.ConfigurationIssue.init(alloc, diagnostic);
        issues_initialized += 1;
    }
    return .{
        .profile_diagnostic = profile_diagnostic,
        .snapshot = .{
            .servers = servers,
            .configuration_issues = issues,
        },
        .inspection_error = inspection_error,
    };
}

fn runtimeFromConfigs(
    alloc: Allocator,
    workspace_root: []const u8,
    configs: *std.ArrayList(McpServerConfig),
    elicitation_capabilities: elicitation.Capabilities,
) !?*mcp_runtime.McpRuntime {
    if (configs.items.len == 0) return null;

    const runtime = try alloc.create(mcp_runtime.McpRuntime);
    errdefer alloc.destroy(runtime);
    runtime.* = mcp_runtime.McpRuntime.initWithElicitation(alloc, elicitation_capabilities);
    errdefer runtime.deinit();
    try runtime.setWorkspaceRoot(workspace_root);
    while (configs.items.len > 0) {
        var config = configs.orderedRemove(0);
        runtime.addServer(config) catch |err| {
            config.deinit(alloc);
            return err;
        };
    }

    return runtime;
}

fn loadConfigFromPath(alloc: Allocator, path: []const u8) !std.ArrayList(McpServerConfig) {
    var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{}) catch |err| {
        if (err == error.FileNotFound) return .empty;
        logConfigFailure("open", path, err);
        return err;
    };
    defer file.close(io_mod.getIo());

    const json_text = io_mod.readFileToEnd(alloc, &file, 1024 * 1024) catch |err| {
        logConfigFailure("read", path, err);
        return err;
    };
    defer mem_utils.free(alloc, json_text);

    return project_config.parseProfileJson(alloc, json_text) catch |err| {
        logConfigFailure("load", path, err);
        return err;
    };
}

fn addProfileServerToPath(
    alloc: Allocator,
    path: []const u8,
    intent: command_provider_contract.AddIntent,
) !?project_config.ProfileDiagnostic {
    const next = switch (intent) {
        .local => |local| try configFromCommandParts(alloc, local.name, local.command, local.args, local.env),
        .http => |http| blk: {
            const owned_name = try mem_utils.dupe(alloc, http.name);
            errdefer mem_utils.free(alloc, owned_name);
            const owned_url = try mem_utils.dupe(alloc, http.url);
            break :blk McpServerConfig{
                .name = owned_name,
                .transport = .http,
                .url = owned_url,
                .allow_stored_credentials = true,
            };
        },
    };
    return addOrReplaceServer(alloc, path, next);
}

fn addOrReplaceServer(
    alloc: Allocator,
    path: []const u8,
    next_value: McpServerConfig,
) !?project_config.ProfileDiagnostic {
    var next = next_value;
    var moved = false;
    errdefer if (!moved) next.deinit(alloc);

    var lock = try acquireProfileMutationLock(path);
    defer lock.release();
    var document = try loadProfileDocumentFromPath(alloc, path);
    defer document.deinit(alloc);
    if (!document.mutation_allowed) return error.McpConfigAmbiguousServerKey;
    const configs = &document.configs;
    const warning = document.diagnostic;

    for (configs.items) |*existing| {
        if (!std.mem.eql(u8, existing.name, next.name)) continue;
        existing.deinit(alloc);
        existing.* = next;
        moved = true;
        try saveConfigsToPath(alloc, path, configs.items);
        return warning;
    }

    try configs.append(alloc, next);
    moved = true;
    try saveConfigsToPath(alloc, path, configs.items);
    return warning;
}

const ProfileRemoveFromPathResult = struct {
    removed: bool,
    warning: ?project_config.ProfileDiagnostic = null,
};

fn removeProfileServerFromPath(
    alloc: Allocator,
    path: []const u8,
    name: []const u8,
) !ProfileRemoveFromPathResult {
    var lock = try acquireProfileMutationLock(path);
    defer lock.release();
    var document = try loadProfileDocumentFromPath(alloc, path);
    defer document.deinit(alloc);
    if (!document.mutation_allowed) return error.McpConfigAmbiguousServerKey;
    const configs = &document.configs;
    const warning = document.diagnostic;

    for (configs.items, 0..) |config, i| {
        if (!std.mem.eql(u8, config.name, name)) continue;
        var removed = configs.orderedRemove(i);
        removed.deinit(alloc);
        try saveConfigsToPath(alloc, path, configs.items);
        return .{ .removed = true, .warning = warning };
    }

    return .{ .removed = false, .warning = warning };
}

fn loadProfileDocumentFromPath(
    alloc: Allocator,
    path: []const u8,
) !project_config.ProfileParseResult {
    var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{}) catch |err| {
        if (err == error.FileNotFound) return .{};
        return err;
    };
    defer file.close(io_mod.getIo());
    const json_text = try io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
    defer mem_utils.free(alloc, json_text);
    return project_config.parseProfileDocument(alloc, json_text);
}

fn acquireProfileMutationLock(path: []const u8) !io_mod.TimedAdvisoryLock {
    const parent = std.fs.path.dirname(path) orelse return error.McpConfigPathInvalid;
    const grandparent = std.fs.path.dirname(parent) orelse return error.McpConfigPathInvalid;
    var enclosing = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), grandparent, .{ .iterate = true }),
    };
    defer enclosing.close();
    var dir = try io_mod.openOrCreateVerifiedPrivateDir(&enclosing, std.fs.path.basename(parent));
    defer dir.close();
    return io_mod.acquireTimedAdvisoryLock(&dir, "mcp.lock", profile_lock_deadline_ms);
}

fn saveConfigsToPath(alloc: Allocator, path: []const u8, configs: []const McpServerConfig) !void {
    const json = try renderConfigJson(alloc, configs);
    defer mem_utils.free(alloc, json);

    const parent = std.fs.path.dirname(path) orelse return error.McpConfigPathInvalid;
    const grandparent = std.fs.path.dirname(parent) orelse return error.McpConfigPathInvalid;

    var enclosing = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), grandparent, .{ .iterate = true }),
    };
    defer enclosing.close();
    var dir = try io_mod.openOrCreateVerifiedPrivateDir(&enclosing, std.fs.path.basename(parent));
    defer dir.close();
    try io_mod.durableReplaceVerified(alloc, &dir, std.fs.path.basename(path), json);
}

fn freeConfigs(alloc: Allocator, configs: *std.ArrayList(McpServerConfig)) void {
    for (configs.items) |config| {
        var mutable = config;
        mutable.deinit(alloc);
    }
    configs.deinit(alloc);
}

noinline fn logConfigFailure(action: []const u8, path: []const u8, err: anyerror) void {
    telemetry.log(
        .err,
        "mcp",
        .{},
        "failed to {s} config {s}: {s}",
        .{ action, path, @errorName(err) },
    );
}

fn configFromCommandParts(
    alloc: Allocator,
    name: []const u8,
    command: []const u8,
    command_args: []const []const u8,
    command_env: []const command_provider_contract.EnvEntry,
) !McpServerConfig {
    try command_provider_contract.checkEnvironment(command_env);
    const args: [][]u8 = if (command_args.len > 0) try alloc.alloc([]u8, command_args.len) else &.{};
    errdefer if (args.len > 0) mem_utils.free(alloc, args);

    var parsed: usize = 0;
    errdefer {
        var i: usize = 0;
        while (i < parsed) : (i += 1) mem_utils.free(alloc, args[i]);
    }

    for (command_args, 0..) |arg, i| {
        args[i] = try mem_utils.dupe(alloc, arg);
        parsed += 1;
    }

    const env: []mcp_contract.McpEnvVar = if (command_env.len > 0) try alloc.alloc(mcp_contract.McpEnvVar, command_env.len) else &.{};
    var copied: usize = 0;
    errdefer {
        for (env[0..copied]) |entry| {
            mem_utils.free(alloc, entry.key);
            mem_utils.free(alloc, entry.value);
        }
        if (env.len > 0) mem_utils.free(alloc, env);
    }
    for (command_env, env) |entry, *slot| {
        const key = try mem_utils.dupe(alloc, entry.key);
        errdefer mem_utils.free(alloc, key);
        slot.* = .{ .key = key, .value = try mem_utils.dupe(alloc, entry.value) };
        copied += 1;
    }

    const owned_command = try mem_utils.dupe(alloc, command);
    errdefer mem_utils.free(alloc, owned_command);

    return .{
        .name = try mem_utils.dupe(alloc, name),
        .source = .profile,
        .scope = .profile,
        .command = owned_command,
        .args = args,
        .env = env,
        .enabled = true,
    };
}

fn renderConfigJson(alloc: Allocator, configs: []const McpServerConfig) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);

    try out.writer.writeAll("{\"mcp\":{");
    for (configs, 0..) |config, i| {
        if (i > 0) try out.writer.writeByte(',');
        try std.json.Stringify.value(config.name, .{}, &out.writer);
        try out.writer.writeAll(":{");

        switch (config.transport) {
            .stdio => {
                try out.writer.writeAll("\"type\":\"local\",\"command\":[");
                try std.json.Stringify.value(try config.stdioCommand(), .{}, &out.writer);
                for (config.args) |arg| {
                    try out.writer.writeByte(',');
                    try std.json.Stringify.value(arg, .{}, &out.writer);
                }
                try out.writer.writeByte(']');
            },
            .sse => {
                try out.writer.writeAll("\"type\":\"sse\",\"url\":");
                try std.json.Stringify.value(try config.remoteUrl(), .{}, &out.writer);
            },
            .http => {
                try out.writer.writeAll("\"type\":\"http\",\"url\":");
                try std.json.Stringify.value(try config.remoteUrl(), .{}, &out.writer);
            },
        }

        try out.writer.print(",\"enabled\":{s}", .{if (config.enabled) "true" else "false"});
        if (config.required) try out.writer.writeAll(",\"required\":true");
        try out.writer.print(
            ",\"startup_timeout_ms\":{d},\"operation_timeout_ms\":{d}",
            .{ config.startup_timeout_ms, config.operation_timeout_ms },
        );
        if (config.transport == .stdio) {
            try out.writer.print(",\"restart_limit\":{d}", .{config.restart_limit});
        }
        if (config.headers.len > 0) {
            try out.writer.writeAll(",\"headers\":{");
            for (config.headers, 0..) |header, header_i| {
                if (header_i > 0) try out.writer.writeByte(',');
                try std.json.Stringify.value(header.name, .{}, &out.writer);
                try out.writer.writeByte(':');
                try std.json.Stringify.value(header.value, .{}, &out.writer);
            }
            try out.writer.writeByte('}');
        }
        if (config.header_env.len > 0) {
            try out.writer.writeAll(",\"header_env\":{");
            for (config.header_env, 0..) |ref, ref_i| {
                if (ref_i > 0) try out.writer.writeByte(',');
                try std.json.Stringify.value(ref.name, .{}, &out.writer);
                try out.writer.writeByte(':');
                try std.json.Stringify.value(ref.env, .{}, &out.writer);
            }
            try out.writer.writeByte('}');
        }
        if (config.bearer_token_env) |env_name| {
            try out.writer.writeAll(",\"bearer_token_env\":");
            try std.json.Stringify.value(env_name, .{}, &out.writer);
        }
        if (config.auth) |auth| {
            try out.writer.writeAll(",\"oauth\":{");
            var first_auth = true;
            if (auth.resource) |field| try writeOptionalJsonField(&out.writer, &first_auth, "resource", field);
            if (auth.issuer) |field| try writeOptionalJsonField(&out.writer, &first_auth, "issuer", field);
            if (auth.client_id) |field| try writeOptionalJsonField(&out.writer, &first_auth, "client_id", field);
            if (auth.client_secret_env) |field| try writeOptionalJsonField(&out.writer, &first_auth, "client_secret_env", field);
            if (auth.client_metadata_url) |field| try writeOptionalJsonField(&out.writer, &first_auth, "client_metadata_url", field);
            if (auth.scopes_configured or auth.scopes.len > 0) {
                if (!first_auth) try out.writer.writeByte(',');
                first_auth = false;
                try out.writer.writeAll("\"scopes\":[");
                for (auth.scopes, 0..) |scope, scope_i| {
                    if (scope_i > 0) try out.writer.writeByte(',');
                    try std.json.Stringify.value(scope, .{}, &out.writer);
                }
                try out.writer.writeByte(']');
            }
            if (auth.callback_port) |port| {
                if (!first_auth) try out.writer.writeByte(',');
                first_auth = false;
                try out.writer.print("\"callback_port\":{d}", .{port});
            }
            try out.writer.writeByte('}');
        }
        if (config.env.len > 0) {
            try out.writer.writeAll(",\"environment\":{");
            for (config.env, 0..) |entry, env_i| {
                if (env_i > 0) try out.writer.writeByte(',');
                try std.json.Stringify.value(entry.key, .{}, &out.writer);
                try out.writer.writeByte(':');
                try std.json.Stringify.value(entry.value, .{}, &out.writer);
            }
            try out.writer.writeByte('}');
        }
        try out.writer.writeByte('}');
    }
    try out.writer.writeAll("}}");
    return try out.toOwnedSlice();
}

fn writeOptionalJsonField(
    writer: *std.Io.Writer,
    first: *bool,
    key: []const u8,
    value: []const u8,
) !void {
    if (!first.*) try writer.writeByte(',');
    first.* = false;
    try std.json.Stringify.value(key, .{}, writer);
    try writer.writeByte(':');
    try std.json.Stringify.value(value, .{}, writer);
}

const TestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: ?[]const u8) !*TestHome {
        _ = try test_env.stableEmptyTestEnviron();

        const self = try alloc.create(TestHome);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        if (home) |value| {
            try self.map.put("HOME", value);
        }

        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestHome) void {
        test_env.restoreTestEnviron();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

const ListFixture = struct {
    text: []const u8,

    fn list(raw_ctx: *anyopaque, alloc: Allocator) !localized.LocalizedText {
        const self: *ListFixture = @ptrCast(@alignCast(raw_ctx));
        return ownedLiteral(alloc, self.text);
    }
};

fn request(home: ?[]const u8, fixture: *ListFixture) CommandRequest {
    return .{
        .home = home,
        .list_ctx = @ptrCast(fixture),
        .list_servers_and_tools = ListFixture.list,
    };
}

fn expectLine(result: CommandResult, expected: []const u8, reload: bool) !void {
    switch (result.display) {
        .line => |text| {
            const rendered = try text.render(std.testing.allocator, .en);
            defer std.testing.allocator.free(rendered);
            try std.testing.expectEqualStrings(expected, rendered);
        },
        .block => return error.TestExpectedEqual,
    }
    try std.testing.expectEqual(reload, result.reload);
}

test "built-in MCP provider retains catalog identity and leaves callback literals untouched" {
    const alloc = std.testing.allocator;
    var fixture = ListFixture{ .text = "Saved MCP server 'literal'." };
    const command = try alloc.dupe(u8, "trust approve docs");
    defer alloc.free(command);
    const trusted = try command_provider.handle(alloc, command, request("/tmp", &fixture));
    defer trusted.deinit(alloc);
    @memset(command, 'x');
    const title = switch (trusted.display) {
        .line => |value| value,
        .block => return error.TestExpectedEqual,
    };
    try std.testing.expect(title == .catalog);
    try std.testing.expectEqualStrings("trust_approve", title.catalog.id);
    const english = try title.render(alloc, .en);
    defer alloc.free(english);
    const japanese = try title.render(alloc, .ja);
    defer alloc.free(japanese);
    try std.testing.expect(std.mem.find(u8, english, "docs") != null);
    try std.testing.expect(std.mem.find(u8, japanese, "docs") != null);
    try std.testing.expect(!std.mem.eql(u8, english, japanese));

    const listed = try command_provider.handle(alloc, "list", request(null, &fixture));
    defer listed.deinit(alloc);
    const literal = switch (listed.display) {
        .block => |value| value,
        .line => return error.TestExpectedEqual,
    };
    const unchanged = try literal.render(alloc, .ja);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(fixture.text, unchanged);
}
test "saving MCP config replaces the file durably" {
    if (@import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "durable replacement fixture requires POSIX permissions");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const original = "{\"mcp\":{\"stale\":{\"command\":\"echo\"}}}";
    try test_env.writeTempFile(&tmp, "home/.reirin/mcp.json", original);
    const path = try tmpDirPath(alloc, tmp.dir, "home/.reirin/mcp.json");
    defer alloc.free(path);

    var reirin_dir = try tmp.dir.openDir(io_mod.getIo(), "home/.reirin", .{ .iterate = true });
    defer reirin_dir.close(io_mod.getIo());

    // Seed a group-readable mode so the 0600 assertion below cannot pass just
    // because the developer's umask already produced it.
    {
        var seed = try reirin_dir.openFile(io_mod.getIo(), "mcp.json", .{ .mode = .read_write });
        defer seed.close(io_mod.getIo());
        try seed.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o644));
    }

    // Hold the pre-save file open. A rename-over leaves this descriptor on the
    // old, unlinked inode; an in-place truncate would empty it instead, which
    // is the failure this save must not have.
    var held = try reirin_dir.openFile(io_mod.getIo(), "mcp.json", .{});
    defer held.close(io_mod.getIo());

    try saveConfigsToPath(alloc, path, &.{});

    const held_stat = try held.stat(io_mod.getIo());
    try std.testing.expectEqual(@as(u64, 0), held_stat.nlink);
    const held_bytes = try io_mod.readFileToEnd(alloc, &held, 4096);
    defer alloc.free(held_bytes);
    try std.testing.expectEqualStrings(original, held_bytes);

    const written = try test_env.readAbsoluteFile(alloc, path, 1024 * 1024);
    defer alloc.free(written);
    try std.testing.expect(std.mem.find(u8, written, "stale") == null);

    const stat = try reirin_dir.statFile(io_mod.getIo(), "mcp.json", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);

    var it = reirin_dir.iterate();
    var entries: usize = 0;
    while (try it.next(io_mod.getIo())) |entry| {
        entries += 1;
        try std.testing.expectEqualStrings("mcp.json", entry.name);
    }
    try std.testing.expectEqual(@as(usize, 1), entries);
}

fn tmpDirPath(alloc: Allocator, dir: std.Io.Dir, sub_path: []const u8) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, dir, sub_path);
}

test "MCP config diagnostic preserves the startup parser error" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_env.writeTempFile(&tmp, "home/.reirin/mcp.json", "{invalid json");
    const home_path = try tmpDirPath(alloc, tmp.dir, "home");
    defer alloc.free(home_path);

    const test_home = try TestHome.install(alloc, home_path);
    defer test_home.deinit();

    switch (try inspectProfileConfig(alloc)) {
        .clear, .warning => return error.TestUnexpectedResult,
        .failed => |err| try std.testing.expectEqual(error.McpConfigInvalidJson, err),
    }
    try std.testing.expectError(error.McpConfigInvalidJson, loadRuntime(alloc, "/", .{}));
}

test "MCP profile loading treats empty and relative HOME as no profile" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    const workspace_root = try tmpDirPath(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    for ([_]struct { home: []const u8, mutation: anyerror }{
        .{ .home = "", .mutation = error.HomeNotSet },
        .{ .home = "relative/dir", .mutation = error.InvalidHome },
    }) |case| {
        const environment = try TestHome.install(alloc, case.home);
        defer environment.deinit();
        try std.testing.expect(try inspectProfileConfig(alloc) == .clear);
        try std.testing.expect(try loadRuntime(alloc, workspace_root, .{}) == null);
        var inspection = try inspectLocalConfig(alloc, workspace_root);
        defer inspection.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), inspection.snapshot.servers.len);
        const authority = try previewNativeWorkspaceAuthority(alloc, workspace_root);
        defer mcp_contract.freeOwnedStrings(alloc, authority);
        try std.testing.expectError(case.mutation, addProfileServer(alloc, .{ .http = .{ .name = "remote", .url = "https://example.test/mcp" } }));
        try std.testing.expectError(case.mutation, removeProfileServer(alloc, "remote"));
        var fixture = ListFixture{ .text = "listing" };
        const result = try handleCommand(alloc, "path", request(case.home, &fixture));
        defer result.deinit(alloc);
        try expectLine(result, "HOME is not available.", false);
    }
}

test "workspace MCP loading expands command args environment and HTTP headers for approved servers" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_env.writeTempFile(&tmp, "workspace/.mcp.json",
        \\{"mcpServers":{"local":{"command":"${MCP_COMMAND}","args":["--token=${MCP_TOKEN}","${MCP_OPTIONAL:-fallback}"],"env":{"TOKEN":"${MCP_TOKEN}"}},"remote":{"type":"http","url":"https://example.test/mcp","headers":{"X-MCP-Token":"Bearer ${MCP_TOKEN}"}}}}
    );
    const workspace_root = try tmpDirPath(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    const environment = try TestHome.install(alloc, null);
    defer environment.deinit();
    try environment.map.put("MCP_COMMAND", "node");
    try environment.map.put("MCP_TOKEN", "secret-value");
    var approved_names = [_][]u8{ @constCast("local"), @constCast("remote") };

    var result = try workspace_config.load(
        alloc,
        workspace_root,
        .workspace,
        .{ .approved = &approved_names },
    );
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), result.configs.items.len);
    try std.testing.expectEqual(@as(usize, 0), result.diagnostics.items.len);
    const local = result.configs.items[0];
    try std.testing.expectEqualStrings("node", local.command.?);
    try std.testing.expectEqualStrings("--token=secret-value", local.args[0]);
    try std.testing.expectEqualStrings("fallback", local.args[1]);
    try std.testing.expectEqualStrings("secret-value", local.env[0].value);
    const remote = result.configs.items[1];
    try std.testing.expectEqualStrings("Bearer secret-value", remote.headers[0].value);
}

test "workspace MCP missing environment variable is actionable and secret free" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_env.writeTempFile(&tmp, "workspace/.mcp.json",
        \\{"mcpServers":{"secure":{"type":"http","url":"https://example.test/mcp","headers":{"X-MCP-Token":"secret-prefix-${MCP_REQUIRED_TOKEN}"}}}}
    );
    const workspace_root = try tmpDirPath(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const settings = try std.fmt.allocPrint(
        alloc,
        "{{\"workspaces\":{{\"{s}\":{{\"enableAllProjectMcpServers\":true}}}}}}",
        .{workspace_root},
    );
    defer alloc.free(settings);
    try test_env.writeTempFile(&tmp, "home/.reirin/settings.json", settings);
    const home_path = try tmpDirPath(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const environment = try TestHome.install(alloc, home_path);
    defer environment.deinit();

    const runtime = try loadRuntime(alloc, workspace_root, .{}) orelse
        return error.TestUnexpectedResult;
    defer {
        runtime.deinit();
        alloc.destroy(runtime);
    }
    const listing = try runtime.listServersAndToolsLocalized(alloc, .en);
    defer alloc.free(listing);

    try std.testing.expect(std.mem.find(u8, listing, ".mcp.json") != null);
    try std.testing.expect(std.mem.find(u8, listing, "secure") != null);
    try std.testing.expect(std.mem.find(u8, listing, "MCP_REQUIRED_TOKEN") != null);
    try std.testing.expect(std.mem.find(u8, listing, "http_header") != null);
    try std.testing.expect(std.mem.find(u8, listing, "secret-prefix") == null);

    var inspection = try inspectLocalConfig(alloc, workspace_root);
    defer inspection.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), inspection.snapshot.configuration_issues.len);
    const issue = inspection.snapshot.configuration_issues[0];
    try std.testing.expect(issue.workspace_diagnostic != null);
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        const display = try issue.displayMessage(alloc, locale);
        defer alloc.free(display);
        try std.testing.expect(std.mem.find(u8, display, "secret-prefix") == null);
    }
}

test "built-in MCP runtime config transfer cleans its unvisited suffix on append failure" {
    const alloc = std.testing.allocator;
    var configs = try project_config.parseProfileJson(alloc,
        \\{"mcp":{"first":{"type":"local","command":["node"],"enabled":false},"second":{"type":"local","command":["node"],"environment":{"TOKEN":"value"},"enabled":false}}}
    );
    defer freeConfigs(alloc, &configs);

    var failing = std.testing.FailingAllocator.init(
        alloc,
        // Index 0 creates the runtime and 1 copies the workspace root.
        .{ .fail_index = 2 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        runtimeFromConfigs(failing.allocator(), "/", &configs, .{}),
    );
    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqualStrings("second", configs.items[0].name);
}

test "built-in MCP runtime reserves active registry names" {
    try test_tier.requireSlow();
    if (comptime @import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi)
        return test_tier.skip(.platform_unsupported, "MCP registry fixture requires a POSIX shell");
    var shell = std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/bin/sh", .{}) catch |err| switch (err) {
        error.FileNotFound => return test_tier.skip(.missing_tool, "MCP registry fixture requires /bin/sh"),
        else => return err,
    };
    shell.close(io_mod.getIo());
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const shell_server =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"server/discover"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":0,"error":{"code":-32601,"message":"Method not found"}}'
        \\      ;;
        \\    *'"method":"initialize"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":0,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"shell","version":"0"}}}'
        \\      ;;
        \\    *'"method":"notifications/initialized"'*)
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"tools":[{"name":"tool","description":"Collision fixture","inputSchema":{"type":"object","properties":{}}}]}}'
        \\      ;;
        \\    *)
        \\      exit 3
        \\      ;;
        \\  esac
        \\done
    ;
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    const home_path = try tmpDirPath(alloc, tmp.dir, "home");
    defer alloc.free(home_path);
    const config_path = try profile_paths.mcpConfigPath(alloc, home_path);
    defer alloc.free(config_path);

    const args = [_][]const u8{ "-c", shell_server };
    const configs = [_]McpServerConfig{.{
        .name = "select",
        .command = "/bin/sh",
        .args = args[0..],
    }};
    try saveConfigsToPath(alloc, config_path, configs[0..]);

    const home = try TestHome.install(alloc, home_path);
    defer home.deinit();

    const runtime = try loadRuntime(alloc, "/", .{}) orelse return error.TestUnexpectedResult;
    defer {
        runtime.deinit();
        alloc.destroy(runtime);
    }
    var collision_tool = builtin_tools.mcp_features;
    collision_tool.name = "mcp_select_tool";
    runtime.connectAll(.{ .tools = &.{collision_tool} });

    try std.testing.expectEqual(@as(usize, 1), runtime.servers.items.len);
    try std.testing.expectEqual(mcp_runtime.ServerState.ready, runtime.servers.items[0].state.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), runtime.servers.items[0].tool_catalog.tools.items.len);
    try std.testing.expectEqualStrings("mcp_select_tool_2", runtime.servers.items[0].tool_catalog.tools.items[0].prefixed_name);
}

test "MCP command add saves a local server's environment and rejects it like the config loader" {
    const alloc = std.testing.allocator;
    var fixture = ListFixture{ .text = "" };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const config_path = try profile_paths.mcpConfigPath(alloc, home);
    defer alloc.free(config_path);

    // Invalid names and values fail before anything is written, with the loader's error.
    for ([_][]const command_provider_contract.EnvEntry{
        &.{.{ .key = "BAD-NAME", .value = "x" }},
        &.{.{ .key = "TOKEN", .value = "a\x00b" }},
    }) |env| {
        var with_env = request(home, &fixture);
        with_env.add_env = env;
        var rejected = try handleCommand(alloc, "add fs node server.js", with_env);
        defer rejected.deinit(alloc);
        try expectLine(rejected, "Failed to save MCP server config: McpConfigInvalidEnvironment.", false);
    }
    var remote_env = request(home, &fixture);
    remote_env.add_env = &.{.{ .key = "TOKEN", .value = "x" }};
    var remote = try handleCommand(alloc, "add --transport http docs https://mcp.example.test/mcp", remote_env);
    defer remote.deinit(alloc);
    try expectLine(remote, "Failed to save MCP server config: McpConfigInvalidEnvironment.", false);
    var untouched = try loadConfigFromPath(alloc, config_path);
    defer freeConfigs(alloc, &untouched);
    try std.testing.expectEqual(@as(usize, 0), untouched.items.len);

    var with_env = request(home, &fixture);
    with_env.add_env = &.{ .{ .key = "API_TOKEN", .value = "value with spaces" }, .{ .key = "DEBUG", .value = "" } };
    var saved = try handleCommand(alloc, "add fs node server.js", with_env);
    defer saved.deinit(alloc);
    try expectLine(saved, "Saved MCP server 'fs'.", true);
    var configs = try loadConfigFromPath(alloc, config_path);
    defer freeConfigs(alloc, &configs);
    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    const env = configs.items[0].env;
    try std.testing.expectEqual(@as(usize, 2), env.len);
    try std.testing.expectEqualStrings("API_TOKEN", env[0].key);
    try std.testing.expectEqualStrings("value with spaces", env[0].value);
    try std.testing.expectEqualStrings("DEBUG", env[1].key);
    try std.testing.expectEqualStrings("", env[1].value);
}

test "MCP command add replace and remove maintain the private profile config and request reload" {
    const alloc = std.testing.allocator;
    var fixture = ListFixture{ .text = "" };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const config_path = try profile_paths.mcpConfigPath(alloc, home);
    defer alloc.free(config_path);

    for ([_][]const u8{
        "add --transport http prisma",
        "add --transport sse prisma https://mcp.prisma.io/mcp",
        "add --transport http prisma https://mcp.prisma.io/mcp extra",
    }) |command| {
        var result = try handleCommand(alloc, command, request(home, &fixture));
        defer result.deinit(alloc);
        try expectLine(
            result,
            "usage: /mcp add <name> <command> [args...] or /mcp add --transport http <name> <url>",
            false,
        );
    }
    var invalid_name = try handleCommand(alloc, "add bad/name node", request(home, &fixture));
    defer invalid_name.deinit(alloc);
    try expectLine(invalid_name, "Failed to save MCP server config: McpInvalidServerName.", false);
    var untouched = try loadConfigFromPath(alloc, config_path);
    defer freeConfigs(alloc, &untouched);
    try std.testing.expectEqual(@as(usize, 0), untouched.items.len);

    var local = try handleCommand(alloc, "add fs node server.js", request(home, &fixture));
    defer local.deinit(alloc);
    try expectLine(local, "Saved MCP server 'fs'.", true);
    if (comptime @import("builtin").os.tag != .windows) {
        const dir_stat = try tmp.dir.statFile(io_mod.getIo(), "home/.reirin", .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(u32, 0o700), dir_stat.permissions.toMode() & 0o777);
        const file_stat = try tmp.dir.statFile(io_mod.getIo(), "home/.reirin/mcp.json", .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(u32, 0o600), file_stat.permissions.toMode() & 0o777);
    }

    var remote = try handleCommand(
        alloc,
        "add --transport http prisma https://mcp.prisma.io/mcp",
        request(home, &fixture),
    );
    defer remote.deinit(alloc);
    try expectLine(remote, "Saved MCP server 'prisma'.", true);

    var replacement = try handleCommand(alloc, "add fs node other.js", request(home, &fixture));
    defer replacement.deinit(alloc);
    try expectLine(replacement, "Saved MCP server 'fs'.", true);

    var configs = try loadConfigFromPath(alloc, config_path);
    defer freeConfigs(alloc, &configs);
    try std.testing.expectEqual(@as(usize, 2), configs.items.len);
    try std.testing.expectEqualStrings("fs", configs.items[0].name);
    try std.testing.expectEqual(McpTransport.stdio, configs.items[0].transport);
    try std.testing.expectEqualStrings("node", try configs.items[0].stdioCommand());
    try std.testing.expectEqualStrings("other.js", configs.items[0].args[0]);
    try std.testing.expectEqualStrings("prisma", configs.items[1].name);
    try std.testing.expectEqual(McpTransport.http, configs.items[1].transport);
    try std.testing.expectEqualStrings("https://mcp.prisma.io/mcp", try configs.items[1].remoteUrl());

    var removed = try handleCommand(alloc, "remove fs", request(home, &fixture));
    defer removed.deinit(alloc);
    try expectLine(removed, "Removed MCP server 'fs'.", true);
    var missing = try handleCommand(alloc, "remove fs", request(home, &fixture));
    defer missing.deinit(alloc);
    try expectLine(missing, "MCP server 'fs' not found.", false);

    // Removal does not apply the add-time name rules, so an odd stored name stays removable.
    var odd = try project_config.parseProfileJson(alloc,
        \\{"mcp":{"odd/name":{"type":"local","command":["node"]}}}
    );
    defer freeConfigs(alloc, &odd);
    try saveConfigsToPath(alloc, config_path, odd.items);
    var odd_removed = try handleCommand(alloc, "remove odd/name", request(home, &fixture));
    defer odd_removed.deinit(alloc);
    try expectLine(odd_removed, "Removed MCP server 'odd/name'.", true);
    var remaining = try loadConfigFromPath(alloc, config_path);
    defer freeConfigs(alloc, &remaining);
    try std.testing.expectEqual(@as(usize, 0), remaining.items.len);
}

test "MCP config mutations refuse a symlinked profile file without writing through it" {
    if (@import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "symlink fixture requires POSIX");
    const alloc = std.testing.allocator;
    var fixture = ListFixture{ .text = "" };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const external = "{\"mcp\":{\"fs\":{\"command\":\"node\"}}}";
    try test_env.writeTempFile(&tmp, "home/external.json", external);
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    const external_path = try tmpDirPath(alloc, tmp.dir, "home/external.json");
    defer alloc.free(external_path);
    try tmp.dir.symLink(io_mod.getIo(), external_path, "home/.reirin/mcp.json", .{ .is_directory = false });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    // The server loads through the symlink, so this is a real entry whose
    // removal cannot be persisted. It must not be reported as missing.
    var removal = try handleCommand(alloc, "remove fs", request(home, &fixture));
    defer removal.deinit(alloc);
    try expectLine(removal, "Failed to remove MCP server 'fs': DurablePathUnsafe.", false);
    var addition = try handleCommand(alloc, "add other node server.js", request(home, &fixture));
    defer addition.deinit(alloc);
    try expectLine(addition, "Failed to save MCP server config: DurablePathUnsafe.", false);

    const untouched = try test_env.readAbsoluteFile(alloc, external_path, 1024 * 1024);
    defer alloc.free(untouched);
    try std.testing.expectEqualStrings(external, untouched);
}

test "MCP auth requires explicit browser confirmation and logout stays non-secret" {
    const Fixture = struct {
        validation_calls: usize = 0,
        auth_calls: usize = 0,
        logout_calls: usize = 0,
        logout_busy: bool = false,
        logout_repaired_entries: usize = 0,

        fn list(_: *anyopaque, alloc: Allocator) !localized.LocalizedText {
            return ownedLiteral(alloc, "");
        }

        fn authenticate(
            raw: *anyopaque,
            name: []const u8,
        ) !command_provider_contract.AuthenticationStart {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.auth_calls += 1;
            if (std.mem.eql(u8, name, "busy")) return .busy;
            try std.testing.expectEqualStrings("remote", name);
            return .started;
        }

        fn validate(raw: *anyopaque, name: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.validation_calls += 1;
            if (std.mem.eql(u8, name, "local")) {
                return error.McpAuthenticationNotRemote;
            }
            if (!std.mem.eql(u8, name, "busy")) {
                try std.testing.expectEqualStrings("remote", name);
            }
        }

        fn logout(
            raw: *anyopaque,
            name: []const u8,
        ) !command_provider_contract.LogoutResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings("remote", name);
            self.logout_calls += 1;
            if (self.logout_busy) return .{ .busy = true };
            return .{
                .removed = true,
                .repaired_entries = self.logout_repaired_entries,
            };
        }
    };
    const alloc = std.testing.allocator;
    var fixture = Fixture{};
    const command_request = CommandRequest{
        .home = "/tmp",
        .list_ctx = @ptrCast(&fixture),
        .list_servers_and_tools = Fixture.list,
        .auth_ctx = @ptrCast(&fixture),
        .validate_authentication_server = Fixture.validate,
        .authenticate_server = Fixture.authenticate,
        .logout_server = Fixture.logout,
    };

    var prompt = try handleCommand(alloc, "auth remote", command_request);
    defer prompt.deinit(alloc);
    try expectLine(
        prompt,
        "Run /mcp auth remote --open to confirm opening your browser.",
        false,
    );
    try std.testing.expectEqual(@as(usize, 1), fixture.validation_calls);
    try std.testing.expectEqual(@as(usize, 0), fixture.auth_calls);

    var started = try handleCommand(
        alloc,
        "auth remote --open",
        command_request,
    );
    defer started.deinit(alloc);
    try expectLine(
        started,
        "Waiting for MCP authentication for 'remote'. You can continue using reirin while the browser flow completes.",
        false,
    );
    try std.testing.expectEqual(@as(usize, 2), fixture.validation_calls);
    try std.testing.expectEqual(@as(usize, 1), fixture.auth_calls);

    var busy = try handleCommand(
        alloc,
        "auth busy --open",
        command_request,
    );
    defer busy.deinit(alloc);
    try expectLine(
        busy,
        "MCP authentication for 'busy' is already in progress or MCP configuration is reloading.",
        false,
    );
    try std.testing.expectEqual(@as(usize, 3), fixture.validation_calls);
    try std.testing.expectEqual(@as(usize, 2), fixture.auth_calls);

    var local = try handleCommand(alloc, "auth local", command_request);
    defer local.deinit(alloc);
    try expectLine(
        local,
        "MCP authentication for 'local' failed: McpAuthenticationNotRemote.",
        false,
    );
    try std.testing.expectEqual(@as(usize, 4), fixture.validation_calls);
    try std.testing.expectEqual(@as(usize, 2), fixture.auth_calls);

    fixture.logout_busy = true;
    var logout_busy = try handleCommand(alloc, "logout remote", command_request);
    defer logout_busy.deinit(alloc);
    try expectLine(
        logout_busy,
        "MCP authentication for 'remote' is still in progress. Wait for it to finish before logging out.",
        false,
    );
    fixture.logout_busy = false;

    var logged_out = try handleCommand(alloc, "logout remote", command_request);
    defer logged_out.deinit(alloc);
    try expectLine(logged_out, "Logged out of MCP server 'remote'.", false);
    try std.testing.expectEqual(@as(usize, 2), fixture.logout_calls);

    fixture.logout_repaired_entries = 2;
    var repaired = try handleCommand(alloc, "logout remote", command_request);
    defer repaired.deinit(alloc);
    try expectLine(
        repaired,
        "Logged out of MCP server 'remote'. Removed 2 unreadable MCP credential entries.",
        false,
    );
}

test "profile config parses local command shapes environment and enabled flag" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        json: []const u8,
        command: []const u8,
        args: []const []const u8,
        env_value: ?[]const u8 = null,
        enabled: bool = true,
    }{
        .{
            .json =
            \\{"mcp":{"everything":{"type":"local","command":["npx","-y","@modelcontextprotocol/server-everything"],"enabled":false,"environment":{"TOKEN":"abc"}}}}
            ,
            .command = "npx",
            .args = &.{ "-y", "@modelcontextprotocol/server-everything" },
            .env_value = "abc",
            .enabled = false,
        },
        .{
            .json =
            \\{"mcp":{"stdio_server":{"type":"stdio","command":["node","server.js"]}}}
            ,
            .command = "node",
            .args = &.{"server.js"},
        },
        .{
            .json =
            \\{"mcp":{"string_command":{"type":"local","command":"node","args":["server.js","--flag"]}}}
            ,
            .command = "node",
            .args = &.{ "server.js", "--flag" },
        },
        .{
            .json =
            \\{"mcp":{"server":{"type":"local","command":["node"],"env":{"TOKEN":"alias"}}}}
            ,
            .command = "node",
            .args = &.{},
            .env_value = "alias",
        },
        .{
            .json =
            \\{"mcp":{"server":{"type":"local","command":["node"],"environment":{"TOKEN":"primary"},"env":{"TOKEN":"alias"}}}}
            ,
            .command = "node",
            .args = &.{},
            .env_value = "primary",
        },
    };
    for (cases) |case| {
        var configs = try project_config.parseProfileJson(alloc, case.json);
        defer freeConfigs(alloc, &configs);
        try std.testing.expectEqual(@as(usize, 1), configs.items.len);
        const config = configs.items[0];
        try std.testing.expectEqual(McpTransport.stdio, config.transport);
        try std.testing.expectEqualStrings(case.command, try config.stdioCommand());
        try std.testing.expectEqual(case.args.len, config.args.len);
        for (case.args, config.args) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
        try std.testing.expectEqual(case.enabled, config.enabled);
        if (case.env_value) |value| {
            try std.testing.expectEqual(@as(usize, 1), config.env.len);
            try std.testing.expectEqualStrings("TOKEN", config.env[0].key);
            try std.testing.expectEqualStrings(value, config.env[0].value);
        } else {
            try std.testing.expectEqual(@as(usize, 0), config.env.len);
        }
    }
}

test "profile config parses remote transports headers timeouts and OAuth policy without secrets" {
    const alloc = std.testing.allocator;

    var sse = try project_config.parseProfileJson(alloc,
        \\{"mcp":{"remote":{"type":"sse","url":"https://mcp.example.com/rpc","enabled":true,"startup_timeout_ms":2500,"operation_timeout_ms":5000}}}
    );
    defer freeConfigs(alloc, &sse);
    try std.testing.expectEqual(@as(usize, 1), sse.items.len);
    try std.testing.expectEqual(McpTransport.sse, sse.items[0].transport);
    try std.testing.expectEqualStrings("https://mcp.example.com/rpc", try sse.items[0].remoteUrl());
    try std.testing.expect(sse.items[0].enabled);
    try std.testing.expectEqual(@as(u32, 2500), sse.items[0].startup_timeout_ms);
    try std.testing.expectEqual(@as(u32, 5000), sse.items[0].operation_timeout_ms);

    var http = try project_config.parseProfileJson(alloc,
        \\{"mcp":{"api":{"type":"http","url":"https://api.example.com/mcp","headers":{"X-Workspace":"one"},"startup_timeout_ms":2500,"operation_timeout_ms":5000}}}
    );
    defer freeConfigs(alloc, &http);
    try std.testing.expectEqual(@as(usize, 1), http.items.len);
    try std.testing.expectEqual(McpTransport.http, http.items[0].transport);
    try std.testing.expectEqualStrings("https://api.example.com/mcp", try http.items[0].remoteUrl());
    try std.testing.expectEqualStrings("X-Workspace", http.items[0].headers[0].name);
    try std.testing.expectEqualStrings("one", http.items[0].headers[0].value);
    try std.testing.expectEqual(@as(u32, 2500), http.items[0].startup_timeout_ms);
    try std.testing.expectEqual(@as(u32, 5000), http.items[0].operation_timeout_ms);

    var credentials = try project_config.parseProfileJson(alloc,
        \\{"mcp":{"api":{"type":"http","url":"https://api.example.com/mcp","header_env":{"X-Workspace":"MCP_WORKSPACE"},"bearer_token_env":"MCP_TOKEN","oauth":{"resource":"https://api.example.com/mcp","issuer":"https://login.example.com","client_id":"reirin-client","client_secret_env":"MCP_CLIENT_SECRET","client_metadata_url":"https://client.example/reirin.json","scopes":["tools.read","tools.call"]}}}}
    );
    defer freeConfigs(alloc, &credentials);
    try std.testing.expectEqual(@as(usize, 1), credentials.items.len);
    const config = credentials.items[0];
    try std.testing.expectEqual(@as(usize, 1), config.header_env.len);
    try std.testing.expectEqualStrings("X-Workspace", config.header_env[0].name);
    try std.testing.expectEqualStrings("MCP_WORKSPACE", config.header_env[0].env);
    try std.testing.expectEqualStrings("MCP_TOKEN", config.bearer_token_env.?);
    const auth = config.auth.?;
    try std.testing.expectEqualStrings("https://api.example.com/mcp", auth.resource.?);
    try std.testing.expectEqualStrings("https://login.example.com", auth.issuer.?);
    try std.testing.expectEqualStrings("reirin-client", auth.client_id.?);
    try std.testing.expectEqualStrings("MCP_CLIENT_SECRET", auth.client_secret_env.?);
    try std.testing.expectEqualStrings("https://client.example/reirin.json", auth.client_metadata_url.?);
    try std.testing.expectEqual(@as(usize, 2), auth.scopes.len);
    try std.testing.expectEqual(@as(?u16, null), auth.callback_port);

    var pinned = try project_config.parseProfileJson(alloc,
        \\{"mcp":{"slack":{"type":"http","url":"https://mcp.slack.com/mcp","oauth":{"client_id":"reirin-client","callback_port":3118}}}}
    );
    defer freeConfigs(alloc, &pinned);
    try std.testing.expectEqual(@as(usize, 1), pinned.items.len);
    try std.testing.expectEqualStrings("reirin-client", pinned.items[0].auth.?.client_id.?);
    try std.testing.expectEqual(@as(?u16, 3118), pinned.items[0].auth.?.callback_port);
}

test "profile config rejects invalid documents with a specific error" {
    const cases = [_]struct { json: []const u8, expected: anyerror }{
        .{
            .json =
            \\{not json
            ,
            .expected = error.McpConfigInvalidJson,
        },
        .{
            .json =
            \\{"mcp":{"server":{"command":["node"],"required":"yes"}}}
            ,
            .expected = error.McpConfigInvalidRequired,
        },
        .{
            .json =
            \\{"mcp":{"api":{"type":"http","url":"https://api.example.com/mcp","oauth":{"callback_port":null}}}}
            ,
            .expected = error.McpConfigInvalidOAuth,
        },
        .{
            .json =
            \\{"mcp":{"api":{"type":"http","url":"https://api.example.com/mcp","oauth":{"callback_port":0}}}}
            ,
            .expected = error.McpConfigInvalidOAuth,
        },
        .{
            .json =
            \\{"mcp":{"api":{"type":"http","url":"https://api.example.com/mcp","oauth":{"callback_port":65536}}}}
            ,
            .expected = error.McpConfigInvalidOAuth,
        },
        .{
            .json =
            \\{"mcp":{"api":{"type":"http","url":"https://api.example.com/mcp","oauth":{"callback_port":"3118"}}}}
            ,
            .expected = error.McpConfigInvalidOAuth,
        },
        .{
            .json =
            \\{"mcp":{"bad":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"http://127.0.0.1:4321/client.json"}}}}
            ,
            .expected = error.McpConfigInvalidOAuth,
        },
        .{
            .json =
            \\{"mcp":{"bad":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"https://client.example"}}}}
            ,
            .expected = error.McpConfigInvalidOAuth,
        },
        .{
            .json =
            \\{"mcp":{"bad":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"https://client.example/"}}}}
            ,
            .expected = error.McpConfigInvalidOAuth,
        },
        .{
            .json =
            \\{"mcp":{"loopback":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"http://127.0.0.1:4321/client.json"}},"pathless":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"https://client.example"}},"root":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"https://client.example/"}},"valid":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"https://client.example/reirin.json"}}}}
            ,
            .expected = error.McpConfigInvalidOAuth,
        },
        .{
            .json =
            \\{"mcp":{"unsafe":{"type":"http","url":"https://api.example.com/mcp","headers":{"Authorization":"Bearer secret-value"}}}}
            ,
            .expected = error.McpConfigInvalidHeaders,
        },
        .{
            .json =
            \\{"mcp":{"insecure":{"type":"http","url":"http://example.com/mcp"}}}
            ,
            .expected = error.McpConfigInvalidUrl,
        },
        .{
            .json =
            \\{"mcp":{"reserved":{"type":"http","url":"https://api.example.com/mcp","headers":{"Mcp-Method":"override"}}}}
            ,
            .expected = error.McpConfigInvalidHeaders,
        },
        .{
            .json =
            \\{"mcp":{"insecure":{"type":"http","url":"http://example.com/mcp"},"reserved":{"type":"http","url":"https://api.example.com/mcp","headers":{"Mcp-Method":"override"}},"valid":{"type":"http","url":"http://localhost:4321/mcp"}}}
            ,
            .expected = error.McpConfigInvalidUrl,
        },
        .{
            .json =
            \\{"mcp":{"broken":{"type":"sse"}}}
            ,
            .expected = error.McpConfigMissingUrl,
        },
        .{
            .json =
            \\{"mcp":{"server":{"type":"local","command":["node"],"environment":{"TOKEN":123}}}}
            ,
            .expected = error.McpConfigInvalidEnvironment,
        },
        .{
            .json =
            \\{"mcp":{"bad":{"type":"local","command":["node"],"startup_timeout_ms":0}}}
            ,
            .expected = error.McpConfigInvalidStartupTimeout,
        },
        .{
            .json =
            \\{"mcp":{"bad":{"type":"local","command":["node"],"operation_timeout_ms":"slow"}}}
            ,
            .expected = error.McpConfigInvalidOperationTimeout,
        },
        .{
            .json =
            \\{"mcp":{"bad":{"type":"local","command":["node"],"restart_limit":256}}}
            ,
            .expected = error.McpConfigInvalidRestartLimit,
        },
    };
    for (cases) |case| {
        try std.testing.expectError(
            case.expected,
            project_config.parseProfileJson(std.testing.allocator, case.json),
        );
    }
}

test "profile config roundtrips through save and reload preserving transports policy and timeouts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpDirPath(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "mcp.json" });
    defer alloc.free(path);

    var configs = try project_config.parseProfileJson(alloc,
        \\{"mcp":{"local":{"type":"local","command":["node","server.js"],"enabled":false},"optional":{"type":"stdio","command":["node"]},"bounded":{"type":"stdio","command":["node"],"required":true,"startup_timeout_ms":125,"operation_timeout_ms":250,"restart_limit":2},"events":{"type":"sse","url":"https://mcp.example.com","enabled":true},"api":{"type":"http","url":"https://api.example.com/mcp","headers":{"X-Workspace":"one"}}}}
    );
    defer freeConfigs(alloc, &configs);
    try std.testing.expectEqual(@as(usize, 5), configs.items.len);
    const optional = configs.items[1];
    try std.testing.expect(!optional.required);
    try std.testing.expectEqual(mcp_contract.ConfigSource.profile, optional.source);
    try std.testing.expectEqual(mcp_contract.ConfigScope.profile, optional.scope);
    try std.testing.expectEqual(mcp_contract.default_startup_timeout_ms, optional.startup_timeout_ms);
    try std.testing.expectEqual(mcp_contract.default_operation_timeout_ms, optional.operation_timeout_ms);
    try std.testing.expectEqual(mcp_contract.default_restart_limit, optional.restart_limit);

    try saveConfigsToPath(alloc, path, configs.items);
    const rendered = try test_env.readAbsoluteFile(alloc, path, 1024 * 1024);
    defer alloc.free(rendered);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "\"required\":true"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "\"type\":\"http\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "\"type\":\"sse\""));

    var reloaded = try loadConfigFromPath(alloc, path);
    defer freeConfigs(alloc, &reloaded);
    try std.testing.expectEqual(@as(usize, 5), reloaded.items.len);
    try std.testing.expectEqual(McpTransport.stdio, reloaded.items[0].transport);
    try std.testing.expectEqualStrings("node", try reloaded.items[0].stdioCommand());
    try std.testing.expect(!reloaded.items[0].enabled);
    try std.testing.expect(!reloaded.items[1].required);
    try std.testing.expect(reloaded.items[2].required);
    try std.testing.expectEqual(@as(u32, 125), reloaded.items[2].startup_timeout_ms);
    try std.testing.expectEqual(@as(u32, 250), reloaded.items[2].operation_timeout_ms);
    try std.testing.expectEqual(@as(u8, 2), reloaded.items[2].restart_limit);
    try std.testing.expectEqual(McpTransport.sse, reloaded.items[3].transport);
    try std.testing.expectEqualStrings("https://mcp.example.com", try reloaded.items[3].remoteUrl());
    try std.testing.expect(reloaded.items[3].enabled);
    try std.testing.expectEqual(McpTransport.http, reloaded.items[4].transport);
    try std.testing.expectEqualStrings("https://api.example.com/mcp", try reloaded.items[4].remoteUrl());
    try std.testing.expectEqualStrings("X-Workspace", reloaded.items[4].headers[0].name);
    try std.testing.expectEqualStrings("one", reloaded.items[4].headers[0].value);
}

test "profile mutation preserves canonical files with suspicious sibling maps" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const path = try profile_paths.mcpConfigPath(alloc, home);
    defer alloc.free(path);
    const original =
        "{\"mcp\":{\"canonical\":{\"command\":\"one\"}},\"MCP-Servers\":{\"shadow\":{\"command\":\"two\"}},\"metadata\":{\"owner\":\"team\"}}";
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "home/.reirin/mcp.json",
        .data = original,
    });

    try std.testing.expectError(
        error.McpConfigAmbiguousServerKey,
        addProfileServerToPath(
            alloc,
            path,
            try command_provider_contract.parseAddIntent(&.{ "new", "node" }),
        ),
    );

    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    const after = try io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
    defer alloc.free(after);
    try std.testing.expectEqualStrings(original, after);
}
