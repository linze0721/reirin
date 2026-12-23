const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const usage_report = @import("usage_report.zig");

const Allocator = std.mem.Allocator;

pub fn write(
    writer: *std.Io.Writer,
    fact: usage_report.GenerationFact,
) !void {
    try writer.writeAll("{\"id\":");
    try std.json.Stringify.value(fact.id, .{}, writer);
    try writer.print(",\"created_at_ms\":{d},\"model\":", .{fact.created_at_ms});
    try std.json.Stringify.value(fact.model, .{}, writer);
    try writer.print(
        ",\"input_tokens\":{d},\"output_tokens\":{d},\"cache_read_tokens\":{d},\"cache_write_tokens\":{d},\"reasoning_tokens\":",
        .{
            fact.input_tokens,
            fact.output_tokens,
            fact.cache_read_tokens,
            fact.cache_write_tokens,
        },
    );
    if (fact.reasoning_tokens) |reasoning| {
        try writer.print("{d}", .{reasoning});
    } else {
        try writer.writeAll("null");
    }
    try writer.print(
        ",\"billable_web_search_calls\":{d},\"total_cost\":",
        .{fact.billable_web_search_calls},
    );
    if (fact.total_cost) |cost| {
        try writer.print("{d}", .{cost});
    } else {
        try writer.writeAll("null");
    }
    // Omitted for billed facts so exact records keep their original shape.
    if (fact.estimated) try writer.writeAll(",\"estimated\":true");
    try writeFeatureOrigin(writer, fact.feature_origin);
    try writer.writeByte('}');
}

pub fn parse(
    alloc: Allocator,
    value: std.json.Value,
) (Allocator.Error || error{InvalidGenerationFact})!usage_report.GenerationFact {
    if (value != .object) return error.InvalidGenerationFact;
    const estimated_value = value.object.get("estimated");
    const expected_fields: usize = 8 +
        @as(usize, @intFromBool(value.object.contains("total_cost"))) +
        @as(usize, @intFromBool(value.object.contains("billable_web_search_calls"))) +
        @as(usize, @intFromBool(estimated_value != null)) +
        @as(usize, @intFromBool(value.object.contains("feature_origin")));
    if (value.object.count() != expected_fields) return error.InvalidGenerationFact;
    const estimated = if (estimated_value) |field| switch (field) {
        .bool => |flag| flag,
        else => return error.InvalidGenerationFact,
    } else false;
    const id_value = value.object.get("id") orelse
        return error.InvalidGenerationFact;
    const model_value = value.object.get("model") orelse
        return error.InvalidGenerationFact;
    const reasoning_value = value.object.get("reasoning_tokens") orelse
        return error.InvalidGenerationFact;
    if (id_value != .string or model_value != .string) {
        return error.InvalidGenerationFact;
    }
    const id = try mem_utils.dupe(alloc, id_value.string);
    errdefer mem_utils.free(alloc, id);
    const model = try mem_utils.dupe(alloc, model_value.string);
    errdefer mem_utils.free(alloc, model);
    const fact = usage_report.GenerationFact{
        .id = id,
        .created_at_ms = try parseI64(value.object.get("created_at_ms")),
        .model = model,
        .input_tokens = try parseU64(value.object.get("input_tokens")),
        .output_tokens = try parseU64(value.object.get("output_tokens")),
        .cache_read_tokens = try parseU64(
            value.object.get("cache_read_tokens"),
        ),
        .cache_write_tokens = try parseU64(
            value.object.get("cache_write_tokens"),
        ),
        .reasoning_tokens = if (reasoning_value == .null)
            null
        else
            try parseU64(reasoning_value),
        .billable_web_search_calls = if (value.object.get(
            "billable_web_search_calls",
        )) |field|
            try parseU64(field)
        else
            0,
        .total_cost = try parseCost(value.object.get("total_cost")),
        .estimated = estimated,
        .feature_origin = try parseFeatureOrigin(value.object.get("feature_origin")),
    };
    try usage_report.validateFact(fact);
    return fact;
}

pub fn writeFeatureOrigin(writer: *std.Io.Writer, feature_origin: usage_report.FeatureOrigin) !void {
    if (feature_origin == .general) return;
    try writer.writeAll(",\"feature_origin\":");
    try std.json.Stringify.value(@tagName(feature_origin), .{}, writer);
}

pub fn parseFeatureOrigin(value: ?std.json.Value) error{InvalidGenerationFact}!usage_report.FeatureOrigin {
    const field = value orelse return .general;
    if (field != .string) return error.InvalidGenerationFact;
    return parseOriginName(field.string);
}

pub fn parseOriginName(name: []const u8) error{InvalidGenerationFact}!usage_report.FeatureOrigin {
    if (std.mem.eql(u8, name, "supervision")) return .general;
    return std.meta.stringToEnum(usage_report.FeatureOrigin, name) orelse error.InvalidGenerationFact;
}
fn parseU64(
    value: ?std.json.Value,
) error{InvalidGenerationFact}!u64 {
    const actual = value orelse return error.InvalidGenerationFact;
    return switch (actual) {
        .integer => |number| if (number >= 0)
            @intCast(number)
        else
            error.InvalidGenerationFact,
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch
            error.InvalidGenerationFact,
        else => error.InvalidGenerationFact,
    };
}

fn parseI64(value: ?std.json.Value) error{InvalidGenerationFact}!i64 {
    const number = try parseU64(value);
    return std.math.cast(i64, number) orelse error.InvalidGenerationFact;
}

fn parseCost(value: ?std.json.Value) error{InvalidGenerationFact}!?f64 {
    const actual = value orelse return null;
    if (actual == .null) return null;
    const number: f64 = switch (actual) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch
            return error.InvalidGenerationFact,
        else => return error.InvalidGenerationFact,
    };
    if (!std.math.isFinite(number) or number < 0) {
        return error.InvalidGenerationFact;
    }
    return number;
}

test "generation fact codec preserves billed estimated attributed and unknown costs" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        cost: ?f64,
        estimated: bool = false,
        origin: usage_report.FeatureOrigin = .general,
    }{
        .{ .cost = 0.25 },
        .{ .cost = 0.125, .origin = .planner },
        .{ .cost = 0.25, .estimated = true, .origin = .planner },
        .{ .cost = null },
    };
    for (cases) |case| {
        const expected = usage_report.GenerationFact{
            .id = @constCast("gen_01ARZ3NDEKTSV4RRFFQ69G5FAV"),
            .created_at_ms = 42,
            .model = @constCast("provider/model"),
            .input_tokens = 8,
            .output_tokens = 3,
            .cache_read_tokens = 2,
            .cache_write_tokens = 1,
            .reasoning_tokens = null,
            .billable_web_search_calls = 4,
            .total_cost = case.cost,
            .estimated = case.estimated,
            .feature_origin = case.origin,
        };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try write(&encoded.writer, expected);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        var decoded = try parse(alloc, parsed.value);
        defer decoded.deinit(alloc);
        try std.testing.expect(usage_report.GenerationFact.eql(expected, decoded));
        try std.testing.expect(!parsed.value.object.contains("request_count"));
        try std.testing.expectEqual(case.estimated, parsed.value.object.contains("estimated"));
        try std.testing.expectEqual(case.origin != .general, parsed.value.object.contains("feature_origin"));
        if (case.cost == null) {
            try std.testing.expect(parsed.value.object.get("total_cost").? == .null);
            try std.testing.expect(parsed.value.object.swapRemove("total_cost"));
            var absent = try parse(alloc, parsed.value);
            defer absent.deinit(alloc);
            try std.testing.expect(usage_report.GenerationFact.eql(expected, absent));
        }
    }
}

test "generation fact codec rejects malformed cost attribution and token fields" {
    const alloc = std.testing.allocator;
    const fixture =
        \\{"id":"gen_01ARZ3NDEKTSV4RRFFQ69G5FAV","created_at_ms":42,"model":"provider/model","input_tokens":8,"output_tokens":3,"cache_read_tokens":2,"cache_write_tokens":1,"reasoning_tokens":null,"total_cost":0.25}
    ;
    const cases = [_]struct { field: []const u8, value: std.json.Value }{
        .{ .field = "estimated", .value = .{ .string = "yes" } },
        .{ .field = "total_cost", .value = .{ .string = "unknown" } },
        .{ .field = "total_cost", .value = .{ .float = -0.25 } },
        .{ .field = "feature_origin", .value = .{ .string = "unrecognized" } },
        .{ .field = "feature_origin", .value = .{ .bool = true } },
        .{ .field = "input_tokens", .value = .{ .integer = -1 } },
        .{ .field = "cache_read_tokens", .value = .{ .integer = 9 } },
        .{ .field = "reasoning_tokens", .value = .{ .integer = 4 } },
        .{ .field = "created_at_ms", .value = .{ .number_string = "9223372036854775808" } },
        .{ .field = "unexpected", .value = .null },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, fixture, .{});
        defer parsed.deinit();
        try parsed.value.object.put(parsed.arena.allocator(), case.field, case.value);
        try std.testing.expectError(error.InvalidGenerationFact, parse(alloc, parsed.value));
    }
}

test "codec preserves historical numeric costs without optional fields" {
    const alloc = std.testing.allocator;
    const prefix =
        \\{"id":"gen_01ARZ3NDEKTSV4RRFFQ69G5FAV","created_at_ms":42,"model":"provider/model","input_tokens":8,"output_tokens":3,"cache_read_tokens":2,"cache_write_tokens":1,"reasoning_tokens":null,"total_cost":
    ;
    for ([_][]const u8{ "0", "2", "0.25" }, [_]f64{ 0, 2, 0.25 }) |cost_text, cost| {
        const json = try std.fmt.allocPrint(alloc, "{s}{s}}}", .{ prefix, cost_text });
        defer alloc.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        var decoded = try parse(alloc, parsed.value);
        defer decoded.deinit(alloc);
        try std.testing.expectEqual(cost, decoded.total_cost.?);
        try std.testing.expectEqual(@as(u64, 0), decoded.billable_web_search_calls);
        try std.testing.expectEqual(@as(u64, 2), decoded.cache_read_tokens);
        try std.testing.expectEqual(@as(u64, 1), decoded.cache_write_tokens);
        try std.testing.expect(!decoded.estimated);
        try std.testing.expectEqual(usage_report.FeatureOrigin.general, decoded.feature_origin);
    }
}
