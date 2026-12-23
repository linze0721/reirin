//! Metadata-only projection of the known SessionSnapshot wire types. All text
//! and dynamic JSON borrow their source. The connection encoder remains the
//! single owner of localization, terminal sanitization and JSON serialization.
const std = @import("std");
const transcript = @import("transcript.zig");
const localized = @import("../i18n/localized_text.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Options = struct { emit_null_optional_fields: bool = true };

/// Allocate only object/array metadata in an arena. Every source string and
/// std.json.Value must remain valid until the writer has consumed the result.
/// Custom serializers are deliberately enumerated: a new one requires an
/// explicit wire-policy decision, not silent reflection of its private fields.
pub fn borrow(alloc: Allocator, source: anytype, options: Options) anyerror!Value {
    const T = @TypeOf(source);
    if (T == Value) return source;
    if (T == localized.LocalizedText) return borrowText(alloc, source, options);
    if (T == localized.Arg) return switch (source) {
        inline else => |value| try borrow(alloc, value, options),
    };
    return switch (@typeInfo(T)) {
        .null => .null,
        .bool => .{ .bool = source },
        .int, .comptime_int => if (std.math.cast(i64, source)) |number| .{ .integer = number } else .{ .number_string = try std.fmt.allocPrint(alloc, "{d}", .{source}) },
        .float, .comptime_float => if (std.math.isFinite(source)) .{ .float = source } else error.InvalidSnapshotPayload,
        .@"enum" => .{ .string = @tagName(source) },
        .optional => if (source) |value| try borrow(alloc, value, options) else .null,
        .pointer => |info| switch (info.size) {
            .one => if (@typeInfo(info.child) == .array and @typeInfo(info.child).array.child == u8) .{ .string = source[0..] } else try borrow(alloc, source.*, options),
            .slice => if (info.child == u8) .{ .string = source } else try borrowArray(alloc, source, options),
            else => @compileError("unsupported snapshot pointer " ++ @typeName(T)),
        },
        .array => |info| if (info.child == u8) @compileError("snapshot byte arrays must be borrowed as a slice or pointer") else try borrowArray(alloc, &source, options),
        .@"struct" => blk: {
            const optional_object = T == transcript.Block or T == transcript.UserImage or T == transcript.Usage or T == transcript.Status or T == transcript.StatusSegments or T == transcript.ServiceProgress or T == transcript.VisualAction or T == @import("interactions.zig").ResolvedQuestion or T == @import("engine/tool_call_presentation.zig").BlockPresentation or T == @import("engine/tool_call_presentation.zig").BlockPresentation.Process;
            if (@hasDecl(T, "jsonStringify") and !optional_object) @compileError("snapshot projection needs an explicit custom wire policy for " ++ @typeName(T));
            var object: std.json.ObjectMap = .empty;
            inline for (std.meta.fields(T)) |field| {
                // Raw tool input belongs only to block_detail, never snapshots.
                if (comptime T == transcript.Block and std.mem.eql(u8, field.name, "raw_input")) continue;
                // Runtime skips can't `continue` an inline loop; gate the put instead.
                const emit = if (comptime T == transcript.Block and std.mem.eql(u8, field.name, "visibility"))
                    source.kind == .notice
                else
                    true;
                if (emit) {
                    const value = @field(source, field.name);
                    if (@typeInfo(field.type) == .optional) {
                        if (value) |present| {
                            const wire_name = if (comptime T == transcript.Block and std.mem.eql(u8, field.name, "visual_state"))
                                "state"
                            else if (comptime T == transcript.Block and std.mem.eql(u8, field.name, "visual_error"))
                                "error"
                            else
                                field.name;
                            try object.put(alloc, wire_name, try borrow(alloc, present, options));
                        } else if (comptime T == transcript.Block and std.mem.eql(u8, field.name, "queued")) {
                            if (source.kind == .user) try object.put(alloc, field.name, .null);
                        } else if (!optional_object and options.emit_null_optional_fields) {
                            try object.put(alloc, field.name, .null);
                        }
                    } else try object.put(alloc, field.name, try borrow(alloc, value, options));
                }
            }
            break :blk .{ .object = object };
        },
        else => @compileError("unsupported snapshot value " ++ @typeName(T)),
    };
}

fn borrowArray(alloc: Allocator, source: anytype, options: Options) anyerror!Value {
    var array = std.json.Array.init(alloc);
    try array.ensureTotalCapacity(source.len);
    for (source) |value| array.appendAssumeCapacity(try borrow(alloc, value, options));
    return .{ .array = array };
}

fn borrowText(alloc: Allocator, source: localized.LocalizedText, options: Options) anyerror!Value {
    return switch (source) {
        .literal => |bytes| .{ .string = bytes },
        .catalog => |message| try borrow(alloc, .{ ._reirin_localized = .{ .catalog = @tagName(message.catalog), .id = message.id, .args = message.args } }, options),
        .concat => |parts| try borrow(alloc, .{ ._reirin_localized = .{ .parts = parts } }, options),
        .presentation => |pair| try borrow(alloc, .{ ._reirin_localized = .{ .display = pair[0], .terminal = pair[1] } }, options),
        .rows => |rows| blk: {
            // Same row shape as LocalizedText.jsonStringify: gaps carry only `gap`.
            var array = std.json.Array.init(alloc);
            try array.ensureTotalCapacity(rows.len);
            for (rows) |row| array.appendAssumeCapacity(if (row.gap)
                try borrow(alloc, .{ .gap = true }, options)
            else
                try borrow(alloc, .{ .label = row.label, .value = row.value }, options));
            break :blk try borrow(alloc, .{ ._reirin_localized = .{ .rows = Value{ .array = array } } }, options);
        },
    };
}

test "borrowed snapshot metadata matches canonical typed serialization in every locale" {
    const alloc = std.testing.allocator;
    const encode = @import("encode.zig");
    const text: localized.LocalizedText = .{ .concat = &.{ .{ .literal = "\x1b[31mThinking\x1b[0m " }, localized.text(.output, "activity_thinking") } };
    const blocks = [_]transcript.Block{
        .{ .block_id = "user", .kind = .user, .text = .{ .literal = "$review" }, .images = &.{.{ .blob_id = "image", .mime_type = "image/png", .size = 1, .image_id = 2 }}, .skills = &.{"review"}, .skill_tokens = &.{.{ .start = 0, .end = 7, .name = "review", .path = "/display/review/SKILL.md" }} },
        .{ .block_id = "assistant", .kind = .assistant, .text = text, .streaming = true },
        .{ .block_id = "tool", .kind = .tool, .title = localized.text(.tools, "ran"), .presentation = .{ .title = localized.text(.tools, "ran"), .summary = .{ .literal = "zig version" }, .terminal_action = .run, .command = "zig version", .process = .{ .kind = .exit_code, .code = 0 } }, .output = "output", .usage = .{ .input_tokens = 0 } },
        .{ .block_id = "question", .kind = .question_resolution, .turn_id = "1", .questions = &.{ .{ .prompt = .{ .literal = "Which runner?" }, .answers = &.{.{ .literal = "Bun" }} }, .{ .prompt = .{ .literal = "Password" }, .other_text = localized.text(.ui_transcript, "question_provided") } }, .cancelled = false },
    };
    const snapshot = .{ .blocks = &blocks, .status = transcript.Status{}, .usage = transcript.Usage{ .cost_usd = 0.5 }, .progress = transcript.Progress{}, .activity = &[_]transcript.Activity{.{ .id = "a", .kind = "tool", .title = text }} };
    const original = try std.json.Stringify.valueAlloc(alloc, snapshot, .{});
    defer alloc.free(original);
    const parsed = try std.json.parseFromSlice(Value, alloc, original, .{});
    defer parsed.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const projected = try borrow(arena.allocator(), snapshot, .{});
    for (std.meta.tags(@import("../i18n/i18n.zig").Locale)) |locale| {
        const expected = try encode.snapshot(alloc, parsed.value, locale);
        defer alloc.free(expected);
        const actual = try encode.snapshot(alloc, projected, locale);
        defer alloc.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "borrowed snapshot strings need metadata space only and raw input is absent" {
    const alloc = std.testing.allocator;
    const text = try alloc.alloc(u8, 10 * 1024 * 1024);
    defer alloc.free(text);
    @memset(text, 'x');
    var metadata: [16 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&metadata);
    const value = try borrow(fixed.allocator(), transcript.Block{ .block_id = "large", .kind = .assistant, .text = .{ .literal = text }, .raw_input = text }, .{});
    const projected = value.object.get("text").?.string;
    try std.testing.expectEqual(text.ptr, projected.ptr);
    try std.testing.expectEqual(text.len, projected.len);
    try std.testing.expect(!value.object.contains("raw_input"));
    try std.testing.expect(fixed.end_index < metadata.len);
}
