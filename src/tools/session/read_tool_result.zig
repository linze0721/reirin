const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const result_store = @import("../../core/session/result_store.zig");
const command_replay_store = @import("../../core/session/command_replay_store.zig");
const session_child_store = @import("../../core/session/session_child_store.zig");
const io_mod = @import("../../core/shared/io.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const code_result_schema = @import("../../core/tooling/code_result_schema.zig");

const Allocator = std.mem.Allocator;

const HandleNormalization = struct {
    trimmed: []const u8,
    suffix: []const u8,
};

pub const Input = struct {
    handle: []u8,
    selector: union(enum) {
        range: struct {
            start_byte: usize = 1,
            byte_count: usize = result_store.read_default_bytes,
        },
        query: []u8,
    } = .{ .range = .{} },

    pub fn deinit(self: *Input, alloc: Allocator) void {
        mem_utils.free(alloc, self.handle);
        switch (self.selector) {
            .range => {},
            .query => |query| mem_utils.free(alloc, query),
        }
    }
};

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{}) catch {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_tool_result arguments must be valid JSON") };
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_tool_result arguments must be an object") };
    }
    const args = if (parsed.value.object.get("request")) |request| blk: {
        if (request != .object) {
            return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_tool_result field \"request\" must be an object") };
        }
        break :blk request.object;
    } else parsed.value.object;
    const handle_value = args.get("handle") orelse {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_tool_result requires string field \"handle\"") };
    };
    if (handle_value != .string) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_tool_result field \"handle\" must be a string") };
    }

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{ .handle = try mem_utils.dupe(ctx.allocator, handle_value.string) };
    errdefer input.deinit(ctx.allocator);

    if (args.get("start_byte")) |value| {
        const start_byte = parsePositiveInteger(value) orelse {
            return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_tool_result field \"start_byte\" must be a positive integer") };
        };
        input.selector.range.start_byte = @intCast(start_byte);
    }
    if (args.get("byte_count")) |value| {
        const byte_count = parsePositiveInteger(value) orelse {
            return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_tool_result field \"byte_count\" must be a positive integer") };
        };
        input.selector.range.byte_count = @intCast(@min(byte_count, result_store.read_max_bytes));
    }
    if (args.get("query")) |value| {
        if (value != .string) {
            return .{ .failure = try mem_utils.dupe(ctx.allocator, "read_tool_result field \"query\" must be a string") };
        }
        if (value.string.len > 0) {
            input.selector = .{ .query = try mem_utils.dupe(ctx.allocator, value.string) };
        }
    }

    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

fn parsePositiveInteger(value: std.json.Value) ?i64 {
    if (value != .integer or value.integer < 1) return null;
    return value.integer;
}

fn classifyHandleNormalization(handle: []const u8) HandleNormalization {
    const trimmed = std.mem.trim(u8, handle, " \t\r\n");
    const suffix = if ((std.mem.startsWith(u8, trimmed, "result-") or result_store.isImageHandle(trimmed)) and
        std.mem.findScalar(u8, trimmed, '.') == null)
        ".txt"
    else
        "";
    return .{ .trimmed = trimmed, .suffix = suffix };
}

pub fn validate(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    const input = erased.as(Input);
    const normalization = classifyHandleNormalization(input.handle);
    if (normalization.trimmed.len == 0) return try mem_utils.dupe(ctx.allocator, "read_tool_result field \"handle\" must not be empty");
    if (normalization.suffix.len > 0 or !std.mem.eql(u8, input.handle, normalization.trimmed)) {
        const owned = try std.mem.concat(ctx.allocator, u8, &.{ normalization.trimmed, normalization.suffix });
        mem_utils.free(ctx.allocator, input.handle);
        input.handle = owned;
    }
    return null;
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    if (result_store.isImageHandle(input.handle)) {
        const capability = ctx.session_child_capability orelse return .{
            .failure = try mem_utils.dupe(ctx.allocator, "No active session image store is available."),
        };
        if (input.selector == .query or input.selector.range.start_byte != 1) return .{
            .failure = try mem_utils.dupe(ctx.allocator, "Stored images are read as complete images. Use the handle without a query or byte offset."),
        };
        const images = result_store.loadToolImages(ctx.allocator, capability, input.handle) catch |err| return .{
            .failure = try formatReadFailure(ctx.allocator, input.handle, err),
        };
        errdefer @import("../../core/shared/types.zig").freeToolImages(ctx.allocator, images);
        return .{ .rich = .{
            .text = try mem_utils.dupe(ctx.allocator, "Stored tool images attached to this result. They are sent to the model with your next request when this model accepts image input; when they cannot be sent, that request notes why and what to do instead."),
            .images = images,
            .is_error = false,
        } };
    }
    if (ctx.session_child_capability == null and
        ctx.ephemeral_command_replay == null and
        ctx.tool_result_dir == null)
    {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "No active session tool-result store is available.") };
    }

    const output = readOutput(ctx, input) catch |err| {
        return .{ .failure = try formatReadFailure(ctx.allocator, input.handle, err) };
    };
    errdefer if (output.code_result) |value| mem_utils.free(ctx.allocator, value);
    if (output.code_result) |value| tool_dispatch.reportToolResultMemory(ctx, .{ .code_result = value });
    return .{ .success = output.text };
}

/// The model-visible text, plus the code-mode result for structured callers.
const ReadOutput = struct {
    text: []u8,
    code_result: ?[]u8 = null,
};

/// A stored page or query result before it is formatted for either caller.
const Found = union(enum) {
    page: result_store.Page,
    matches: result_store.Matches,
    command_page: command_replay_store.AgentPage,
    command_matches: command_replay_store.AgentMatches,

    fn deinit(self: Found, alloc: Allocator) void {
        switch (self) {
            inline else => |value| value.deinit(alloc),
        }
    }
};

fn readOutput(ctx: tool_dispatch.DispatchContext, input: *Input) !ReadOutput {
    const found = try readFound(ctx, input);
    defer found.deinit(ctx.allocator);
    var canonical_short_buf: [32]u8 = undefined;
    const display_handle: []const u8 = if (command_replay_store.extractShortOrdinal(input.handle)) |ord|
        std.fmt.bufPrint(&canonical_short_buf, "c{d}", .{ord}) catch command_replay_store.displayReplayHandle(input.handle)
    else
        command_replay_store.displayReplayHandle(input.handle);
    const text = try switch (found) {
        .page => |page| result_store.formatPage(ctx.allocator, input.handle, page),
        .matches => |matches| result_store.formatMatches(ctx.allocator, input.handle, matches),
        .command_page => |page| command_replay_store.formatAgentPage(ctx.allocator, display_handle, page),
        .command_matches => |matches| command_replay_store.formatAgentMatches(ctx.allocator, display_handle, matches),
    };
    errdefer mem_utils.free(ctx.allocator, text);
    if (!ctx.structured_result) return .{ .text = text };
    return .{ .text = text, .code_result = try codeResult(ctx.allocator, display_handle, found) };
}

const PageCodeResult = struct {
    handle: []const u8,
    start_byte: usize,
    end_byte: usize,
    total_bytes: usize,
    text: []const u8,
    truncated: bool,
};
const QueryCodeResult = struct {
    handle: []const u8,
    query: []const u8,
    match_count: usize,
    text: []const u8,
    truncated: bool,
};

pub const code_result_shape = "request byte range " ++ code_result_schema.describe(PageCodeResult, .{}) ++
    " | request.query " ++ code_result_schema.describe(QueryCodeResult, .{}) ++ " | image handle str";

/// Code-mode result: the raw page or matching lines without the
/// `<stored_result_page>` wrapper. A page is truncated when bytes remain after it.
fn codeResult(alloc: Allocator, handle: []const u8, found: Found) Allocator.Error![]u8 {
    return switch (found) {
        inline .page, .command_page => |page| std.json.Stringify.valueAlloc(alloc, PageCodeResult{
            .handle = handle,
            .start_byte = page.start_byte,
            .end_byte = page.end_byte,
            .total_bytes = page.total_bytes,
            .text = page.text,
            .truncated = page.end_byte < page.total_bytes,
        }, .{}),
        inline .matches, .command_matches => |matches| std.json.Stringify.valueAlloc(alloc, QueryCodeResult{
            .handle = handle,
            .query = matches.query,
            .match_count = matches.match_count,
            .text = matches.text,
            .truncated = matches.truncated,
        }, .{}),
    };
}

fn readFound(ctx: tool_dispatch.DispatchContext, input: *Input) !Found {
    if (ctx.session_child_capability) |capability| {
        if (command_replay_store.extractShortOrdinal(input.handle) != null) {
            return switch (input.selector) {
                .query => |query| .{ .command_matches = try command_replay_store.agentMatchesManaged(
                    ctx.allocator,
                    capability,
                    input.handle,
                    query,
                    result_store.read_max_bytes,
                ) },
                .range => |range| .{ .command_page = try command_replay_store.agentPageManaged(
                    ctx.allocator,
                    capability,
                    input.handle,
                    range.start_byte,
                    range.byte_count,
                ) },
            };
        }
        const ordinary: anyerror!Found = switch (input.selector) {
            .query => |query| if (result_store.searchMatchesManaged(ctx.allocator, capability, input.handle, query)) |value| .{ .matches = value } else |err| err,
            .range => |range| if (result_store.readPageManaged(ctx.allocator, capability, input.handle, range.start_byte, range.byte_count)) |value| .{ .page = value } else |err| err,
        };
        return ordinary catch |err| switch (err) {
            error.ResultHandleNotFound => switch (input.selector) {
                .query => |query| .{ .command_matches = try command_replay_store.agentMatchesManaged(
                    ctx.allocator,
                    capability,
                    input.handle,
                    query,
                    result_store.read_max_bytes,
                ) },
                .range => |range| .{ .command_page = try command_replay_store.agentPageManaged(
                    ctx.allocator,
                    capability,
                    input.handle,
                    range.start_byte,
                    range.byte_count,
                ) },
            },
            else => return err,
        };
    }

    if (ctx.ephemeral_command_replay) |store| {
        const ephemeral: anyerror!Found = switch (input.selector) {
            .query => |query| if (command_replay_store.agentMatchesEphemeral(
                ctx.allocator,
                store,
                input.handle,
                query,
                result_store.read_max_bytes,
            )) |value| .{ .command_matches = value } else |err| err,
            .range => |range| if (command_replay_store.agentPageEphemeral(
                ctx.allocator,
                store,
                input.handle,
                range.start_byte,
                range.byte_count,
            )) |value| .{ .command_page = value } else |err| err,
        };
        if (ephemeral) |value| {
            return value;
        } else |err| {
            if (err != error.ResultHandleNotFound or ctx.tool_result_dir == null) return err;
        }
    }

    const result_dir = ctx.tool_result_dir orelse return error.ResultHandleNotFound;
    var capability = session_child_store.SessionChildCapability.initLegacyRoute(
        ctx.allocator,
        result_dir,
        .tool_results,
        .read_only,
    ) catch |err| switch (err) {
        error.FileNotFound => return error.ResultHandleNotFound,
        else => return err,
    };
    defer capability.deinit();
    return switch (input.selector) {
        .query => |query| .{ .matches = try result_store.searchMatchesManaged(ctx.allocator, &capability, input.handle, query) },
        .range => |range| .{ .page = try result_store.readPageManaged(ctx.allocator, &capability, input.handle, range.start_byte, range.byte_count) },
    };
}

fn formatReadFailure(alloc: Allocator, handle: []const u8, err: anyerror) ![]u8 {
    if (err == error.ResultHandleNotFound) {
        return std.fmt.allocPrint(
            alloc,
            "read_tool_result failed for handle {s}: ResultHandleNotFound. No exact match exists in the active tool-result store; handles are session-scoped and must be copied exactly from the tool result preview.",
            .{handle},
        );
    }
    return std.fmt.allocPrint(alloc, "read_tool_result failed for handle {s}: {s}", .{ handle, @errorName(err) });
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

test "read_tool_result decodes range and query selectors across request shapes" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { json: []const u8, query: ?[]const u8 = null }{
        .{ .json = "{\"handle\":\"h.txt\",\"start_byte\":2,\"byte_count\":9}" },
        .{ .json = "{\"request\":{\"handle\":\"h.txt\",\"start_byte\":2,\"byte_count\":9}}" },
        .{ .json = "{\"handle\":\"h.txt\",\"start_byte\":2,\"byte_count\":9,\"query\":\"\"}" },
        .{ .json = "{\"handle\":\"h.txt\",\"query\":\"needle\"}", .query = "needle" },
        .{ .json = "{\"request\":{\"handle\":\"h.txt\",\"query\":\"needle\"}}", .query = "needle" },
    };
    for (cases) |case| {
        const input = switch (try decode(.{ .allocator = alloc }, case.json)) {
            .input => |value| value,
            .failure => |reason| {
                defer alloc.free(reason);
                return error.TestUnexpectedDecodeFailure;
            },
        };
        defer input.deinit(alloc);
        const typed = input.as(Input);
        try std.testing.expectEqualStrings("h.txt", typed.handle);
        if (case.query) |query| {
            try std.testing.expect(typed.selector == .query);
            try std.testing.expectEqualStrings(query, typed.selector.query);
        } else {
            try std.testing.expect(typed.selector == .range);
            try std.testing.expectEqual(@as(usize, 2), typed.selector.range.start_byte);
            try std.testing.expectEqual(@as(usize, 9), typed.selector.range.byte_count);
        }
    }
}

test "read_tool_result admission restores only omitted stored-result suffixes" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        arguments_json: []const u8,
        expected_handle: []const u8,
    }{
        .{
            .arguments_json = "{\"handle\":\"result-web_fetch-1705079ba6e278c4-553514ccf082aeb9\"}",
            .expected_handle = "result-web_fetch-1705079ba6e278c4-553514ccf082aeb9.txt",
        },
        .{
            .arguments_json = "{\"handle\":\"result-web_fetch-1705079ba6e278c4-553514ccf082aeb9.txt\"}",
            .expected_handle = "result-web_fetch-1705079ba6e278c4-553514ccf082aeb9.txt",
        },
        .{
            .arguments_json = "{\"handle\":\"reirin-command-replay-canonical.bin\"}",
            .expected_handle = "reirin-command-replay-canonical.bin",
        },
        .{
            .arguments_json = "{\"handle\":\"unknown-dogfood-handle\"}",
            .expected_handle = "unknown-dogfood-handle",
        },
    };

    for (cases) |case| {
        const decoded = try decode(.{ .allocator = alloc }, case.arguments_json);
        const input = switch (decoded) {
            .input => |value| value,
            .failure => return error.TestUnexpectedDecodeFailure,
        };
        defer input.deinit(alloc);
        if (try validate(.{ .allocator = alloc }, input)) |failure| {
            defer alloc.free(failure);
            return error.TestUnexpectedDecodeFailure;
        }
        try std.testing.expectEqualStrings(case.expected_handle, input.as(Input).handle);
    }
}

test "read_tool_result rejects path escapes and unknown handles in both stores" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "results", io_mod.private_dir_permissions);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "secret.txt", .data = "OUTSIDE_STORE_SECRET" });
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "results");
    defer alloc.free(dir);
    const absolute = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "secret.txt");
    defer alloc.free(absolute);
    var session_dir = try tmp.dir.openDir(std.testing.io, "results", .{ .iterate = true, .follow_symlinks = false });
    defer session_dir.close(std.testing.io);
    var capability = try session_child_store.SessionChildCapability.initForTesting(alloc, session_dir, dir, .read_only, .{});
    defer capability.deinit();
    const contexts = [_]tool_dispatch.DispatchContext{
        .{ .allocator = alloc, .tool_result_dir = dir },
        .{ .allocator = alloc, .session_child_capability = &capability },
    };
    for (contexts) |ctx| {
        for ([_][]const u8{ "../secret.txt", "nested/../../secret.txt", "..\\secret.txt", absolute }) |handle| {
            for ([_]bool{ false, true }) |search| {
                const json = try std.json.Stringify.valueAlloc(alloc, .{ .handle = handle, .query = if (search) "OUTSIDE_STORE_SECRET" else "" }, .{});
                defer alloc.free(json);
                const input = switch (try decode(ctx, json)) {
                    .input => |value| value,
                    .failure => |reason| {
                        defer alloc.free(reason);
                        return error.TestUnexpectedDecodeFailure;
                    },
                };
                defer input.deinit(alloc);
                const result = try call(ctx, input);
                defer result.deinit(alloc);
                const expected = try std.fmt.allocPrint(alloc, "read_tool_result failed for handle {s}: InvalidHandle", .{handle});
                defer alloc.free(expected);
                try std.testing.expect(result == .failure);
                try std.testing.expectEqualStrings(expected, result.failure);
                try std.testing.expect(std.mem.find(u8, result.failure, "OUTSIDE_STORE_SECRET") == null);
            }
        }

        const unknown = switch (try decode(ctx, "{\"handle\":\"unknown-dogfood-handle\",\"start_byte\":1,\"byte_count\":64}")) {
            .input => |value| value,
            .failure => |reason| {
                defer alloc.free(reason);
                return error.TestUnexpectedDecodeFailure;
            },
        };
        defer unknown.deinit(alloc);
        const missing = try call(ctx, unknown);
        defer missing.deinit(alloc);
        try std.testing.expect(missing == .failure);
        try std.testing.expectEqualStrings(
            "read_tool_result failed for handle unknown-dogfood-handle: ResultHandleNotFound. No exact match exists in the active tool-result store; handles are session-scoped and must be copied exactly from the tool result preview.",
            missing.failure,
        );
    }
}

test "read_tool_result pages and searches saved command replay handles" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try command_replay_store.Capture.create(arena, 64 * 1024, &capability);
    try capture.appendAcceptedRequired(arena, .stdout, "TOKEN=secret-value\nneedle tail\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    var page_input = Input{
        .handle = try alloc.dupe(u8, descriptor.handle),
        .selector = .{ .range = .{
            .start_byte = 1,
            .byte_count = 4096,
        } },
    };
    defer page_input.deinit(alloc);
    const page_output = try readOutput(.{
        .allocator = alloc,
        .session_child_capability = &capability,
        .structured_result = true,
    }, &page_input);
    defer alloc.free(page_output.code_result.?);
    const page = page_output.text;
    defer alloc.free(page);
    const expected_page = try std.fmt.allocPrint(
        alloc,
        "<command_output handle=\"{s}\" start_byte=\"1\" end_byte=\"31\" total_bytes=\"31\">\nTOKEN=secret-value\nneedle tail\n</command_output>",
        .{descriptor.handle},
    );
    defer alloc.free(expected_page);
    try std.testing.expectEqualStrings(expected_page, page);
    try std.testing.expect(std.mem.find(u8, page, "[stdout]") == null);
    try std.testing.expect(std.mem.find(u8, page, "[redacted]") == null);
    const page_json = try std.fmt.allocPrint(
        alloc,
        "{{\"handle\":\"{s}\",\"start_byte\":1,\"end_byte\":31,\"total_bytes\":31,\"text\":\"TOKEN=secret-value\\nneedle tail\\n\",\"truncated\":false}}",
        .{descriptor.handle},
    );
    defer alloc.free(page_json);
    try std.testing.expectEqualStrings(page_json, page_output.code_result.?);

    var query_input = Input{
        .handle = try alloc.dupe(u8, descriptor.handle),
        .selector = .{ .query = try alloc.dupe(u8, "needle") },
    };
    defer query_input.deinit(alloc);
    const query_output = try readOutput(.{
        .allocator = alloc,
        .session_child_capability = &capability,
    }, &query_input);
    try std.testing.expect(query_output.code_result == null);
    const query = query_output.text;
    defer alloc.free(query);
    const expected_query = try std.fmt.allocPrint(
        alloc,
        "<command_output_query handle=\"{s}\">\nquery: \"needle\"\n1 TOKEN=secret-value\n2 needle tail\n</command_output_query>",
        .{descriptor.handle},
    );
    defer alloc.free(expected_query);
    try std.testing.expectEqualStrings(expected_query, query);
}

fn callJson(ctx: tool_dispatch.DispatchContext, args_json: []const u8) !tool_dispatch.DispatchResult {
    const tool = tool_dispatch.Tool{
        .name = "read_tool_result",
        .description = "test",
        .model_schema = .{ .name = "read_tool_result", .description = "test" },
        .executor_kind = .read_tool_result,
        .decode = decode,
        .validate = validate,
        .call = call,
        .reads_only_fn = readsOnly,
        .irreversible_fn = isIrreversible,
    };
    var call_ctx = ctx;
    call_ctx.permission_mode = .auto;
    return tool_dispatch.dispatchToolCall(call_ctx, .{ .tools = &.{tool} }, .{ .id = "r", .name = "read_tool_result", .arguments_json = args_json });
}

test "read_tool_result reports a raw code_result page and query only for structured callers" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const handle = try result_store.storeLargeResult(alloc, dir, "call", "web_search", "alpha\nneedle one\nbeta\n");
    defer alloc.free(handle);

    const Case = struct { structured: bool, args: []const u8, expected: ?[]const u8 };
    const cases = [_]Case{
        .{ .structured = false, .args = "{{\"handle\":\"{s}\"}}", .expected = null },
        // A whole read is not truncated; its text has no <stored_result_page> wrapper.
        .{ .structured = true, .args = "{{\"request\":{{\"handle\":\"{s}\"}}}}", .expected = "{{\"handle\":\"{s}\",\"start_byte\":1,\"end_byte\":22,\"total_bytes\":22,\"text\":\"alpha\\nneedle one\\nbeta\\n\",\"truncated\":false}}" },
        // A partial page is truncated: bytes remain after end_byte.
        .{ .structured = true, .args = "{{\"handle\":\"{s}\",\"start_byte\":7,\"byte_count\":6}}", .expected = "{{\"handle\":\"{s}\",\"start_byte\":7,\"end_byte\":12,\"total_bytes\":22,\"text\":\"needle\",\"truncated\":true}}" },
        .{ .structured = true, .args = "{{\"handle\":\"{s}\",\"query\":\"needle\"}}", .expected = "{{\"handle\":\"{s}\",\"query\":\"needle\",\"match_count\":1,\"text\":\"1 alpha\\n2 needle one\\n3 beta\\n\",\"truncated\":false}}" },
        .{ .structured = true, .args = "{{\"handle\":\"{s}\",\"query\":\"absent\"}}", .expected = "{{\"handle\":\"{s}\",\"query\":\"absent\",\"match_count\":0,\"text\":\"\",\"truncated\":false}}" },
    };
    inline for (cases) |case| {
        const args = try std.fmt.allocPrint(alloc, case.args, .{handle});
        defer alloc.free(args);
        const result = try callJson(.{ .allocator = alloc, .tool_result_dir = dir, .structured_result = case.structured }, args);
        defer result.deinit(alloc);
        try std.testing.expectEqual(tool_dispatch.DispatchResult.Status.success, result.status);
        // The display text is unchanged whether or not the caller is structured.
        const expected_prefix = if (std.mem.find(u8, case.args, "\"query\"") != null) "<tool_result_query" else "<stored_result_page";
        try std.testing.expect(std.mem.startsWith(u8, result.body, expected_prefix));
        const code_result = if (result.tool_result_memory) |memory| memory.code_result else null;
        if (case.expected) |expected_format| {
            const expected = try std.fmt.allocPrint(alloc, expected_format, .{handle});
            defer alloc.free(expected);
            try std.testing.expectEqualStrings(expected, code_result.?);
        } else {
            try std.testing.expect(code_result == null);
        }
    }
}
