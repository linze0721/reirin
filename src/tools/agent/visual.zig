//! `visual`: create, update, patch, and close session visuals. Scene IR is
//! validated here; the host bridge owns the session `VisualStore`, transcript
//! blocks, persistence and blocking interactions. Without a host the tool
//! validates and reports a headless summary. Results stay concise: bound data
//! never echoes back into model context.

const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const io_mod = @import("../../core/shared/io.zig");
const result_store = @import("../../core/session/result_store.zig");
const command_replay_store = @import("../../core/session/command_replay_store.zig");
const session_child_store = @import("../../core/session/session_child_store.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const visual = @import("../../core/visual/root.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const schema = visual.schema;
const snapshot = visual.snapshot;

pub const Action = enum { create, update, patch, close };

const known_fields = [_][]const u8{ "action", "visual_id", "title", "summary", "placement", "mode", "scene", "state", "script", "tick_ms", "data_sources", "ops", "base_rev" };
const source_fields = [_][]const u8{ "name", "kind", "data", "path", "handle", "format", "max_bytes" };

pub const Input = struct {
    parsed: std.json.Parsed(Value),
    action: Action,
    visual_id: []const u8,

    pub fn deinit(self: *Input, _: Allocator) void {
        self.parsed.deinit();
    }

    fn args(self: *const Input) ObjectMap {
        return self.parsed.value.object;
    }

    fn string(self: *const Input, key: []const u8) ?[]const u8 {
        const value = self.args().get(key) orelse return null;
        return if (value == .string) value.string else null;
    }

    fn unsigned(self: *const Input, key: []const u8) ?u64 {
        const value = self.args().get(key) orelse return null;
        return if (value == .integer and value.integer >= 0) @intCast(value.integer) else null;
    }
};

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(Value, ctx.allocator, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(ctx.allocator, "visual arguments must be a JSON object", .{}),
    };
    errdefer parsed.deinit();
    if (parsed.value != .object) {
        parsed.deinit();
        return fail(ctx.allocator, "visual arguments must be a JSON object", .{});
    }
    if (try decodeFailure(ctx.allocator, parsed.value.object)) |reason| {
        parsed.deinit();
        return .{ .failure = reason };
    }
    if (parsed.value.object.getPtr("scene")) |scene_ptr| {
        try schema.normalizeScene(parsed.arena.allocator(), scene_ptr);
    }
    const obj = parsed.value.object;
    const input = try ctx.allocator.create(Input);
    input.* = .{
        .parsed = parsed,
        .action = std.meta.stringToEnum(Action, obj.get("action").?.string).?,
        .visual_id = obj.get("visual_id").?.string,
    };
    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

fn fail(alloc: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!tool_dispatch.DecodeResult {
    return .{ .failure = try std.fmt.allocPrint(alloc, fmt, args) };
}

fn decodeFailure(alloc: Allocator, obj: ObjectMap) Allocator.Error!?[]u8 {
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (!contains(&known_fields, entry.key_ptr.*)) return try std.fmt.allocPrint(alloc, "visual: unknown field \"{s}\"", .{entry.key_ptr.*});
    }
    const action_value = obj.get("action") orelse return try alloc.dupe(u8, "visual requires \"action\": create|update|patch|close");
    if (action_value != .string or std.meta.stringToEnum(Action, action_value.string) == null) return try alloc.dupe(u8, "visual \"action\" must be create|update|patch|close");
    const action = std.meta.stringToEnum(Action, action_value.string).?;
    const id = obj.get("visual_id") orelse return try alloc.dupe(u8, "visual requires string \"visual_id\"");
    if (id != .string or id.string.len == 0 or id.string.len > visual.store.max_id_bytes) return try std.fmt.allocPrint(alloc, "visual \"visual_id\" must be 1 to {d} bytes", .{visual.store.max_id_bytes});
    inline for (.{ "title", "summary", "script" }) |key| if (obj.get(key)) |value| {
        if (value != .string) return try alloc.dupe(u8, "visual \"" ++ key ++ "\" must be a string");
    };
    if (obj.get("placement")) |value| if (value != .string or schema.Placement.parse(value.string) == null) return try alloc.dupe(u8, "visual \"placement\" must be inline|inspector|fullscreen");
    if (obj.get("mode")) |value| if (value != .string or schema.Mode.parse(value.string) == null) return try alloc.dupe(u8, "visual \"mode\" must be passive|interactive|blocking");
    if (obj.get("scene")) |value| if (value != .object) return try alloc.dupe(u8, "visual \"scene\" must be a SceneNode object");
    if (obj.get("state")) |value| if (value != .object) return try alloc.dupe(u8, "visual \"state\" must be an object");
    inline for (.{ "tick_ms", "base_rev" }) |key| if (obj.get(key)) |value| {
        if (value != .integer or value.integer < 0) return try alloc.dupe(u8, "visual \"" ++ key ++ "\" must be a non-negative integer");
    };
    if (obj.get("data_sources")) |value| {
        if (action != .create) return try alloc.dupe(u8, "visual \"data_sources\" bind only on create");
        if (value != .array) return try alloc.dupe(u8, "visual \"data_sources\" must be an array");
        if (value.array.items.len > snapshot.max_sources) return try std.fmt.allocPrint(alloc, "visual binds at most {d} data_sources", .{snapshot.max_sources});
        for (value.array.items, 0..) |item, index| {
            if (try sourceFailure(alloc, item, index)) |reason| return reason;
        }
    }
    switch (action) {
        .create => {
            if (obj.get("title") == null) return try alloc.dupe(u8, "visual create requires \"title\"");
            if (obj.get("scene") == null and obj.get("script") == null) return try alloc.dupe(u8, "visual create requires \"scene\" or \"script\"");
        },
        .patch => {
            const ops = obj.get("ops") orelse return try alloc.dupe(u8, "visual patch requires \"ops\"");
            if (ops != .array or ops.array.items.len == 0) return try alloc.dupe(u8, "visual \"ops\" must be a non-empty array");
        },
        .update, .close => {},
    }
    if (action != .patch and obj.get("ops") != null) return try alloc.dupe(u8, "visual \"ops\" apply only to patch");
    return null;
}

fn sourceFailure(alloc: Allocator, item: Value, index: usize) Allocator.Error!?[]u8 {
    if (item != .object) return try std.fmt.allocPrint(alloc, "visual data_sources[{d}] must be an object", .{index});
    var it = item.object.iterator();
    while (it.next()) |entry| {
        if (!contains(&source_fields, entry.key_ptr.*)) return try std.fmt.allocPrint(alloc, "visual data_sources[{d}]: unknown field \"{s}\"", .{ index, entry.key_ptr.* });
    }
    const name = item.object.get("name") orelse return try std.fmt.allocPrint(alloc, "visual data_sources[{d}] requires string \"name\"", .{index});
    if (name != .string or name.string.len == 0 or name.string.len > 128) return try std.fmt.allocPrint(alloc, "visual data_sources[{d}].name must be 1 to 128 bytes", .{index});
    const kind = item.object.get("kind") orelse return try std.fmt.allocPrint(alloc, "visual data_sources[{d}] requires \"kind\": inline|file|tool_result", .{index});
    const source_kind = if (kind == .string) sourceKind(kind.string) else null;
    if (source_kind == null) return try std.fmt.allocPrint(alloc, "visual data_sources[{d}].kind must be inline|file|tool_result", .{index});
    if (item.object.get("format")) |format| if (format != .string or snapshot.Format.parse(format.string) == null) return try std.fmt.allocPrint(alloc, "visual data_sources[{d}].format must be jsonl|csv|lines|json", .{index});
    if (item.object.get("max_bytes")) |max| if (max != .integer or max.integer < 1) return try std.fmt.allocPrint(alloc, "visual data_sources[{d}].max_bytes must be a positive integer", .{index});
    const required: []const u8 = switch (source_kind.?) {
        .inline_data => "data",
        .file => "path",
        .tool_result => "handle",
    };
    const value = item.object.get(required) orelse return try std.fmt.allocPrint(alloc, "visual data_sources[{d}] requires \"{s}\"", .{ index, required });
    if (source_kind.? != .inline_data and (value != .string or value.string.len == 0)) return try std.fmt.allocPrint(alloc, "visual data_sources[{d}].{s} must be a non-empty string", .{ index, required });
    if (source_kind.? != .inline_data and item.object.get("format") == null) return try std.fmt.allocPrint(alloc, "visual data_sources[{d}] requires \"format\"", .{index});
    return null;
}

const SourceKind = enum {
    inline_data,
    file,
    tool_result,
};

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

fn sourceKind(text: []const u8) ?SourceKind {
    if (std.mem.eql(u8, text, "inline")) return .inline_data;
    if (std.mem.eql(u8, text, "file")) return .file;
    if (std.mem.eql(u8, text, "tool_result")) return .tool_result;
    return null;
}

/// Scene IR is validated before any host work, so malformed scenes never
/// reach the store or transcript.
pub fn validate(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    const input = erased.as(Input);
    const scene = input.args().get("scene") orelse return null;
    const diagnostic = try schema.validateScene(ctx.allocator, scene) orelse return null;
    defer diagnostic.deinit(ctx.allocator);
    return try diagnosticJson(ctx.allocator, input.visual_id, diagnostic.path, diagnostic.message);
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    if (ctx.cancel_flag) |flag| if (flag.load(.acquire)) return error.Cancelled;
    const bridge = ctx.visual_host orelse return headless(ctx, input);
    // The bridge borrows the slice for the call; snapshots move to the store.
    var sources: []visual.store.NamedSnapshot = &.{};
    defer if (sources.len != 0) ctx.allocator.free(sources);
    const request: tool_dispatch.VisualRequest = switch (input.action) {
        .create => blk: {
            sources = switch (try loadSources(ctx, bridge.allocator, input)) {
                .sources => |value| value,
                .failure => |reason| return .{ .failure = reason },
            };
            break :blk .{ .create = .{
                .visual_id = input.visual_id,
                .title = input.string("title").?,
                .summary = input.string("summary") orelse "",
                .placement = if (input.string("placement")) |p| schema.Placement.parse(p).? else .inline_card,
                .mode = if (input.string("mode")) |m| schema.Mode.parse(m).? else .passive,
                .scene = input.args().get("scene"),
                .state = input.args().get("state"),
                .script = input.string("script"),
                .tick_ms = input.unsigned("tick_ms"),
                .sources = sources,
            } };
        },
        .update => .{ .update = .{ .visual_id = input.visual_id, .params = .{
            .title = input.string("title"),
            .summary = input.string("summary"),
            .placement = if (input.string("placement")) |p| schema.Placement.parse(p).? else null,
            .mode = if (input.string("mode")) |m| schema.Mode.parse(m).? else null,
            .scene = input.args().get("scene"),
            .state = input.args().get("state"),
            .script = input.string("script"),
            .tick_ms = input.unsigned("tick_ms"),
            .base_rev = input.unsigned("base_rev"),
        } } },
        .patch => .{ .patch = .{ .visual_id = input.visual_id, .ops = input.args().get("ops").?, .base_rev = input.unsigned("base_rev") } },
        .close => .{ .close = input.visual_id },
    };
    const outcome = bridge.execute_fn(bridge.context, ctx, request) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return error.Cancelled,
        else => return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "visual {s} failed ({s})", .{ @tagName(input.action), @errorName(err) }) },
    };
    return switch (outcome) {
        .rejected => |diag| {
            defer ctx.allocator.free(diag.path);
            defer ctx.allocator.free(diag.message);
            return .{ .failure = try diagnosticJson(ctx.allocator, input.visual_id, diag.path, diag.message) };
        },
        .ok => |ok| {
            defer ctx.allocator.free(ok.summary);
            defer if (ok.interaction_response) |json| ctx.allocator.free(json);
            return .{ .success = try resultJson(ctx.allocator, input.visual_id, ok.state_rev, ok.summary, ok.interaction_response) };
        },
    };
}

/// Without a host surface the scene is still validated and its sources are
/// still loaded under read policy, then summarized.
fn headless(ctx: tool_dispatch.DispatchContext, input: *Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (input.action == .create) {
        const sources = switch (try loadSources(ctx, ctx.allocator, input)) {
            .sources => |value| value,
            .failure => |reason| return .{ .failure = reason },
        };
        defer {
            for (sources) |source| source.snapshot.destroy(ctx.allocator);
            ctx.allocator.free(sources);
        }
    }
    const summary = input.string("summary") orelse "";
    return .{ .success = try std.fmt.allocPrint(
        ctx.allocator,
        "<visual ok=\"true\" mode=\"headless\" id=\"{s}\">\n{s}\n</visual>",
        .{ input.visual_id, summary },
    ) };
}

fn resultJson(alloc: Allocator, visual_id: []const u8, state_rev: u64, summary: []const u8, interaction_response: ?[]const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    out.writer.print("<visual ok=\"true\" id=\"{s}\" rev=\"{d}\">\n{s}", .{ visual_id, state_rev, summary }) catch return error.OutOfMemory;
    if (interaction_response) |resp| {
        if (resp.len > 0) {
            out.writer.print("\n<interaction_response>{s}</interaction_response>", .{resp}) catch return error.OutOfMemory;
        }
    }
    out.writer.writeAll("\n</visual>") catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn diagnosticJson(alloc: Allocator, visual_id: []const u8, path: []const u8, message: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "<tool_error type=\"visual_rejected\" tool=\"visual\" id=\"{s}\" path=\"{s}\">\n{s}\n</tool_error>",
        .{ visual_id, path, message },
    );
}

const LoadedSources = union(enum) {
    /// Slice owned by the dispatch allocator; snapshots by the requested allocator.
    sources: []visual.store.NamedSnapshot,
    failure: []u8,
};

fn loadSources(ctx: tool_dispatch.DispatchContext, gpa: Allocator, input: *Input) tool_dispatch.DispatchError!LoadedSources {
    const list = if (input.args().get("data_sources")) |value| value.array.items else &[_]Value{};
    const sources = try ctx.allocator.alloc(visual.store.NamedSnapshot, list.len);
    var loaded: usize = 0;
    errdefer {
        for (sources[0..loaded]) |source| source.snapshot.destroy(gpa);
        ctx.allocator.free(sources);
    }
    for (list) |item| {
        const name = item.object.get("name").?.string;
        switch (try loadSource(ctx, gpa, name, item.object)) {
            .snapshot => |snap| {
                sources[loaded] = .{ .alias = name, .snapshot = snap };
                loaded += 1;
            },
            .failure => |reason| {
                for (sources[0..loaded]) |source| source.snapshot.destroy(gpa);
                ctx.allocator.free(sources);
                return .{ .failure = reason };
            },
        }
    }
    return .{ .sources = sources };
}

const LoadedSource = union(enum) {
    snapshot: *snapshot.DataSnapshot,
    failure: []u8,
};

fn loadSource(ctx: tool_dispatch.DispatchContext, gpa: Allocator, name: []const u8, item: ObjectMap) tool_dispatch.DispatchError!LoadedSource {
    const kind = sourceKind(item.get("kind").?.string).?;
    const format: ?snapshot.Format = if (item.get("format")) |f| snapshot.Format.parse(f.string).? else null;
    const cap: usize = if (item.get("max_bytes")) |max| @min(@as(usize, @intCast(max.integer)), snapshot.max_snapshot_bytes) else snapshot.max_snapshot_bytes;
    switch (kind) {
        .inline_data => {
            const data = item.get("data").?;
            if (data == .string) return parseBytes(ctx.allocator, gpa, name, format orelse .json, data.string);
            const snap = snapshot.DataSnapshot.fromValue(gpa, data) catch |err| return parseFailure(ctx.allocator, name, err);
            return .{ .snapshot = snap };
        },
        .file => {
            const path = item.get("path").?.string;
            const resolved = try resolvePath(ctx.allocator, ctx.workspace_root, path);
            defer ctx.allocator.free(resolved);
            const allowed = ctx.authorizeRead(ctx.allocator, resolved) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => false,
            };
            if (!allowed) return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "visual data source \"{s}\": permission denied reading {s}; read policy does not allow this file", .{ name, path }) };
            var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), resolved, .no_follow) catch |err| {
                return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "visual data source \"{s}\": cannot open {s} ({s})", .{ name, path, @errorName(err) }) };
            };
            defer file.close(io_mod.getIo());
            const bytes = io_mod.readFileToEnd(ctx.allocator, &file, cap + 1) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "visual data source \"{s}\": cannot read {s} ({s})", .{ name, path, @errorName(err) }) },
            };
            defer ctx.allocator.free(bytes);
            if (bytes.len > cap) return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "visual data source \"{s}\": {s} exceeds {d} bytes", .{ name, path, cap }) };
            return parseBytes(ctx.allocator, gpa, name, format.?, bytes);
        },
        .tool_result => {
            const handle = try normalizeHandle(ctx.allocator, item.get("handle").?.string);
            defer ctx.allocator.free(handle);
            const bytes = readToolResult(ctx, handle, cap + 1) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "visual data source \"{s}\": cannot read tool result {s} ({s})", .{ name, handle, @errorName(err) }) },
            };
            defer ctx.allocator.free(bytes);
            if (bytes.len > cap) return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "visual data source \"{s}\": tool result {s} exceeds {d} bytes", .{ name, handle, cap }) };
            return parseBytes(ctx.allocator, gpa, name, format.?, bytes);
        },
    }
}

fn parseBytes(alloc: Allocator, gpa: Allocator, name: []const u8, format: snapshot.Format, bytes: []const u8) Allocator.Error!LoadedSource {
    const snap = snapshot.DataSnapshot.parse(gpa, format, bytes) catch |err| return parseFailure(alloc, name, err);
    return .{ .snapshot = snap };
}

fn parseFailure(alloc: Allocator, name: []const u8, err: snapshot.ParseError) Allocator.Error!LoadedSource {
    const reason = switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SnapshotTooLarge => "data exceeds 16 MiB",
        error.TooManyRows => "data exceeds 200000 rows",
        error.TooManyColumns => "data exceeds 256 columns",
        error.InvalidData => "data does not match its format",
    };
    return .{ .failure = try std.fmt.allocPrint(alloc, "visual data source \"{s}\": {s}", .{ name, reason }) };
}

fn resolvePath(alloc: Allocator, workspace_root: []const u8, path: []const u8) Allocator.Error![]u8 {
    if (std.fs.path.isAbsolute(path) or workspace_root.len == 0) return std.fs.path.resolve(alloc, &.{path});
    return std.fs.path.resolve(alloc, &.{ workspace_root, path });
}

/// Matches `read_tool_result`: trimmed, and bare `result-` handles gain `.txt`.
fn normalizeHandle(alloc: Allocator, handle: []const u8) Allocator.Error![]u8 {
    const trimmed = std.mem.trim(u8, handle, " \t\r\n");
    const suffix = if (std.mem.startsWith(u8, trimmed, "result-") and std.mem.findScalar(u8, trimmed, '.') == null) ".txt" else "";
    return std.mem.concat(alloc, u8, &.{ trimmed, suffix });
}

fn readToolResult(ctx: tool_dispatch.DispatchContext, handle: []const u8, limit: usize) ![]u8 {
    if (handle.len == 0 or result_store.isImageHandle(handle)) return error.InvalidHandle;
    if (ctx.session_child_capability) |capability| {
        return readStored(ctx.allocator, capability, handle, limit) catch |err| switch (err) {
            error.ResultHandleNotFound => {
                const page = try command_replay_store.agentPageManaged(ctx.allocator, capability, handle, 1, limit);
                return page.text;
            },
            else => return err,
        };
    }
    if (ctx.ephemeral_command_replay) |store| {
        const page = try command_replay_store.agentPageEphemeral(ctx.allocator, store, handle, 1, limit);
        return page.text;
    }
    const dir = ctx.tool_result_dir orelse return error.ToolResultStoreUnavailable;
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(ctx.allocator, dir, .tool_results, .read_only);
    defer capability.deinit();
    return readStored(ctx.allocator, &capability, handle, limit);
}

fn readStored(alloc: Allocator, capability: *session_child_store.SessionChildCapability, handle: []const u8, limit: usize) ![]u8 {
    var reader = try result_store.openReaderManaged(alloc, capability, handle);
    defer reader.deinit();
    return reader.readPage(alloc, 0, limit);
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

const testing = std.testing;

fn decodeInput(ctx: tool_dispatch.DispatchContext, json: []const u8) !tool_dispatch.ToolInput {
    return switch (try decode(ctx, json)) {
        .input => |input| input,
        .failure => |reason| {
            defer ctx.allocator.free(reason);
            std.debug.print("unexpected decode failure: {s}\n", .{reason});
            return error.TestUnexpectedDecodeFailure;
        },
    };
}

test "visual decode rejects malformed actions, fields and data sources" {
    const cases = [_]struct { json: []const u8, reason: []const u8 }{
        .{ .json = "[]", .reason = "visual arguments must be a JSON object" },
        .{ .json = "{\"visual_id\":\"a\"}", .reason = "visual requires \"action\": create|update|patch|close" },
        .{ .json = "{\"action\":\"draw\",\"visual_id\":\"a\"}", .reason = "visual \"action\" must be create|update|patch|close" },
        .{ .json = "{\"action\":\"close\",\"visual_id\":\"\"}", .reason = "visual \"visual_id\" must be 1 to 128 bytes" },
        .{ .json = "{\"action\":\"close\",\"visual_id\":\"a\",\"colour\":1}", .reason = "visual: unknown field \"colour\"" },
        .{ .json = "{\"action\":\"create\",\"visual_id\":\"a\",\"scene\":{\"type\":\"text\",\"text\":\"x\"}}", .reason = "visual create requires \"title\"" },
        .{ .json = "{\"action\":\"create\",\"visual_id\":\"a\",\"title\":\"t\"}", .reason = "visual create requires \"scene\" or \"script\"" },
        .{ .json = "{\"action\":\"patch\",\"visual_id\":\"a\",\"ops\":[]}", .reason = "visual \"ops\" must be a non-empty array" },
        .{ .json = "{\"action\":\"update\",\"visual_id\":\"a\",\"mode\":\"modal\"}", .reason = "visual \"mode\" must be passive|interactive|blocking" },
        .{ .json = "{\"action\":\"update\",\"visual_id\":\"a\",\"data_sources\":[]}", .reason = "visual \"data_sources\" bind only on create" },
        .{ .json = "{\"action\":\"create\",\"visual_id\":\"a\",\"title\":\"t\",\"script\":\"x\",\"data_sources\":[{\"name\":\"d\",\"kind\":\"file\",\"path\":\"a.csv\"}]}", .reason = "visual data_sources[0] requires \"format\"" },
        .{ .json = "{\"action\":\"create\",\"visual_id\":\"a\",\"title\":\"t\",\"script\":\"x\",\"data_sources\":[{\"name\":\"d\",\"kind\":\"web\"}]}", .reason = "visual data_sources[0].kind must be inline|file|tool_result" },
    };
    for (cases) |case| try tool_dispatch.expectDecodeFailure(decode, case.json, case.reason);
}

test "visual validate reports the first scene diagnostic as structured JSON" {
    const alloc = testing.allocator;
    const input = try decodeInput(.{ .allocator = alloc }, "{\"action\":\"create\",\"visual_id\":\"v\",\"title\":\"t\",\"scene\":{\"type\":\"text\",\"text\":\"hi\",\"tone\":\"#ff0000\"}}");
    defer input.deinit(alloc);
    const reason = (try validate(.{ .allocator = alloc }, input)) orelse return error.TestExpectedDiagnostic;
    defer alloc.free(reason);
    try testing.expect(std.mem.startsWith(u8, reason, "<tool_error type=\"visual_rejected\" tool=\"visual\" id=\"v\" path=\"$"));
    try testing.expect(std.mem.endsWith(u8, reason, "\n</tool_error>"));
}

test "visual headless create validates and summarizes inline data without echoing rows" {
    const alloc = testing.allocator;
    const builtin_tools = @import("../../builtins/tools.zig");
    const result = try tool_dispatch.dispatchToolCall(.{ .allocator = alloc }, builtin_tools.registry, .{
        .id = "v1",
        .name = "visual",
        .arguments_json = "{\"action\":\"create\",\"visual_id\":\"counts\",\"title\":\"Counts\",\"summary\":\"3 days\",\"scene\":{\"type\":\"table\",\"source\":\"days\",\"columns\":[{\"key\":\"day\",\"label\":\"Day\"}]},\"data_sources\":[{\"name\":\"days\",\"kind\":\"inline\",\"data\":[{\"day\":\"mon-secret-row\"},{\"day\":\"tue\"}]}]}",
    });
    defer result.deinit(alloc);
    try testing.expectEqual(tool_dispatch.DispatchResult.Status.success, result.status);
    try testing.expectEqualStrings("<visual ok=\"true\" mode=\"headless\" id=\"counts\">\n3 days\n</visual>", result.body);
}

const AuthorityFake = struct {
    allow: bool,
    calls: usize = 0,

    fn authorize(raw: *anyopaque, _: Allocator, _: []const u8) anyerror!bool {
        const self: *AuthorityFake = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return self.allow;
    }
};

test "visual file sources require read authorization before opening" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "rows.csv", .data = "name,count\na,1\nb,2\n" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const json = "{\"action\":\"create\",\"visual_id\":\"f\",\"title\":\"F\",\"scene\":{\"type\":\"text\",\"text\":\"rows\"},\"data_sources\":[{\"name\":\"rows\",\"kind\":\"file\",\"path\":\"rows.csv\",\"format\":\"csv\"}]}";
    for ([_]bool{ false, true }) |allow| {
        var fake: AuthorityFake = .{ .allow = allow };
        const ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .workspace_root = root, .read_authority = .{ .context = &fake, .authorize_fn = AuthorityFake.authorize } };
        const input = try decodeInput(ctx, json);
        defer input.deinit(alloc);
        const result = try call(ctx, input);
        defer result.deinit(alloc);
        try testing.expectEqual(@as(usize, 1), fake.calls);
        switch (result) {
            .failure => |body| {
                try testing.expect(!allow);
                try testing.expect(std.mem.find(u8, body, "permission denied") != null);
            },
            .success => try testing.expect(allow),
            .rich => return error.TestUnexpectedResult,
        }
    }
    // Absent authority is never permission.
    const input = try decodeInput(.{ .allocator = alloc }, json);
    defer input.deinit(alloc);
    const denied = try call(.{ .allocator = alloc, .workspace_root = root }, input);
    defer denied.deinit(alloc);
    try testing.expect(denied == .failure);
}

const BridgeFake = struct {
    action: ?std.meta.Tag(tool_dispatch.VisualRequest) = null,
    rows: usize = 0,
    aliases: usize = 0,
    reject: bool = false,

    fn execute(raw: *anyopaque, ctx: tool_dispatch.DispatchContext, request: tool_dispatch.VisualRequest) anyerror!tool_dispatch.VisualOutcome {
        const self: *BridgeFake = @ptrCast(@alignCast(raw));
        self.action = request;
        if (request == .create) for (request.create.sources) |source| {
            self.aliases += 1;
            self.rows += source.snapshot.rows.len;
            source.snapshot.destroy(testing.allocator);
        };
        if (self.reject) return .{ .rejected = .{ .path = try ctx.allocator.dupe(u8, "$.ops[0]"), .message = try ctx.allocator.dupe(u8, "no node has id \"x\"") } };
        return .{ .ok = .{ .state_rev = 2, .summary = try ctx.allocator.dupe(u8, "ok"), .interaction_response = if (request == .create) try ctx.allocator.dupe(u8, "{\"action_id\":\"go\"}") else null } };
    }
};

test "visual hosted create binds tool_result sources and returns a concise result" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const handle = try result_store.storeLargeResult(alloc, dir, "call-1", "shell", "{\"n\":1}\n{\"n\":2}\n{\"n\":3}\n");
    defer alloc.free(handle);
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const json = try std.fmt.allocPrint(arena_state.allocator(), "{{\"action\":\"create\",\"visual_id\":\"r\",\"title\":\"R\",\"mode\":\"blocking\",\"scene\":{{\"type\":\"text\",\"text\":\"rows\"}},\"data_sources\":[{{\"name\":\"rows\",\"kind\":\"tool_result\",\"handle\":\"{s}\",\"format\":\"jsonl\"}}]}}", .{handle});
    var fake: BridgeFake = .{};
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .tool_result_dir = dir, .visual_host = .{ .context = &fake, .allocator = alloc, .execute_fn = BridgeFake.execute } };
    const input = try decodeInput(ctx, json);
    defer input.deinit(alloc);
    const result = try call(ctx, input);
    defer result.deinit(alloc);
    try testing.expectEqualStrings("<visual ok=\"true\" id=\"r\" rev=\"2\">\nok\n<interaction_response>{\"action_id\":\"go\"}</interaction_response>\n</visual>", result.success);
    try testing.expectEqual(@as(usize, 1), fake.aliases);
    try testing.expectEqual(@as(usize, 3), fake.rows);

    fake.reject = true;
    const patch = try decodeInput(ctx, "{\"action\":\"patch\",\"visual_id\":\"r\",\"ops\":[{\"op\":\"remove_node\",\"node_id\":\"x\"}]}");
    defer patch.deinit(alloc);
    const rejected = try call(ctx, patch);
    defer rejected.deinit(alloc);
    try testing.expectEqual(std.meta.Tag(tool_dispatch.VisualRequest).patch, fake.action.?);
    try testing.expectEqualStrings("<tool_error type=\"visual_rejected\" tool=\"visual\" id=\"r\" path=\"$.ops[0]\">\nno node has id \"x\"\n</tool_error>", rejected.failure);
}
