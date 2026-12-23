const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const lexical_relevance = @import("../../core/shared/lexical_relevance.zig");
const result_store = @import("../../core/session/result_store.zig");
const capability_retrieval = @import("../../core/tooling/capability_retrieval.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_mcp_dispatch = @import("../../core/tooling/tool_mcp_dispatch.zig");
const tool_mcp_runtime = @import("../../core/tooling/tool_mcp_runtime.zig");
const tool_result_limits = @import("../../core/tooling/tool_result_limits.zig");
const skill_search = @import("../skills/skill_search.zig");
const telemetry = @import("../../core/telemetry/telemetry.zig");

const Allocator = std.mem.Allocator;
const Input = union(enum) {
    search: struct {
        query: []u8,
        prepared: lexical_relevance.PreparedQuery,
        server: ?[]u8,
    },
    select: struct {
        name: []u8,
    },

    pub fn deinit(self: *Input, alloc: Allocator) void {
        switch (self.*) {
            .search => |entry| {
                mem_utils.free(alloc, entry.query);
                if (entry.server) |server| mem_utils.free(alloc, server);
            },
            .select => |entry| mem_utils.free(alloc, entry.name),
        }
        self.* = undefined;
    }

    fn request(self: *const Input) capability_retrieval.Request {
        const entry = &self.search;
        return .{
            .query = &entry.prepared,
            .kind = if (entry.server == null) .all else .mcp,
            .server = entry.server,
            .limit = capability_retrieval.default_limit,
            .relevance_policy = .intent,
        };
    }
};

const ProjectionCheck = union(enum) {
    valid,
    invalid,
    authentication_identity_changed,
};

pub fn decode(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failure(ctx.allocator, "find_tool arguments must be valid JSON"),
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return failure(ctx.allocator, "find_tool arguments must be an object");
    }
    const name_value = parsed.value.object.get("name");
    const query_value = parsed.value.object.get("query");
    const server_value = parsed.value.object.get("server");

    if (name_value) |value| {
        if (query_value != null or server_value != null) {
            return failure(ctx.allocator, "find_tool field \"name\" cannot be combined with \"query\" or \"server\"");
        }
        if (value != .string or value.string.len == 0) {
            return failure(ctx.allocator, "find_tool field \"name\" must be a non-empty string");
        }
        const name = try mem_utils.dupe(ctx.allocator, value.string);
        errdefer mem_utils.free(ctx.allocator, name);
        const input = try ctx.allocator.create(Input);
        errdefer ctx.allocator.destroy(input);
        input.* = .{ .select = .{ .name = name } };
        return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
    }

    const required_query = query_value orelse
        return failure(ctx.allocator, "find_tool field \"query\" or \"name\" is required");
    if (required_query != .string) {
        return failure(ctx.allocator, "find_tool field \"query\" must be a string");
    }
    if (required_query.string.len == 0) {
        return failure(ctx.allocator, "find_tool field \"query\" must not be empty");
    }
    if (required_query.string.len > lexical_relevance.max_query_bytes) {
        return failure(ctx.allocator, "find_tool query must not exceed 4096 bytes");
    }

    if (server_value) |value| {
        if (value != .string) {
            return failure(ctx.allocator, "find_tool field \"server\" must be a string");
        }
        if (value.string.len == 0) {
            return failure(ctx.allocator, "find_tool field \"server\" must not be empty");
        }
    }
    const query = try mem_utils.dupe(ctx.allocator, required_query.string);
    errdefer mem_utils.free(ctx.allocator, query);
    const prepared = lexical_relevance.prepare(query) catch |err| switch (err) {
        error.QueryTooLong => unreachable,
    };
    const server = if (server_value) |value|
        try mem_utils.dupe(ctx.allocator, value.string)
    else
        null;
    errdefer if (server) |owned| mem_utils.free(ctx.allocator, owned);
    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{ .search = .{
        .query = query,
        .prepared = prepared,
        .server = server,
    } };
    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

pub fn presentation(args: std.json.ObjectMap) ?tool_dispatch.CallPresentation {
    if (args.get("name")) |name| {
        if (name == .string and name.string.len > 0) {
            return .{
                .activity_kind = .read,
                .action_label = "Selecting MCP tool",
                .completed_action_label = "Selected MCP tool",
                .label_arg_kind = .name,
                .label_arg_default = "dynamic tool",
            };
        }
    }
    const server = args.get("server") orelse return null;
    if (server != .string or server.string.len == 0) return null;
    return .{
        .activity_kind = .read,
        .action_label = "Finding a tool",
        .completed_action_label = "Found a tool",
        .label_arg_kind = .server,
        .label_arg_default = "MCP server",
    };
}

pub fn call(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    switch (input.*) {
        .select => |entry| return tool_mcp_dispatch.selectByName(ctx, entry.name),
        .search => {},
    }
    const output_cap = @min(
        ctx.max_tool_result_bytes,
        result_store.large_result_threshold_bytes,
    );
    const request = input.request();
    const searches_skills = request.includes(.skill);
    const searches_mcp = request.includes(.mcp);
    const domain_cap = if (searches_skills and searches_mcp and output_cap > 512)
        (output_cap - 512) / 2
    else
        output_cap;
    const skill_output = if (searches_skills)
        skill_search.searchRequest(ctx, request, domain_cap) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return executionFailure(ctx.allocator, "skill", err),
        }
    else
        try ctx.allocator.dupe(
            u8,
            "{\"skills\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null}",
        );
    defer mem_utils.free(ctx.allocator, skill_output);

    var mcp_result: tool_mcp_runtime.SearchResult = if (searches_mcp)
        try searchMcp(ctx, request, domain_cap)
    else
        .{ .model_output = try mem_utils.dupe(ctx.allocator, "{\"tools\":[],\"count\":0,\"total_matches\":0,\"more_available\":false,\"next_cursor\":null}") };
    defer mcp_result.deinit(ctx.allocator);
    if (mcp_result.notice) |notice| try tool_dispatch.reportContextNotice(ctx, notice);

    const combined = combineProjected(
        ctx.allocator,
        skill_output,
        mcp_result.model_output,
        output_cap,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return executionFailure(ctx.allocator, "combined", err),
    };
    errdefer mem_utils.free(ctx.allocator, combined);
    for (mcp_result.selected_tools) |selected| try tool_dispatch.reportSelectedDynamicTool(ctx, selected.name, selected.schema_json, selected.mcp_binding);
    return .{ .success = combined };
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn failure(alloc: Allocator, message: []const u8) Allocator.Error!tool_dispatch.DecodeResult {
    return .{ .failure = try mem_utils.dupe(alloc, message) };
}

fn executionFailure(
    alloc: Allocator,
    domain: []const u8,
    err: anyerror,
) Allocator.Error!tool_dispatch.ToolResult {
    return .{ .failure = try std.fmt.allocPrint(
        alloc,
        "find_tool {s} search failed: {s}",
        .{ domain, @errorName(err) },
    ) };
}

fn searchMcp(
    ctx: tool_dispatch.DispatchContext,
    request: capability_retrieval.Request,
    max_bytes: usize,
) tool_dispatch.DispatchError!tool_mcp_runtime.SearchResult {
    const runtime_context = ctx.mcp_ctx orelse
        return .{ .model_output = try mem_utils.dupe(ctx.allocator, "{\"tools\":[],\"count\":0,\"state\":\"unavailable\"}") };
    const search_tools = ctx.mcp_search_tools orelse
        return .{ .model_output = try mem_utils.dupe(ctx.allocator, "{\"tools\":[],\"count\":0,\"state\":\"unavailable\"}") };
    var limits = ctx.context_limits;
    if (max_bytes < limits.mcp_search_result_bytes.effectiveBytes()) {
        limits.mcp_search_result_bytes.value = .{ .bytes = max_bytes };
    }
    return search_tools(
        runtime_context,
        ctx.allocator,
        request,
        ctx.mcp_permission_rules,
        limits,
        ctx.mcp_access,
        ctx.cancel_flag,
        ctx.telemetry_ctx,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return error.Cancelled,
        else => {
            telemetry.log(.err, "mcp", ctx.telemetry_ctx, "find_tool failed err={s}", .{@errorName(err)});
            return .{ .model_output = try std.fmt.allocPrint(ctx.allocator, "{{\"tools\":[],\"count\":0,\"error\":\"{s}\"}}", .{@errorName(err)}) };
        },
    };
}

fn combineProjected(
    alloc: Allocator,
    skill_output: []const u8,
    mcp_output: []const u8,
    max_bytes: usize,
) ![]u8 {
    var skills_parsed = try std.json.parseFromSlice(std.json.Value, alloc, skill_output, .{});
    defer skills_parsed.deinit();
    var mcp_parsed = try std.json.parseFromSlice(std.json.Value, alloc, mcp_output, .{});
    defer mcp_parsed.deinit();
    if (skills_parsed.value != .object or mcp_parsed.value != .object) {
        return error.InvalidFindToolResult;
    }
    const skills_value = skills_parsed.value.object.get("skills") orelse
        return error.InvalidFindToolResult;
    const mcp_tools_value = mcp_parsed.value.object.get("tools") orelse
        return error.InvalidFindToolResult;
    if (skills_value != .array or mcp_tools_value != .array) {
        return error.InvalidFindToolResult;
    }

    const skill_items = skills_value.array.items;
    const mcp_items = mcp_tools_value.array.items;
    const skill_count = skill_items.len;
    const mcp_count = mcp_items.len;
    var include_authentication = mcp_parsed.value.object.get("authentication_required") != null;

    while (true) {
        const raw = renderCombined(
            alloc,
            skill_items[0..skill_count],
            mcp_items[0..mcp_count],
            objectNonNegativeCount(skills_parsed.value, "total_matches"),
            objectNonNegativeCount(mcp_parsed.value, "total_matches"),
            skills_parsed.value.object.get("state"),
            if (include_authentication)
                mcp_parsed.value.object.get("authentication_required")
            else
                null,
            mcp_parsed.value.object.get("state"),
            mcp_parsed.value.object.get("error"),
            mcp_parsed.value.object.get("context_limit"),
        ) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => return err,
        };
        defer mem_utils.free(alloc, raw);

        const projected = @constCast(try tool_result_limits.prepareModelOutput(
            alloc,
            "find_tool",
            raw,
            max_bytes,
        ));
        errdefer mem_utils.free(alloc, projected);
        const check = try checkProjection(
            alloc,
            projected,
            skill_items[0..skill_count],
            mcp_items[0..mcp_count],
            if (include_authentication)
                mcp_parsed.value.object.get("authentication_required")
            else
                null,
        );
        switch (check) {
            .valid => {
                const second = try tool_result_limits.prepareModelOutput(
                    alloc,
                    "find_tool",
                    projected,
                    max_bytes,
                );
                defer mem_utils.free(alloc, @constCast(second));
                if (std.mem.eql(u8, projected, second)) return projected;
                mem_utils.free(alloc, projected);
                return error.FindToolResultLimitTooSmall;
            },
            .authentication_identity_changed => include_authentication = false,
            .invalid,
            => {
                mem_utils.free(alloc, projected);
                return error.FindToolResultLimitTooSmall;
            },
        }
        mem_utils.free(alloc, projected);
    }
}

fn renderCombined(
    alloc: Allocator,
    skills: []const std.json.Value,
    mcp_tools: []const std.json.Value,
    skill_total_matches: usize,
    mcp_total_matches: usize,
    skill_state: ?std.json.Value,
    authentication_required: ?std.json.Value,
    mcp_state: ?std.json.Value,
    mcp_error: ?std.json.Value,
    mcp_context_limit: ?std.json.Value,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"skills\":[");
    for (skills, 0..) |value, index| {
        if (index > 0) try out.writer.writeByte(',');
        try std.json.Stringify.value(value, .{}, &out.writer);
    }
    try out.writer.writeAll("],\"mcp_tools\":[");
    for (mcp_tools, 0..) |value, index| {
        if (index > 0) try out.writer.writeByte(',');
        try std.json.Stringify.value(value, .{}, &out.writer);
    }
    try out.writer.print(
        "],\"counts\":{{\"skills\":{d},\"mcp_tools\":{d}}},\"total_matches\":{{\"skills\":{d},\"mcp_tools\":{d}}}",
        .{
            skills.len,
            mcp_tools.len,
            skill_total_matches,
            mcp_total_matches,
        },
    );
    if (skill_total_matches == 0 and
        mcp_total_matches == 0 and
        skill_state == null and
        authentication_required == null and
        mcp_state == null and
        mcp_error == null)
    {
        try out.writer.writeAll(",\"state\":\"no_match\"");
    }
    if (skill_state) |value| {
        try out.writer.writeAll(",\"skill_state\":");
        try std.json.Stringify.value(value, .{}, &out.writer);
    }
    if (authentication_required) |value| {
        try out.writer.writeAll(",\"authentication_required\":");
        try std.json.Stringify.value(value, .{}, &out.writer);
    }
    if (mcp_state) |value| {
        try out.writer.writeAll(",\"mcp_state\":");
        try std.json.Stringify.value(value, .{}, &out.writer);
    }
    if (mcp_error) |value| {
        try out.writer.writeAll(",\"mcp_error\":");
        try std.json.Stringify.value(value, .{}, &out.writer);
    }
    if (mcp_context_limit) |value| {
        try out.writer.writeAll(",\"mcp_context_limit\":");
        try std.json.Stringify.value(value, .{}, &out.writer);
    }
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn checkProjection(
    alloc: Allocator,
    projected: []const u8,
    skills: []const std.json.Value,
    mcp_tools: []const std.json.Value,
    authentication_required: ?std.json.Value,
) !ProjectionCheck {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, projected, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .invalid,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return .invalid;
    const projected_skills = parsed.value.object.get("skills") orelse return .invalid;
    const projected_mcp = parsed.value.object.get("mcp_tools") orelse return .invalid;
    if (projected_skills != .array or projected_mcp != .array or
        projected_skills.array.items.len != skills.len or
        projected_mcp.array.items.len != mcp_tools.len)
    {
        return .invalid;
    }

    for (projected_skills.array.items, skills) |projected_skill, skill| {
        if (!objectStringFieldsEqual(projected_skill, skill, "name", "location")) {
            return .invalid;
        }
    }
    for (projected_mcp.array.items, mcp_tools) |projected_tool, tool| {
        if (!objectStringFieldsEqual(projected_tool, tool, "name", "server")) {
            return .invalid;
        }
    }
    if (authentication_required) |expected| {
        const projected_auth = parsed.value.object.get("authentication_required") orelse
            return .authentication_identity_changed;
        if (!objectStringFieldEqual(projected_auth, expected, "server")) {
            return .authentication_identity_changed;
        }
    }
    return .valid;
}

fn objectStringFieldsEqual(
    actual: std.json.Value,
    expected: std.json.Value,
    first: []const u8,
    second: []const u8,
) bool {
    return objectStringFieldEqual(actual, expected, first) and
        objectStringFieldEqual(actual, expected, second);
}

fn objectStringFieldEqual(
    actual: std.json.Value,
    expected: std.json.Value,
    field: []const u8,
) bool {
    if (actual != .object or expected != .object) return false;
    const actual_value = actual.object.get(field) orelse return false;
    const expected_value = expected.object.get(field) orelse return false;
    return actual_value == .string and expected_value == .string and
        std.mem.eql(u8, actual_value.string, expected_value.string);
}

fn objectNonNegativeCount(value: std.json.Value, field: []const u8) usize {
    const candidate = value.object.get(field) orelse return 0;
    if (candidate != .integer or candidate.integer < 0) return 0;
    return std.math.cast(usize, candidate.integer) orelse 0;
}

test "find_tool decoder scopes to an exact server and rejects a missing or empty query" {
    const alloc = std.testing.allocator;
    const decoded = try decode(
        .{ .allocator = alloc },
        "{\"query\":\"list production monitors\",\"server\":\"datadog\"}",
    );
    switch (decoded) {
        .failure => |message| {
            defer alloc.free(message);
            return error.TestUnexpectedResult;
        },
        .input => |input| {
            defer input.deinit(alloc);
            const value = input.as(Input);
            try std.testing.expectEqualStrings("datadog", value.search.server.?);
            try std.testing.expectEqual(capability_retrieval.Kind.mcp, value.request().kind);
        },
    }
    const selected = try decode(
        .{ .allocator = alloc },
        "{\"name\":\"mcp_fs_read\"}",
    );
    switch (selected) {
        .failure => |message| {
            defer alloc.free(message);
            return error.TestUnexpectedResult;
        },
        .input => |input| {
            defer input.deinit(alloc);
            try std.testing.expectEqualStrings("mcp_fs_read", input.as(Input).select.name);
        },
    }
    try tool_dispatch.expectDecodeFailure(decode, "{}", "find_tool field \"query\" or \"name\" is required");
    try tool_dispatch.expectDecodeFailure(decode, "{\"query\":\"\"}", "find_tool field \"query\" must not be empty");
    try tool_dispatch.expectDecodeFailure(decode, "{\"name\":\"mcp_fs_read\",\"query\":\"read\"}", "find_tool field \"name\" cannot be combined with \"query\" or \"server\"");
}

test "find_tool combines bounded skill and MCP results" {
    const alloc = std.testing.allocator;
    const skills =
        "{\"skills\":[{\"name\":\"mail-helper\",\"description\":\"Send email\",\"location\":\"/skills/mail-helper\"}],\"count\":1,\"total_matches\":2,\"more_available\":true,\"next_cursor\":\"c1:s:1:1:1\"}";
    const mcp =
        "{\"tools\":[{\"name\":\"mcp_mail_send\",\"server\":\"mail\",\"description\":\"Send email\"}],\"count\":1,\"total_matches\":3,\"more_available\":true,\"next_cursor\":\"c1:m:1:1:1\",\"authentication_required\":{\"server\":\"TOKEN=runtime-auth-secret\",\"message\":\"authenticate\"}}";
    const output = try combineProjected(alloc, skills, mcp, 4096);
    defer alloc.free(output);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, output, .{});
    defer parsed.deinit();
    const skill_items = parsed.value.object.get("skills").?.array.items;
    const mcp_items = parsed.value.object.get("mcp_tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), skill_items.len);
    try std.testing.expectEqualStrings("mail-helper", skill_items[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(usize, 1), mcp_items.len);
    try std.testing.expectEqualStrings("mcp_mail_send", mcp_items[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 2), parsed.value.object.get("total_matches").?.object.get("skills").?.integer);
    try std.testing.expect(parsed.value.object.get("more_available") == null);
    try std.testing.expect(parsed.value.object.get("next_cursors") == null);
    try std.testing.expect(parsed.value.object.get("authentication_required") != null);
}

test "find_tool combined projection releases every allocation failure" {
    const Case = struct {
        fn run(alloc: Allocator) !void {
            const skills =
                "{\"skills\":[{\"name\":\"mail-helper\",\"description\":\"Send email\",\"location\":\"/skills/mail-helper\"}],\"count\":1,\"total_matches\":1,\"more_available\":false,\"next_cursor\":null}";
            const mcp =
                "{\"tools\":[{\"name\":\"mcp_mail_send\",\"server\":\"mail\",\"description\":\"Send email\"}],\"count\":1,\"total_matches\":1,\"more_available\":false,\"next_cursor\":null}";
            const output = try combineProjected(alloc, skills, mcp, 1024);
            alloc.free(output);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}
