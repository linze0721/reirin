const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const file_mutation_contract = @import("../../core/tooling/file_mutation_contract.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");

const Allocator = std.mem.Allocator;
const max_content_bytes: usize = 4 * 1024 * 1024;

/// Typed input for the built-in write_file tool.
pub const Input = struct {
    path: []u8,
    content: []u8,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        mem_utils.free(alloc, self.path);
        mem_utils.free(alloc, self.content);
    }
};

fn DecodedStringFields(comptime count: usize) type {
    return union(enum) {
        fields: [count][]u8,
        failure: []u8,
    };
}

/// Decodes a JSON object of required string fields into owned copies in
/// `names` order. Failure texts name `tool`. Shared with edit_file.
pub fn decodeStringFields(
    comptime tool: []const u8,
    comptime names: []const []const u8,
    alloc: Allocator,
    args_json: []const u8,
) tool_dispatch.DispatchError!DecodedStringFields(names.len) {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch {
        return .{ .failure = try mem_utils.dupe(alloc, tool ++ " arguments must be valid JSON") };
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .failure = try mem_utils.dupe(alloc, tool ++ " arguments must be an object") };
    }

    var values: [names.len][]const u8 = undefined;
    inline for (names, 0..) |name, index| {
        const value = parsed.value.object.get(name) orelse {
            return .{ .failure = try mem_utils.dupe(alloc, tool ++ " requires string field \"" ++ name ++ "\"") };
        };
        if (value != .string) {
            return .{ .failure = try mem_utils.dupe(alloc, tool ++ " field \"" ++ name ++ "\" must be a string") };
        }
        values[index] = value.string;
    }

    var owned: [names.len][]u8 = undefined;
    var initialized: usize = 0;
    errdefer for (owned[0..initialized]) |bytes| mem_utils.free(alloc, bytes);
    for (values, &owned) |value, *slot| {
        slot.* = try mem_utils.dupe(alloc, value);
        initialized += 1;
    }
    return .{ .fields = owned };
}

/// Applies the path limit and the 4 MiB per-field limit; `values` pairs with
/// `names`. Returns an owned failure text. Shared with edit_file.
pub fn validatePreparationLimits(
    comptime tool: []const u8,
    comptime names: []const []const u8,
    alloc: Allocator,
    path: []const u8,
    values: [names.len][]const u8,
) Allocator.Error!?[]u8 {
    if (path.len > std.Io.Dir.max_path_bytes) {
        return try mem_utils.dupe(alloc, "file mutation preparation failed: path exceeds the preparation limit");
    }
    inline for (names, 0..) |name, index| {
        if (values[index].len > max_content_bytes) {
            return try mem_utils.dupe(alloc, tool ++ " failed: " ++ name ++ " exceeds the 4 MiB preparation limit");
        }
    }
    return null;
}

/// Decodes write_file JSON into an owned Input released by ToolInput.deinit.
pub fn decode(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    const fields = switch (try decodeStringFields("write_file", &.{ "path", "content" }, ctx.allocator, args_json)) {
        .fields => |decoded| decoded,
        .failure => |reason| return .{ .failure = reason },
    };
    errdefer for (fields) |bytes| mem_utils.free(ctx.allocator, bytes);
    const input = try ctx.allocator.create(Input);
    input.* = .{ .path = fields[0], .content = fields[1] };
    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

pub fn takeFileMutationInput(
    tool_input: tool_dispatch.ToolInput,
    alloc: Allocator,
) file_mutation_contract.FileMutationInput {
    const input = tool_input.as(Input);
    const moved = file_mutation_contract.WriteInput{
        .path = input.path,
        .content = input.content,
    };
    alloc.destroy(input);
    return .{ .write = moved };
}

pub fn validate(
    ctx: tool_dispatch.DispatchContext,
    tool_input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!?[]u8 {
    const input = tool_input.as(Input);
    return validatePreparationLimits("write_file", &.{"content"}, ctx.allocator, input.path, .{input.content});
}

pub fn call(
    ctx: tool_dispatch.DispatchContext,
    _: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return .{ .failure = try ctx.allocator.dupe(
        u8,
        "write_file execution requires canonical tool runtime authorization",
    ) };
}

/// Reports that write_file mutates filesystem state.
pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return false;
}

/// Reports that write_file can destroy prior file content.
pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return true;
}

test "write_file decodes owned input and reports invalid argument shapes as failures" {
    const cases = [_]struct {
        json: []const u8,
        reason: []const u8,
    }{
        .{ .json = "{", .reason = "write_file arguments must be valid JSON" },
        .{ .json = "[]", .reason = "write_file arguments must be an object" },
        .{ .json = "{\"content\":\"x\"}", .reason = "write_file requires string field \"path\"" },
        .{ .json = "{\"path\":1,\"content\":\"x\"}", .reason = "write_file field \"path\" must be a string" },
        .{ .json = "{\"path\":\"/tmp/x\"}", .reason = "write_file requires string field \"content\"" },
        .{ .json = "{\"path\":\"/tmp/x\",\"content\":1}", .reason = "write_file field \"content\" must be a string" },
    };

    for (cases) |case| {
        const decoded = try decode(
            .{ .allocator = std.testing.allocator },
            case.json,
        );
        switch (decoded) {
            .failure => |reason| {
                defer std.testing.allocator.free(reason);
                try std.testing.expectEqualStrings(case.reason, reason);
            },
            .input => |input| {
                input.deinit(std.testing.allocator);
                return error.TestExpectedDecodeFailure;
            },
        }
    }

    const decoded = try decode(
        .{ .allocator = std.testing.allocator },
        "{\"path\":\"file.txt\",\"content\":\"hello\\n\"}",
    );
    const erased = switch (decoded) {
        .input => |input| input,
        .failure => |reason| {
            defer std.testing.allocator.free(reason);
            return error.TestExpectedDecodedInput;
        },
    };
    defer erased.deinit(std.testing.allocator);
    const input = erased.as(Input);
    try std.testing.expectEqualStrings("file.txt", input.path);
    try std.testing.expectEqualStrings("hello\n", input.content);
    try std.testing.expect(
        try validate(.{ .allocator = std.testing.allocator }, erased) == null,
    );
}

test "write_file validation enforces path and content preparation limits" {
    const alloc = std.testing.allocator;
    const oversized_path = try alloc.alloc(u8, std.Io.Dir.max_path_bytes + 1);
    defer alloc.free(oversized_path);
    @memset(oversized_path, 'p');
    const oversized_content = try alloc.alloc(u8, 4 * 1024 * 1024 + 1);
    defer alloc.free(oversized_content);
    @memset(oversized_content, 'x');

    const cases = [_]struct {
        input: Input,
        reason: []const u8,
    }{
        .{
            .input = .{
                .path = oversized_path,
                .content = @constCast("content"),
            },
            .reason = "file mutation preparation failed: path exceeds the preparation limit",
        },
        .{
            .input = .{
                .path = @constCast("file.txt"),
                .content = oversized_content,
            },
            .reason = "write_file failed: content exceeds the 4 MiB preparation limit",
        },
    };

    for (cases) |case| {
        var input = case.input;
        const erased = tool_dispatch.ToolInput{
            .ptr = &input,
            .deinit_fn = tool_dispatch.noopInputDeinit,
        };
        const reason = try validate(.{ .allocator = alloc }, erased) orelse
            return error.TestExpectedValidationFailure;
        defer alloc.free(reason);
        try std.testing.expectEqualStrings(case.reason, reason);
    }
}
