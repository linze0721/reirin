const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const mcp_contract = @import("mcp_contract.zig");
const project_config = @import("project_config.zig");
const streamable_http = @import("streamable_http.zig");
const localized = @import("../i18n/localized_text.zig");

const Allocator = std.mem.Allocator;

/// One environment variable a local server starts with; borrowed from the caller.
pub const EnvEntry = struct {
    key: []const u8,
    value: []const u8,
};

pub const AddIntent = union(enum) {
    local: struct {
        name: []const u8,
        command: []const u8,
        args: []const []const u8,
        env: []const EnvEntry = &.{},
    },
    http: struct {
        name: []const u8,
        url: []const u8,
    },
};

const AddIntentError = error{
    McpAddUsage,
    McpInvalidServerName,
    McpConfigInvalidUrl,
};

pub const ProfileAddResult = struct {
    profile_path: []u8,
    warning: ?mcp_contract.ProfileConfigWarning = null,

    pub fn deinit(self: *ProfileAddResult, alloc: Allocator) void {
        mem_utils.free(alloc, self.profile_path);
        self.* = undefined;
    }
};

pub const AddProfileServerFn = *const fn (
    alloc: Allocator,
    intent: AddIntent,
) anyerror!ProfileAddResult;

pub fn addProfileServerUnavailable(
    _: Allocator,
    _: AddIntent,
) anyerror!ProfileAddResult {
    return error.McpProfileMutationUnavailable;
}

pub const ProfileRemoveResult = struct {
    profile_path: []u8,
    removed: bool,
    warning: ?mcp_contract.ProfileConfigWarning = null,

    pub fn deinit(self: *ProfileRemoveResult, alloc: Allocator) void {
        mem_utils.free(alloc, self.profile_path);
        self.* = undefined;
    }
};

pub const RemoveProfileServerFn = *const fn (
    alloc: Allocator,
    name: []const u8,
) anyerror!ProfileRemoveResult;

pub fn removeProfileServerUnavailable(
    _: Allocator,
    _: []const u8,
) anyerror!ProfileRemoveResult {
    return error.McpProfileMutationUnavailable;
}

pub fn parseAddIntent(tokens: []const []const u8) AddIntentError!AddIntent {
    if (tokens.len == 0) return error.McpAddUsage;
    if (std.mem.eql(u8, tokens[0], "--transport")) {
        if (tokens.len != 4 or !std.mem.eql(u8, tokens[1], "http")) {
            return error.McpAddUsage;
        }
        if (!isValidServerName(tokens[2])) return error.McpInvalidServerName;
        streamable_http.validateEndpoint(tokens[3]) catch return error.McpConfigInvalidUrl;
        return .{ .http = .{ .name = tokens[2], .url = tokens[3] } };
    }
    if (tokens.len < 2) return error.McpAddUsage;
    if (!isValidServerName(tokens[0])) return error.McpInvalidServerName;
    return .{ .local = .{
        .name = tokens[0],
        .command = tokens[1],
        .args = tokens[2..],
    } };
}

fn isValidServerName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-') continue;
        return false;
    }
    return true;
}

/// The environment a local server may be saved with: names as the config
/// loader accepts them (`project_config.isValidEnvName`), each once, and
/// values without NUL, which no process environment can carry.
pub fn checkEnvironment(env: []const EnvEntry) error{McpConfigInvalidEnvironment}!void {
    for (env, 0..) |entry, index| {
        if (!project_config.isValidEnvName(entry.key)) return error.McpConfigInvalidEnvironment;
        if (std.mem.findScalar(u8, entry.value, 0) != null) return error.McpConfigInvalidEnvironment;
        for (env[0..index]) |earlier| if (std.mem.eql(u8, earlier.key, entry.key)) return error.McpConfigInvalidEnvironment;
    }
}

pub const AuthenticationStart = enum {
    started,
    busy,
};

/// Human display callbacks return deep-owned semantic text using alloc. They
/// retain catalog IDs and literal server data until the consuming connection or
/// terminal chooses a locale; Result.deinit releases the returned tree.
const ListServersFn = *const fn (ctx: *anyopaque, alloc: Allocator) anyerror!localized.LocalizedText;
const SummarizeServersFn = *const fn (ctx: *anyopaque, alloc: Allocator) anyerror!localized.LocalizedText;
const AuthenticateServerFn = *const fn (
    ctx: *anyopaque,
    name: []const u8,
) anyerror!AuthenticationStart;
const ValidateAuthenticationServerFn = *const fn (
    ctx: *anyopaque,
    name: []const u8,
) anyerror!void;

pub const LogoutResult = struct {
    busy: bool = false,
    removed: bool = false,
    revocation_failed: bool = false,
    repaired_entries: usize = 0,
    local_only: bool = false,
};

const LogoutServerFn = *const fn (
    ctx: *anyopaque,
    name: []const u8,
) anyerror!LogoutResult;

const ListResourcesFn = *const fn (
    ctx: *anyopaque,
    alloc: Allocator,
    server_name: []const u8,
    include_templates: bool,
) anyerror!localized.LocalizedText;
const ReadResourceFn = *const fn (
    ctx: *anyopaque,
    alloc: Allocator,
    server_name: []const u8,
    uri: []const u8,
) anyerror!localized.LocalizedText;
const ListPromptsFn = *const fn (
    ctx: *anyopaque,
    alloc: Allocator,
    server_name: []const u8,
) anyerror!localized.LocalizedText;
const GetPromptFn = *const fn (
    ctx: *anyopaque,
    alloc: Allocator,
    server_name: []const u8,
    prompt_name: []const u8,
    arguments_json: []const u8,
) anyerror!localized.LocalizedText;
const CompletePromptFn = *const fn (
    ctx: *anyopaque,
    alloc: Allocator,
    server_name: []const u8,
    prompt_name: []const u8,
    argument_name: []const u8,
    value: []const u8,
) anyerror!localized.LocalizedText;
const CompleteResourceFn = *const fn (
    ctx: *anyopaque,
    alloc: Allocator,
    server_name: []const u8,
    uri_template: []const u8,
    variable_name: []const u8,
    value: []const u8,
) anyerror!localized.LocalizedText;

pub const Request = struct {
    home: ?[]const u8,
    list_ctx: *anyopaque,
    summarize_servers: ?SummarizeServersFn = null,
    list_servers_and_tools: ListServersFn,
    /// Environment for a local `add`; the command text cannot carry values with spaces.
    add_env: []const EnvEntry = &.{},
    auth_ctx: ?*anyopaque = null,
    validate_authentication_server: ?ValidateAuthenticationServerFn = null,
    authenticate_server: ?AuthenticateServerFn = null,
    logout_server: ?LogoutServerFn = null,
    feature_ctx: ?*anyopaque = null,
    list_resources: ?ListResourcesFn = null,
    read_resource: ?ReadResourceFn = null,
    list_prompts: ?ListPromptsFn = null,
    get_prompt: ?GetPromptFn = null,
    complete_prompt: ?CompletePromptFn = null,
    complete_resource: ?CompleteResourceFn = null,
};

const Display = union(enum) {
    block: localized.LocalizedText,
    line: localized.LocalizedText,
};

/// Owns the selected semantic display tree. `deinit` releases it with the
/// allocator supplied to the provider. Project actions borrow the command input.
pub const Result = struct {
    display: Display,
    reload: bool = false,
    report_reload: bool = false,
    project_action: ?project_config.ProjectMcpAction = null,

    pub fn deinit(self: Result, alloc: Allocator) void {
        switch (self.display) {
            .block => |text| text.deinit(alloc),
            .line => |text| text.deinit(alloc),
        }
    }
};

const HandleFn = *const fn (alloc: Allocator, rest: []const u8, request: Request) anyerror!Result;

pub const Provider = struct {
    handle_fn: HandleFn,

    pub fn handle(self: Provider, alloc: Allocator, rest: []const u8, request: Request) !Result {
        return self.handle_fn(alloc, rest, request);
    }
};

test "MCP add intent parses local and HTTP argv without allocation" {
    const local = try parseAddIntent(&.{ "fixture", "node", "server.js", "--stdio" });
    switch (local) {
        .local => |intent| {
            try std.testing.expectEqualStrings("fixture", intent.name);
            try std.testing.expectEqualStrings("node", intent.command);
            try std.testing.expectEqualSlices([]const u8, &.{ "server.js", "--stdio" }, intent.args);
        },
        .http => return error.TestUnexpectedResult,
    }

    const remote = try parseAddIntent(&.{ "--transport", "http", "docs", "https://example.test/mcp" });
    switch (remote) {
        .local => return error.TestUnexpectedResult,
        .http => |intent| {
            try std.testing.expectEqualStrings("docs", intent.name);
            try std.testing.expectEqualStrings("https://example.test/mcp", intent.url);
        },
    }
}

test "MCP add intent rejects invalid syntax names and URLs" {
    try std.testing.expectError(error.McpAddUsage, parseAddIntent(&.{}));
    try std.testing.expectError(error.McpAddUsage, parseAddIntent(&.{"only-name"}));
    try std.testing.expectError(
        error.McpAddUsage,
        parseAddIntent(&.{ "--transport", "sse", "docs", "https://example.test/mcp" }),
    );
    try std.testing.expectError(
        error.McpInvalidServerName,
        parseAddIntent(&.{ "bad/name", "node" }),
    );
    try std.testing.expectError(
        error.McpConfigInvalidUrl,
        parseAddIntent(&.{ "--transport", "http", "docs", "file:///tmp/socket" }),
    );
}

test "MCP add environment accepts loader names once and rejects the rest" {
    try checkEnvironment(&.{ .{ .key = "API_TOKEN", .value = "a b=c" }, .{ .key = "_DEBUG", .value = "" } });
    for ([_][]const EnvEntry{
        &.{.{ .key = "", .value = "x" }},
        &.{.{ .key = "1TOKEN", .value = "x" }},
        &.{.{ .key = "BAD-NAME", .value = "x" }},
        &.{.{ .key = "TOKEN", .value = "a\x00b" }},
        &.{ .{ .key = "TOKEN", .value = "a" }, .{ .key = "TOKEN", .value = "b" } },
    }) |env| try std.testing.expectError(error.McpConfigInvalidEnvironment, checkEnvironment(env));
}
