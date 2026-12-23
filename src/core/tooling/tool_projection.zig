const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const model_tool_schema = @import("model_tool_schema.zig");
const permissions = @import("../permissions/permissions.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_set_contract = @import("tool_set.zig");
const types = @import("../shared/types.zig");
const collections = @import("../shared/collections.zig");
const builtin_tools = @import("../../builtins/tools.zig");

const Allocator = std.mem.Allocator;

pub const Options = struct {
    permission_mode: types.PermissionMode = .auto,
    tool_call_mode: @import("../config/tool_call_mode.zig").Mode = .native,
    /// Negotiated ACP capability, never a persisted user setting.
    orchestration: bool = false,
    /// False for inherited child tool projections, irrespective of permissions.
    root_only: bool = true,
    permission_rules: types.PermissionRuleSet = .{},
    subagent_available: bool = false,
    /// True when a live interactive UI can display visuals or ask multiple-choice questions.
    interactive_ui: bool = true,
    /// True when at least one skill is installed for this session.
    skills_available: bool = true,
    /// True when at least one MCP server is configured for this session.
    mcp_available: bool = true,
    /// True only when a configured search_model routes to a hosted search tool.
    web_search_available: bool = false,
    /// True only when the reirin gateway is configured and its token is set.
    gateway_available: bool = false,
    session_search: bool = false,
    /// Opt-in gateway architecture/impact report tool.
    architecture: bool = false,
    /// Opt-in gateway isolated remote VM tool.
    shinu: bool = false,
    /// True when history/checkpoint already has retained tool output handles.
    /// Otherwise `read_tool_result` is advertised dynamically once a handle is created.
    retained_tool_results_available: bool = false,
    plan_available: bool = false,
    review_available: bool = false,
    /// Enabled by the profile flag only for root sessions; execution checks prerequisites.
    computer_use: bool = false,
    /// Effective profile setting: virtual desktops have no foreground focus.
    computer_virtual_desktop: bool = false,
    /// The active model's matching transport advertises native pixel actions.
    native_computer: bool = false,
};

const BuildKind = enum { full, read_only };

const TestInput = struct {};

fn testInputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    alloc.destroy(@as(*TestInput, @ptrCast(@alignCast(ptr))));
}

fn decodeTestInput(ctx: tool_dispatch.DispatchContext, _: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    const input = try ctx.allocator.create(TestInput);
    input.* = .{};
    return .{ .input = .{ .ptr = input, .deinit_fn = testInputDeinit } };
}

fn callTestTool(ctx: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return .{ .success = try mem_utils.dupe(ctx.allocator, "test tool result") };
}

fn testToolReadsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

fn testToolIsIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

const test_tool_seed = tool_dispatch.Tool{
    .name = "test_tool",
    .description = "Test registered tool.",
    .model_schema = .{
        .name = "test_tool",
        .description = "Test registered tool.",
    },
    .decode = decodeTestInput,
    .call = callTestTool,
    .reads_only_fn = testToolReadsOnly,
    .irreversible_fn = testToolIsIrreversible,
};

const test_read_file = blk: {
    var spec = test_tool_seed;
    spec.name = "read_file";
    spec.description = "Test file read. When to use: exercise registered read projection. When NOT to use: assert product-specific filesystem behavior.";
    spec.model_schema = .{
        .name = "read_file",
        .description = spec.description,
        .input_schema = .{
            .properties = &.{
                .{ .name = "path", .json_type = .string },
            },
            .required = &.{"path"},
        },
    };
    spec.executor_kind = .read_file;
    spec.activity_kind = .read;
    spec.requires_approval = false;
    spec.action_label = "Reading";
    spec.completed_action_label = "Read";
    spec.label_arg_kind = .path;
    spec.label_arg_default = "file";
    spec.permission_target_kind = .path_existing;
    break :blk spec;
};

const test_write_file = blk: {
    var spec = test_read_file;
    spec.name = "write_file";
    spec.description = "Test file write. When to use: exercise registered mutation projection. When NOT to use: assert product-specific filesystem behavior.";
    spec.model_schema = .{
        .name = "write_file",
        .description = spec.description,
        .input_schema = .{
            .properties = &.{
                .{ .name = "path", .json_type = .string },
                .{ .name = "content", .json_type = .string },
            },
            .required = &.{ "path", "content" },
        },
    };
    spec.executor_kind = .write_file;
    spec.activity_kind = .write;
    spec.requires_approval = true;
    spec.action_label = "Writing";
    spec.completed_action_label = "Wrote";
    spec.label_arg_kind = .path;
    spec.label_arg_default = "file";
    spec.permission_target_kind = .path_create_parent;
    break :blk spec;
};

const test_edit_file = blk: {
    var spec = test_read_file;
    spec.name = "edit_file";
    spec.description = "Test file editing. When to use: exercise registered edit projection. When NOT to use: assert product-specific filesystem behavior.";
    spec.model_schema = .{
        .name = "edit_file",
        .description = spec.description,
        .input_schema = .{
            .properties = &.{
                .{ .name = "path", .json_type = .string },
                .{ .name = "old_string", .json_type = .string },
                .{ .name = "new_string", .json_type = .string },
            },
            .required = &.{ "path", "old_string", "new_string" },
        },
    };
    spec.executor_kind = .edit_file;
    spec.activity_kind = .edit;
    spec.requires_approval = true;
    spec.action_label = "Editing";
    spec.completed_action_label = "Edited";
    spec.label_arg_kind = .path;
    spec.label_arg_default = "file";
    spec.permission_target_kind = .path_existing_parent;
    break :blk spec;
};

fn writeTestWebSearchProviderAdvertisement(
    _: Allocator,
    writer: *std.Io.Writer,
) tool_dispatch.ProviderAdvertisementError!void {
    try writer.writeAll("{\"type\":\"provider\",\"id\":\"gateway.perplexity_search\",\"name\":\"perplexity_search\",\"args\":{}}");
}

const test_web_fetch = blk: {
    var spec = test_read_file;
    spec.name = "web_fetch";
    spec.model_schema = .{
        .name = "web_fetch",
        .description = spec.description,
    };
    spec.executor_kind = .web_fetch;
    spec.label_arg_kind = .url;
    spec.label_arg_default = "url";
    spec.permission_target_kind = .none;
    break :blk spec;
};

const test_web_search_base = blk: {
    var spec = test_web_fetch;
    spec.name = "web_search";
    spec.description = "Test web search guidance.";
    spec.model_schema = .{
        .name = "web_search",
        .description = spec.description,
    };
    spec.executor_kind = .web_search;
    spec.label_arg_kind = .query;
    spec.label_arg_default = "web";
    break :blk spec;
};

const test_web_search = blk: {
    var spec = test_web_search_base;
    spec.write_provider_advertisement_fn = writeTestWebSearchProviderAdvertisement;
    spec.provider_executed = true;
    break :blk spec;
};

const test_shell = blk: {
    var spec = test_read_file;
    spec.name = "shell";
    spec.description = "Test shell. When to use: exercise registered shell projection. When NOT to use: assert product-specific shell behavior.";
    spec.model_schema = .{
        .name = "shell",
        .description = spec.description,
        .input_schema = .{
            .properties = &.{
                .{ .name = "action", .json_type = .string, .shape = &.{ .enum_values = &.{"run"} } },
                .{ .name = "command", .json_type = .string },
            },
            .required = &.{ "action", "command" },
            .additional_properties = false,
        },
    };
    spec.executor_kind = .terminal;
    spec.activity_kind = .command;
    spec.requires_approval = true;
    spec.action_label = "Running shell";
    spec.completed_action_label = "Ran shell";
    spec.label_arg_kind = .action;
    spec.label_arg_default = "session";
    spec.permission_target_kind = .none;
    break :blk spec;
};

/// Actual model-visible computer tools, after registration, mode and permission
/// filtering. Native computer routes normally also advertise `desktop`.
pub fn computerUseAvailable(advertised_names: []const []const u8) bool {
    return collections.containsString(advertised_names, "desktop") or
        collections.containsString(advertised_names, "computer");
}

test "computer use availability follows advertised desktop or native computer tools" {
    try std.testing.expect(!computerUseAvailable(&.{}));
    try std.testing.expect(!computerUseAvailable(&.{ "shell", "web_search", "computer_status" }));
    try std.testing.expect(computerUseAvailable(&.{ "shell", "desktop" }));
    try std.testing.expect(computerUseAvailable(&.{"computer"}));
}

/// Actual model-visible visual tool, after registration, mode and permission
/// filtering. Headless runs never advertise it.
pub fn visualAvailable(advertised_names: []const []const u8) bool {
    return collections.containsString(advertised_names, "visual");
}

test "visual availability follows the advertised visual tool" {
    try std.testing.expect(!visualAvailable(&.{}));
    try std.testing.expect(!visualAvailable(&.{ "shell", "web_search", "desktop" }));
    try std.testing.expect(visualAvailable(&.{ "shell", "visual" }));
}

/// Owns the selected registry names and any separate guidance required by
/// included provider-executed tools. The caller must deinitialize the result
/// with the allocator passed to the builder.
pub const EffectiveToolProjection = struct {
    /// Borrowed registry names selected for model advertisement. The slice
    /// storage is owned by this projection.
    advertised_names: []const []const u8,
    /// Exact borrowed built-in schemas selected for model advertisement. The
    /// slice storage is owned by this projection.
    advertised_functions: []const model_tool_schema.FunctionSchema,
    custom_guidance: []u8,

    pub fn deinit(self: *EffectiveToolProjection, alloc: Allocator) void {
        mem_utils.free(alloc, self.advertised_names);
        mem_utils.free(alloc, self.advertised_functions);
        mem_utils.free(alloc, self.custom_guidance);
        self.* = undefined;
    }
};

const test_all_tools = [_]tool_dispatch.Tool{
    test_read_file,
    test_write_file,
    test_edit_file,
    test_web_fetch,
    test_web_search,
    test_shell,
};

const test_order = [_][]const u8{
    "read_file",
    "edit_file",
    "write_file",
    "shell",
    "web_fetch",
    "web_search",
};

const test_read_only_names = [_][]const u8{"read_file"};

const test_tool_set = tool_set_contract.ToolSet{
    .registry = .{ .tools = test_all_tools[0..] },
    .order = test_order[0..],
    .read_only_tool_names = test_read_only_names[0..],
};

fn testToolSetForRegistry(tools: []const tool_dispatch.Tool) tool_set_contract.ToolSet {
    return .{
        .registry = .{ .tools = tools },
        .order = test_order[0..],
        .read_only_tool_names = test_read_only_names[0..],
    };
}

fn buildTestModelToolProjection(alloc: Allocator, options: Options) !EffectiveToolProjection {
    return buildModelToolProjectionForSet(alloc, test_tool_set, options);
}

fn buildTestModelToolProjectionForRegistry(alloc: Allocator, tools: []const tool_dispatch.Tool, options: Options) !EffectiveToolProjection {
    return buildModelToolProjectionForSet(alloc, testToolSetForRegistry(tools), options);
}

pub fn buildModelToolProjectionForSet(alloc: Allocator, tool_set: tool_set_contract.ToolSet, options: Options) !EffectiveToolProjection {
    return buildToolProjection(alloc, tool_set, .full, options);
}

pub fn buildReadOnlyModelToolProjectionForSet(alloc: Allocator, tool_set: tool_set_contract.ToolSet, options: Options) !EffectiveToolProjection {
    return buildToolProjection(alloc, tool_set, .read_only, options);
}

fn buildToolProjection(alloc: Allocator, tool_set: tool_set_contract.ToolSet, kind: BuildKind, options: Options) !EffectiveToolProjection {
    var advertised_names: std.ArrayList([]const u8) = .empty;
    errdefer advertised_names.deinit(alloc);
    var advertised_functions: std.ArrayList(model_tool_schema.FunctionSchema) = .empty;
    errdefer advertised_functions.deinit(alloc);
    var guidance_out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&guidance_out);

    var first_custom_guidance = true;

    for (tool_set.order) |tool_name| {
        const tool = tool_set.registry.lookup(tool_name) orelse continue;
        try appendBuiltinTool(alloc, &advertised_names, &advertised_functions, &guidance_out.writer, &first_custom_guidance, tool.*, kind, tool_set, options);
    }

    if (kind == .full) {
        for (tool_set.registry.tools) |tool| {
            if (isCanonicalToolName(tool_set, tool.name)) continue;
            try appendBuiltinTool(alloc, &advertised_names, &advertised_functions, &guidance_out.writer, &first_custom_guidance, tool, kind, tool_set, options);
        }
    }

    const custom_guidance = try guidance_out.toOwnedSlice();
    errdefer mem_utils.free(alloc, custom_guidance);
    const names = try advertised_names.toOwnedSlice(alloc);
    errdefer mem_utils.free(alloc, names);
    const functions = try advertised_functions.toOwnedSlice(alloc);
    return .{
        .advertised_names = names,
        .advertised_functions = functions,
        .custom_guidance = custom_guidance,
    };
}
fn appendBuiltinTool(
    alloc: Allocator,
    advertised_names: *std.ArrayList([]const u8),
    advertised_functions: *std.ArrayList(model_tool_schema.FunctionSchema),
    guidance_writer: *std.Io.Writer,
    first_custom_guidance: *bool,
    tool: tool_dispatch.Tool,
    kind: BuildKind,
    tool_set: tool_set_contract.ToolSet,
    options: Options,
) !void {
    if (!tool.model_visible) return;
    if (!includeBuiltinForKind(tool.name, kind, tool_set)) return;
    if (tool.executor_kind == .ask_model and options.tool_call_mode != .code) return;
    if (tool.executor_kind == .finish and !options.orchestration) return;
    if (tool.executor_kind == .review and (!options.gateway_available or !options.review_available or !options.root_only)) return;
    if (tool.executor_kind == .plan and (!options.plan_available or !options.gateway_available or !options.root_only)) return;
    if (std.mem.eql(u8, tool.name, "subagent") and !options.subagent_available) return;
    if ((std.mem.eql(u8, tool.name, "visual") or std.mem.eql(u8, tool.name, "ask_user_question")) and !options.interactive_ui) return;
    if (std.mem.eql(u8, tool.name, "skill") and !options.skills_available) return;
    if (std.mem.eql(u8, tool.name, "find_tool") and !options.skills_available and !options.mcp_available) return;
    if (std.mem.eql(u8, tool.name, "mcp_features") and !options.mcp_available) return;
    if (std.mem.eql(u8, tool.name, "read_tool_result") and !options.retained_tool_results_available) return;
    if (tool.executor_kind == .web_search and !options.web_search_available and !options.gateway_available) return;
    if (tool.executor_kind == .gateway and !options.gateway_available) return;
    if (std.mem.eql(u8, tool.name, "architecture") and !options.architecture) return;
    if (std.mem.eql(u8, tool.name, "shinu") and !options.shinu) return;
    if (std.mem.eql(u8, tool.name, "session_search") and !options.session_search) return;
    if (std.mem.eql(u8, tool.name, "desktop") and !options.computer_use) return;
    // look is request-route owned: visionPolicy selects the fallback mode,
    // then the provider projects its schema only for an available route.
    // Static advertisement here would expose it without vision_model.
    if (std.mem.eql(u8, tool.name, "look")) return;
    if (options.permission_mode != .full_access and tool.executor_kind != .finish) {
        if (tool.provider_executed and !providerExecutionIsAllowed(tool.name, options.permission_rules)) return;
        if (permissions.rulesDenyAllTargetsForTool(options.permission_rules, tool.name)) return;
    }
    try advertised_names.append(alloc, tool.name);
    if (!tool.provider_executed and tool.write_provider_advertisement_fn == null) {
        const schema = if (std.mem.eql(u8, tool.name, "desktop") and options.computer_virtual_desktop)
            (if (options.native_computer) builtin_tools.native_virtual_desktop_model_schema else builtin_tools.virtual_desktop_model_schema)
        else if (options.native_computer and std.mem.eql(u8, tool.name, "desktop"))
            builtin_tools.native_desktop_model_schema
        else if (std.mem.eql(u8, tool.name, "find_tool") and !options.mcp_available)
            builtin_tools.find_tool_no_mcp_model_schema
        else if (std.mem.eql(u8, tool.name, "find_tool") and !options.skills_available)
            builtin_tools.find_tool_mcp_only_model_schema
        else if (options.gateway_available)
            tool.gateway_model_schema orelse tool.model_schema
        else
            tool.model_schema;
        try advertised_functions.append(alloc, schema);
    }
    if (tool.write_provider_advertisement_fn != null) {
        if (first_custom_guidance.*) {
            first_custom_guidance.* = false;
        } else {
            try guidance_writer.writeAll("\n\n");
        }
        try guidance_writer.writeAll(tool.description);
    }
}

/// A provider-executed tool is never dispatched locally, so an unsettled `ask`
/// hides it exactly like a `deny`. The tool name doubles as the target pattern
/// because the provider owns the call and reirin never sees its arguments.
fn providerExecutionIsAllowed(tool_name: []const u8, rules: types.PermissionRuleSet) bool {
    const permission = permissions.permissionNameForTool(tool_name);
    return switch (permissions.ruleDecisionForPermissionPattern(rules, permission, tool_name, .none)) {
        .none, .allow => true,
        .ask, .deny => false,
    };
}

fn includeBuiltinForKind(tool_name: []const u8, kind: BuildKind, tool_set: tool_set_contract.ToolSet) bool {
    const names = builtinNamesForKind(kind, tool_set) orelse return true;
    return toolNameInSet(names, tool_name);
}

fn builtinNamesForKind(kind: BuildKind, tool_set: tool_set_contract.ToolSet) ?[]const []const u8 {
    return switch (kind) {
        .full => null,
        .read_only => tool_set.read_only_tool_names,
    };
}

fn toolNameInSet(names: []const []const u8, needle: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, needle)) return true;
    }
    return false;
}

fn isCanonicalToolName(tool_set: tool_set_contract.ToolSet, name: []const u8) bool {
    for (tool_set.order) |tool_name| {
        if (std.mem.eql(u8, tool_name, name)) return true;
    }
    return false;
}

fn expectContainsName(names: []const []const u8, expected: []const u8) !void {
    for (names) |name| {
        if (std.mem.eql(u8, name, expected)) return;
    }
    return error.TestExpectedEqual;
}

fn expectNotContainsName(names: []const []const u8, expected: []const u8) !void {
    for (names) |name| {
        if (std.mem.eql(u8, name, expected)) return error.TestExpectedEqual;
    }
}

test "provider-executed search follows settled advertisement permission" {
    const cases = [_]struct {
        action: ?types.PermissionAction,
        advertised: bool,
    }{
        .{ .action = null, .advertised = true },
        .{ .action = .allow, .advertised = true },
        .{ .action = .ask, .advertised = false },
        .{ .action = .deny, .advertised = false },
    };

    for (cases) |case| {
        var rules = [_]types.PermissionRule{.{
            .permission = @constCast("web_search"),
            .pattern = @constCast("*"),
            .action = case.action orelse .deny,
        }};
        const options: Options = if (case.action != null)
            .{ .web_search_available = true, .permission_rules = .{ .rules = &rules } }
        else
            .{ .web_search_available = true };
        var projection = try buildTestModelToolProjection(std.testing.allocator, options);
        defer projection.deinit(std.testing.allocator);

        try std.testing.expectEqual(
            case.advertised,
            collections.containsString(projection.advertised_names, "web_search"),
        );
        try std.testing.expectEqualStrings(
            if (case.advertised) test_web_search.description else "",
            projection.custom_guidance,
        );
    }
}

test "ask keeps advertising locally executed tools" {
    const tools = [_]tool_dispatch.Tool{test_web_search_base};
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("web_search"),
        .pattern = @constCast("*"),
        .action = .ask,
    }};
    var projection = try buildTestModelToolProjectionForRegistry(
        std.testing.allocator,
        &tools,
        .{ .web_search_available = true, .permission_rules = .{ .rules = &rules } },
    );
    defer projection.deinit(std.testing.allocator);
    try expectContainsName(projection.advertised_names, "web_search");
}

test "full access advertisement ignores permission filtering" {
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("*"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    var projection = try buildTestModelToolProjection(std.testing.allocator, .{
        .web_search_available = true,
        .permission_mode = .full_access,
        .permission_rules = .{ .rules = &rules },
    });
    defer projection.deinit(std.testing.allocator);
    try expectContainsName(projection.advertised_names, "shell");
    try expectContainsName(projection.advertised_names, "write_file");
    try expectContainsName(projection.advertised_names, "web_search");
}

test "category-wide denies and later overrides select the expected tools" {
    var denied_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    var denied = try buildTestModelToolProjection(std.testing.allocator, .{
        .permission_rules = .{ .rules = &denied_rules },
    });
    defer denied.deinit(std.testing.allocator);
    try expectNotContainsName(denied.advertised_names, "edit_file");
    try expectNotContainsName(denied.advertised_names, "write_file");

    var overridden_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("edit"), .pattern = @constCast("src/*"), .action = .ask },
    };
    var overridden = try buildTestModelToolProjection(std.testing.allocator, .{
        .permission_rules = .{ .rules = &overridden_rules },
    });
    defer overridden.deinit(std.testing.allocator);
    try expectContainsName(overridden.advertised_names, "edit_file");
    try expectContainsName(overridden.advertised_names, "write_file");
}

fn checkEffectiveToolProjectionAllocationFailures(alloc: Allocator) !void {
    var projection = buildTestModelToolProjection(alloc, .{ .web_search_available = true }) catch |err|
        return switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => err,
        };
    defer projection.deinit(alloc);
    try expectContainsName(projection.advertised_names, "read_file");
    try std.testing.expectEqualStrings(test_web_search.description, projection.custom_guidance);
}

test "effective tool projection cleans up every partial allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkEffectiveToolProjectionAllocationFailures,
        .{},
    );
}

test "native computer projection cannot enable disabled denied or read-only desktop" {
    const alloc = std.testing.allocator;
    var desktop = test_tool_seed;
    desktop.name = "desktop";
    desktop.model_schema = .{ .name = "desktop", .description = "Full desktop schema." };
    const tools = [_]tool_dispatch.Tool{desktop};
    const tool_set = tool_set_contract.ToolSet{
        .registry = .{ .tools = &tools },
        .order = &.{"desktop"},
        .read_only_tool_names = &.{},
    };
    var disabled = try buildModelToolProjectionForSet(alloc, tool_set, .{ .native_computer = true });
    defer disabled.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), disabled.advertised_names.len);
    try std.testing.expectEqual(@as(usize, 0), disabled.advertised_functions.len);

    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("desktop"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    var denied = try buildModelToolProjectionForSet(alloc, tool_set, .{
        .computer_use = true,
        .native_computer = true,
        .permission_rules = .{ .rules = &rules },
    });
    defer denied.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), denied.advertised_names.len);
    try std.testing.expectEqual(@as(usize, 0), denied.advertised_functions.len);

    var read_only = try buildReadOnlyModelToolProjectionForSet(alloc, tool_set, .{
        .computer_use = true,
        .native_computer = true,
    });
    defer read_only.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), read_only.advertised_names.len);
    try std.testing.expectEqual(@as(usize, 0), read_only.advertised_functions.len);
}

test "virtual desktop projection omits focus from full and native schema JSON" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |native_computer| {
        for ([_]bool{ false, true }) |virtual_desktop| {
            var projection = try buildModelToolProjectionForSet(alloc, builtin_tools.advertisement_set, .{
                .computer_use = true,
                .computer_virtual_desktop = virtual_desktop,
                .native_computer = native_computer,
            });
            defer projection.deinit(alloc);
            var found = false;
            for (projection.advertised_functions) |schema| {
                if (!std.mem.eql(u8, schema.name, "desktop")) continue;
                found = true;
                const json = try model_tool_schema.builtinFunctionSchemaJsonAlloc(alloc, schema);
                defer alloc.free(json);
                const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
                defer parsed.deinit();
                const alternatives = parsed.value.object.get("inputSchema").?.object.get("properties").?.object.get("actions").?.object.get("items").?.object.get("oneOf").?.array.items;
                var has_focus = false;
                for (alternatives) |action| {
                    const values = action.object.get("properties").?.object.get("action").?.object.get("enum").?.array.items;
                    for (values) |value| {
                        if (std.mem.eql(u8, value.string, "focus")) has_focus = true;
                    }
                }
                try std.testing.expectEqual(!virtual_desktop, has_focus);
                try std.testing.expectEqual(!virtual_desktop, std.mem.find(u8, json, "\"focus\"") != null);
                try std.testing.expect(std.mem.find(u8, json, "\"launch\"") != null);
                try std.testing.expectEqual(!native_computer, std.mem.find(u8, json, "\"mouse_down\"") != null);
            }
            try std.testing.expect(found);
        }
    }
}

test "finish advertisement requires negotiated orchestration in every permission mode" {
    const alloc = std.testing.allocator;
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("finish"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    for ([_]types.PermissionMode{ .ask, .auto, .full_access }) |mode| {
        var ordinary = try buildModelToolProjectionForSet(alloc, builtin_tools.advertisement_set, .{ .permission_mode = mode });
        defer ordinary.deinit(alloc);
        try expectNotContainsName(ordinary.advertised_names, "finish");
        var negotiated = try buildModelToolProjectionForSet(alloc, builtin_tools.advertisement_set, .{
            .permission_mode = mode,
            .orchestration = true,
            .permission_rules = .{ .rules = &rules },
        });
        defer negotiated.deinit(alloc);
        try expectContainsName(negotiated.advertised_names, "finish");
        var read_only = try buildReadOnlyModelToolProjectionForSet(alloc, builtin_tools.advertisement_set, .{
            .permission_mode = mode,
            .orchestration = true,
        });
        defer read_only.deinit(alloc);
        try expectContainsName(read_only.advertised_names, "finish");
    }
}

test "ask_model projection is code-only and follows ordinary permission filtering" {
    const alloc = std.testing.allocator;
    for ([_]@import("../config/tool_call_mode.zig").Mode{ .native, .code }) |call_mode| {
        for ([_]types.PermissionMode{ .ask, .auto, .full_access }) |permission_mode| {
            for ([_]?types.PermissionAction{ null, .allow, .ask, .deny }) |action| {
                var rules = [_]types.PermissionRule{.{
                    .permission = @constCast("ask_model"),
                    .pattern = @constCast("*"),
                    .action = action orelse .deny,
                }};
                const options: Options = .{
                    .tool_call_mode = call_mode,
                    .permission_mode = permission_mode,
                    .permission_rules = if (action != null) .{ .rules = &rules } else .{},
                };
                const expected = call_mode == .code and (action != .deny or permission_mode == .full_access);
                var full = try buildModelToolProjectionForSet(alloc, builtin_tools.advertisement_set, options);
                defer full.deinit(alloc);
                var read_only = try buildReadOnlyModelToolProjectionForSet(alloc, builtin_tools.advertisement_set, options);
                defer read_only.deinit(alloc);
                for ([_]EffectiveToolProjection{ full, read_only }) |projection| {
                    try std.testing.expectEqual(expected, collections.containsString(projection.advertised_names, "ask_model"));
                    var schemas: usize = 0;
                    for (projection.advertised_functions) |schema| {
                        if (std.mem.eql(u8, schema.name, "ask_model")) schemas += 1;
                    }
                    try std.testing.expectEqual(@as(usize, if (expected) 1 else 0), schemas);
                }
            }
        }
    }
}

test "interactive UI, skills, MCP, and retained-result tools are omitted when unavailable" {
    const alloc = std.testing.allocator;
    var headless = try buildModelToolProjectionForSet(alloc, builtin_tools.advertisement_set, .{
        .interactive_ui = false,
        .skills_available = false,
        .mcp_available = false,
    });
    defer headless.deinit(alloc);
    try std.testing.expect(!collections.containsString(headless.advertised_names, "visual"));
    try std.testing.expect(!collections.containsString(headless.advertised_names, "ask_user_question"));
    try std.testing.expect(!collections.containsString(headless.advertised_names, "mcp_features"));
    try std.testing.expect(!collections.containsString(headless.advertised_names, "skill"));
    try std.testing.expect(!collections.containsString(headless.advertised_names, "find_tool"));
    try std.testing.expect(!collections.containsString(headless.advertised_names, "install_skill"));
    try std.testing.expect(!collections.containsString(headless.advertised_names, "read_tool_result"));

    var skills_only = try buildModelToolProjectionForSet(alloc, builtin_tools.advertisement_set, .{
        .skills_available = true,
        .mcp_available = false,
    });
    defer skills_only.deinit(alloc);
    try std.testing.expect(collections.containsString(skills_only.advertised_names, "skill"));
    try std.testing.expect(collections.containsString(skills_only.advertised_names, "find_tool"));
    for (skills_only.advertised_functions) |schema| {
        if (std.mem.eql(u8, schema.name, "find_tool")) {
            try std.testing.expect(std.mem.find(u8, schema.description, "MCP") == null);
        }
    }

    var mcp_only = try buildModelToolProjectionForSet(alloc, builtin_tools.advertisement_set, .{
        .skills_available = false,
        .mcp_available = true,
    });
    defer mcp_only.deinit(alloc);
    try std.testing.expect(!collections.containsString(mcp_only.advertised_names, "skill"));
    try std.testing.expect(collections.containsString(mcp_only.advertised_names, "find_tool"));
    try std.testing.expect(collections.containsString(mcp_only.advertised_names, "mcp_features"));
    for (mcp_only.advertised_functions) |schema| {
        if (std.mem.eql(u8, schema.name, "find_tool")) {
            try std.testing.expect(std.mem.find(u8, schema.description, "skill") == null);
        }
    }

    var interactive = try buildModelToolProjectionForSet(alloc, builtin_tools.advertisement_set, .{
        .interactive_ui = true,
        .skills_available = true,
        .mcp_available = true,
        .retained_tool_results_available = true,
    });
    defer interactive.deinit(alloc);
    try std.testing.expect(collections.containsString(interactive.advertised_names, "visual"));
    try std.testing.expect(collections.containsString(interactive.advertised_names, "ask_user_question"));
    try std.testing.expect(collections.containsString(interactive.advertised_names, "mcp_features"));
    try std.testing.expect(collections.containsString(interactive.advertised_names, "find_tool"));
    try std.testing.expect(collections.containsString(interactive.advertised_names, "skill"));
    try std.testing.expect(collections.containsString(interactive.advertised_names, "read_tool_result"));
}
