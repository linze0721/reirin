//! Immutable startup assembly facts retain catalog identities until client presentation.
const std = @import("std");
const localized_text = @import("../../i18n/localized_text.zig");
const mcp_health = @import("../../mcp/health.zig");

const Allocator = std.mem.Allocator;
const LocalizedText = localized_text.LocalizedText;
const Row = localized_text.Row;

pub const SessionAssemblyMcpServer = struct {
    name: []const u8,
    connection: mcp_health.ConnectionState,
    tools: ?usize,
};

pub const SessionAssemblyFacts = struct {
    provider: []const u8,
    model: []const u8,
    effort: []const u8,
    system_prompt_bytes: ?usize,
    tool_names: []const []const u8,
    skill_count: usize,
    mcp_servers: []const SessionAssemblyMcpServer,
};

const session_tool_name_preview_max = 8;
const session_mcp_server_preview_max = 10;

fn label(id: []const u8) LocalizedText {
    return localized_text.text(.app_runtime, id);
}

/// Full-only session assembly record: bounded aligned rows, the label in the
/// presentation locale. Returns owned catalog identities and external facts;
/// the caller releases the result with LocalizedText.deinit.
pub fn sessionAssemblyText(alloc: Allocator, facts: SessionAssemblyFacts) !LocalizedText {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rows: std.ArrayList(Row) = .empty;
    try rows.append(arena, .{ .label = label("session_row_provider"), .value = .{ .literal = facts.provider } });
    try rows.append(arena, .{ .label = label("session_row_model"), .value = .{ .literal = facts.model } });
    try rows.append(arena, .{ .label = label("session_row_effort"), .value = .{ .literal = facts.effort } });
    try rows.append(arena, .{ .gap = true });
    if (facts.system_prompt_bytes) |bytes| {
        try rows.append(arena, .{ .label = label("session_row_system_prompt"), .value = try localized_text.formatTuple(arena, .app_runtime, "system_prompt_bytes", .{bytes}) });
    }
    var tools: std.ArrayList(LocalizedText) = .empty;
    try tools.append(arena, .{ .literal = try std.fmt.allocPrint(arena, "{d}", .{facts.tool_names.len}) });
    if (facts.tool_names.len > 0) {
        try tools.append(arena, .{ .literal = "  " });
        const shown = @min(facts.tool_names.len, session_tool_name_preview_max);
        for (facts.tool_names[0..shown], 0..) |name, index| {
            if (index > 0) try tools.append(arena, .{ .literal = ", " });
            try tools.append(arena, .{ .literal = name });
        }
        if (facts.tool_names.len > shown) try tools.append(arena, try localized_text.formatTuple(arena, .app_runtime, "more_items", .{facts.tool_names.len - shown}));
    }
    try rows.append(arena, .{ .label = label("session_row_tools"), .value = .{ .concat = tools.items } });
    try rows.append(arena, .{ .label = label("session_row_skills"), .value = .{ .literal = try std.fmt.allocPrint(arena, "{d}", .{facts.skill_count}) } });
    if (facts.mcp_servers.len == 0) try rows.append(arena, .{ .label = label("session_row_mcp"), .value = label("no_mcp") });
    const shown = @min(facts.mcp_servers.len, session_mcp_server_preview_max);
    for (facts.mcp_servers[0..shown], 0..) |server, index| {
        const tools_text: LocalizedText = if (server.tools) |count| try localized_text.formatTuple(arena, .app_runtime, "server_tools", .{count}) else .{ .literal = "" };
        const parts = try arena.dupe(LocalizedText, &.{
            .{ .literal = server.name },
            .{ .literal = "  " },
            localized_text.text(.mcp, @tagName(server.connection)),
            tools_text,
        });
        try rows.append(arena, .{
            .label = if (index == 0) label("session_row_mcp") else .{ .literal = "" },
            .value = .{ .concat = parts },
        });
    }
    if (facts.mcp_servers.len > shown) {
        try rows.append(arena, .{ .value = try localized_text.formatTuple(arena, .app_runtime, "more_rows", .{facts.mcp_servers.len - shown}) });
    }
    // A leading line break marks a row block on the wire, as main wrote it:
    // clients start the rows below the `session:` label and hang wrapped
    // values under the value column.
    const parts = [_]LocalizedText{ .{ .literal = "\n" }, .{ .rows = rows.items } };
    return (LocalizedText{ .concat = &parts }).clone(alloc);
}

test "startup assembly record renders main's aligned rows in every presentation locale" {
    const alloc = std.testing.allocator;
    const body = try sessionAssemblyText(alloc, .{
        .provider = "provider-external",
        .model = "model-external",
        .effort = "high",
        .system_prompt_bytes = 1234,
        .tool_names = &.{ "t1", "t2", "t3", "t4", "t5", "t6", "t7", "t8", "t9", "t10" },
        .skill_count = 3,
        .mcp_servers = &.{
            .{ .name = "server-one", .connection = .ready, .tools = 2 },
            .{ .name = "server-two", .connection = .disabled, .tools = null },
        },
    });
    defer body.deinit(alloc);
    const english = try body.render(alloc, .en);
    defer alloc.free(english);
    try std.testing.expectEqualStrings(
        "\nProvider       provider-external\n" ++
            "Model          model-external\n" ++
            "Effort         high\n" ++
            "\n" ++
            "System prompt  1234 bytes\n" ++
            "Tools          10  t1, t2, t3, t4, t5, t6, t7, t8, +2 more\n" ++
            "Skills         3\n" ++
            "MCP            server-one  ready  2 tools\n" ++
            "               server-two  disabled\n",
        english,
    );
    const chinese = try body.render(alloc, .zh);
    defer alloc.free(chinese);
    try std.testing.expect(std.mem.startsWith(u8, chinese, "\n提供商      provider-external\n"));
    try std.testing.expect(std.mem.find(u8, chinese, "1234 字节") != null);
    try std.testing.expect(std.mem.find(u8, chinese, "server-one  就绪  2 个工具\n") != null);
    const japanese = try body.render(alloc, .ja);
    defer alloc.free(japanese);
    try std.testing.expect(std.mem.find(u8, japanese, "、ほか 2 個") != null);
}

test "startup assembly record bounds MCP rows and names an empty server set" {
    const alloc = std.testing.allocator;
    var servers: [12]SessionAssemblyMcpServer = undefined;
    for (&servers) |*server| server.* = .{ .name = "s", .connection = .connecting, .tools = null };
    const many = try sessionAssemblyText(alloc, .{
        .provider = "p",
        .model = "m",
        .effort = "auto",
        .system_prompt_bytes = null,
        .tool_names = &.{},
        .skill_count = 0,
        .mcp_servers = &servers,
    });
    defer many.deinit(alloc);
    const rendered = try many.render(alloc, .en);
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "System prompt") == null);
    try std.testing.expect(std.mem.find(u8, rendered, "Tools     0\n") != null);
    try std.testing.expectEqual(@as(usize, 10), std.mem.count(u8, rendered, "s  connecting\n"));
    try std.testing.expect(std.mem.endsWith(u8, rendered, "          +2 more\n"));
    const none = try sessionAssemblyText(alloc, .{
        .provider = "p",
        .model = "m",
        .effort = "auto",
        .system_prompt_bytes = null,
        .tool_names = &.{},
        .skill_count = 0,
        .mcp_servers = &.{},
    });
    defer none.deinit(alloc);
    const empty = try none.render(alloc, .en);
    defer alloc.free(empty);
    try std.testing.expect(std.mem.endsWith(u8, empty, "MCP       none\n"));
}
