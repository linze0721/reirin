const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const file_mutation_contract = @import("../../core/tooling/file_mutation_contract.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");

const Allocator = std.mem.Allocator;

const Input = file_mutation_contract.EditInput;
const EditHunk = file_mutation_contract.EditHunk;
pub const max_edit_hunks = file_mutation_contract.max_edit_hunks;
const max_edit_bytes: usize = 4 * 1024 * 1024;

const BorrowedHunk = struct {
    old_string: []const u8,
    new_string: []const u8,
};

/// Decodes edit_file JSON into an owned Input released by ToolInput.deinit.
pub fn decode(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    const alloc = ctx.allocator;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return decodeFailure(alloc, "edit_file arguments must be valid JSON"),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return decodeFailure(alloc, "edit_file arguments must be an object");

    const object = parsed.value.object;
    const path = object.get("path") orelse return decodeFailure(alloc, "edit_file requires string field \"path\"");
    if (path != .string) return decodeFailure(alloc, "edit_file field \"path\" must be a string");

    var batch: ?[]const std.json.Value = null;
    if (object.get("edits")) |value| {
        if (object.contains("old_string") or object.contains("new_string")) {
            return decodeFailure(alloc, "edit_file cannot combine edits with top-level old_string or new_string");
        }
        if (value != .array) return decodeFailure(alloc, "edit_file field \"edits\" must be an array");
        const items = value.array.items;
        if (items.len == 0 or items.len > max_edit_hunks) {
            return decodeFailure(alloc, "edit_file requires between 1 and 64 edits");
        }
        batch = items;
    }

    var hunks: [max_edit_hunks]BorrowedHunk = undefined;
    const count = if (batch) |items| items.len else 1;
    var remaining = max_edit_bytes;
    for (hunks[0..count], 0..) |*hunk, i| {
        const fields = if (batch) |items| blk: {
            if (items[i] != .object) return decodeFailure(alloc, "edit_file edits must contain only objects");
            break :blk items[i].object;
        } else object;
        const old_string = fields.get("old_string") orelse return decodeFailure(alloc, "edit_file requires string field \"old_string\" in each edit");
        if (old_string != .string) return decodeFailure(alloc, "edit_file field \"old_string\" must be a string");
        const new_string = fields.get("new_string") orelse return decodeFailure(alloc, "edit_file requires string field \"new_string\" in each edit");
        if (new_string != .string) return decodeFailure(alloc, "edit_file field \"new_string\" must be a string");
        for ([_][]const u8{ old_string.string, new_string.string }) |value| {
            if (value.len > remaining) return decodeFailure(alloc, "edit_file failed: combined old_string and new_string bytes exceed the 4 MiB preparation limit");
            remaining -= value.len;
        }
        hunk.* = .{ .old_string = old_string.string, .new_string = new_string.string };
    }

    const input = try alloc.create(Input);
    errdefer alloc.destroy(input);
    const owned_path = try mem_utils.dupe(alloc, path.string);
    errdefer mem_utils.free(alloc, owned_path);

    input.* = .{ .path = owned_path, .hunks = if (batch != null) blk: {
        const owned_hunks = try alloc.alloc(EditHunk, count);
        errdefer alloc.free(owned_hunks);
        var initialized: usize = 0;
        errdefer for (owned_hunks[0..initialized]) |hunk| {
            mem_utils.free(alloc, hunk.old_string);
            mem_utils.free(alloc, hunk.new_string);
        };
        for (hunks[0..count], owned_hunks) |hunk, *owned| {
            owned.* = try dupeHunk(alloc, hunk);
            initialized += 1;
        }
        break :blk .{ .batch = owned_hunks };
    } else .{ .single = try dupeHunk(alloc, hunks[0]) } };
    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

fn decodeFailure(alloc: Allocator, reason: []const u8) Allocator.Error!tool_dispatch.DecodeResult {
    return .{ .failure = try mem_utils.dupe(alloc, reason) };
}

fn dupeHunk(alloc: Allocator, hunk: BorrowedHunk) Allocator.Error!EditHunk {
    const old_string = try mem_utils.dupe(alloc, hunk.old_string);
    errdefer mem_utils.free(alloc, old_string);
    return .{ .old_string = old_string, .new_string = try mem_utils.dupe(alloc, hunk.new_string) };
}

pub fn takeFileMutationInput(
    tool_input: tool_dispatch.ToolInput,
    alloc: Allocator,
) file_mutation_contract.FileMutationInput {
    const input = tool_input.as(Input);
    const moved = input.*;
    alloc.destroy(input);
    return .{ .edit = moved };
}

pub fn validate(
    ctx: tool_dispatch.DispatchContext,
    tool_input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!?[]u8 {
    const input = tool_input.as(Input);
    if (input.path.len > std.Io.Dir.max_path_bytes) {
        return try mem_utils.dupe(ctx.allocator, "file mutation preparation failed: path exceeds the preparation limit");
    }
    return null;
}

pub fn call(
    ctx: tool_dispatch.DispatchContext,
    _: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return .{ .failure = try ctx.allocator.dupe(
        u8,
        "edit_file execution requires canonical tool runtime authorization",
    ) };
}

/// Reports that edit_file mutates filesystem state.
pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return false;
}

/// Reports that edit_file can destroy prior file content.
pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return true;
}

test "edit_file decodes owned input and reports invalid argument shapes as failures" {
    const cases = [_][]const u8{
        "{\"old_string\":\"a\",\"new_string\":\"b\"}",
        "{\"path\":\"/tmp/x\",\"new_string\":\"b\"}",
        "{\"path\":\"/tmp/x\",\"old_string\":\"a\",\"new_string\":1}",
    };

    for (cases) |case| {
        const decoded = try decode(
            .{ .allocator = std.testing.allocator },
            case,
        );
        switch (decoded) {
            .failure => |reason| std.testing.allocator.free(reason),
            .input => |input| {
                input.deinit(std.testing.allocator);
                return error.TestExpectedDecodeFailure;
            },
        }
    }

    const decoded = try decode(
        .{ .allocator = std.testing.allocator },
        "{\"path\":\"file.txt\",\"old_string\":\"old\",\"new_string\":\"new\"}",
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
    try std.testing.expectEqualStrings("old", input.hunks.single.old_string);
    try std.testing.expectEqualStrings("new", input.hunks.single.new_string);
    try std.testing.expect(
        try validate(.{ .allocator = std.testing.allocator }, erased) == null,
    );
}

test "edit_file rejects mixed, empty, oversized, and malformed edit batches" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { json: []const u8, reason: []const u8 }{
        .{ .json = "{\"path\":\"file.txt\",\"old_string\":\"x\",\"new_string\":\"y\",\"edits\":[]}", .reason = "cannot combine edits" },
        .{ .json = "{\"path\":\"file.txt\",\"new_string\":null,\"edits\":[]}", .reason = "cannot combine edits" },
        .{ .json = "{\"path\":\"file.txt\",\"edits\":[]}", .reason = "between 1 and 64 edits" },
        .{ .json = "{\"path\":\"file.txt\",\"edits\":[" ++ ("{}," ** 64) ++ "{}]}", .reason = "between 1 and 64 edits" },
        .{ .json = "{\"path\":\"file.txt\",\"edits\":{}}", .reason = "must be an array" },
        .{ .json = "{\"path\":\"file.txt\",\"edits\":[42]}", .reason = "only objects" },
        .{ .json = "{\"path\":\"file.txt\",\"edits\":[{\"old_string\":\"x\",\"new_string\":1}]}", .reason = "must be a string" },
    };
    for (cases) |case| {
        const decoded = try decode(.{ .allocator = alloc }, case.json);
        switch (decoded) {
            .failure => |reason| {
                defer alloc.free(reason);
                try std.testing.expect(std.mem.find(u8, reason, case.reason) != null);
            },
            .input => |input| {
                input.deinit(alloc);
                return error.TestExpectedDecodeFailure;
            },
        }
    }
}

test "edit_file enforces the combined 4 MiB preparation limit across hunks" {
    const alloc = std.testing.allocator;
    const part = try alloc.alloc(u8, 2 * 1024 * 1024);
    defer alloc.free(part);
    @memset(part, 'x');
    const args = try std.fmt.allocPrint(
        alloc,
        "{{\"path\":\"file.txt\",\"edits\":[{{\"old_string\":\"{s}\",\"new_string\":\"\"}},{{\"old_string\":\"a\",\"new_string\":\"{s}\"}}]}}",
        .{ part, part },
    );
    defer alloc.free(args);
    switch (try decode(.{ .allocator = alloc }, args)) {
        .failure => |reason| {
            defer alloc.free(reason);
            try std.testing.expect(std.mem.find(u8, reason, "4 MiB preparation limit") != null);
        },
        .input => |input| {
            input.deinit(alloc);
            return error.TestExpectedDecodeFailure;
        },
    }
}
