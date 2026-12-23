const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");

const description_max_bytes: usize = 8192;
pub const truncation_marker = "... [truncated]";

pub const JsonType = enum {
    /// An unconstrained JSON value; serialized without a type restriction.
    any,
    string,
    integer,
    number,
    boolean,
    object,
    array,
};

const no_u32_bound = std.math.maxInt(u32);
const no_u64_bound = std.math.maxInt(u64);

const PropertyShape = union(enum) {
    enum_values: []const []const u8,
    object: *const ObjectSchema,
    array_values: struct {
        json_type: JsonType,
        enum_values: []const []const u8 = &.{},
    },
    array_objects: *const ObjectSchema,
    array_items: *const Property,
};

const PropertyBounds = struct {
    min_length: u32 = no_u32_bound,
    max_length: u32 = no_u32_bound,
    minimum: u64 = no_u64_bound,
    maximum: u64 = no_u64_bound,
    min_items: u32 = no_u32_bound,
    max_items: u32 = no_u32_bound,
};

const no_property_bounds = PropertyBounds{};

const NullableMetadata = struct {
    description: []const u8 = "",
};

pub const Property = struct {
    name: []const u8,
    description: []const u8 = "",
    shape: ?*const PropertyShape = null,
    bounds: ?*const PropertyBounds = null,
    nullable: ?*const NullableMetadata = null,
    json_type: JsonType,
};

pub const ObjectSchema = struct {
    properties: []const Property = &.{},
    required: []const []const u8 = &.{},
    additional_properties: ?bool = null,
    min_properties: u32 = no_u32_bound,
    max_properties: u32 = no_u32_bound,
    one_of: []const ObjectSchema = &.{},
};

pub const FunctionSchema = struct {
    name: []const u8,
    description: []const u8,
    input_schema: ObjectSchema = .{},
    /// Code-action prompt only; not part of the provider's input schema.
    code_result_shape: ?[]const u8 = null,
};

pub fn isSingleRequiredObjectUnionField(
    schema: ObjectSchema,
    field_name: []const u8,
) bool {
    if (schema.properties.len != 1 or schema.required.len != 1 or
        schema.additional_properties != false or
        !std.mem.eql(u8, schema.properties[0].name, field_name) or
        !std.mem.eql(u8, schema.required[0], field_name))
    {
        return false;
    }
    const shape = schema.properties[0].shape orelse return false;
    return switch (shape.*) {
        .object => |object| object.one_of.len > 0,
        else => false,
    };
}

fn cappedDescriptionAlloc(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    if (text.len <= description_max_bytes) return mem_utils.dupe(alloc, text);

    const prefix_len = description_max_bytes - truncation_marker.len;
    var out = try alloc.alloc(u8, description_max_bytes);
    @memcpy(out[0..prefix_len], text[0..prefix_len]);
    @memcpy(out[prefix_len..], truncation_marker);
    return out;
}

pub fn writeCappedDescriptionJsonString(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
) !void {
    const capped_description = try cappedDescriptionAlloc(alloc, text);
    defer mem_utils.free(alloc, capped_description);
    try std.json.Stringify.value(capped_description, .{}, writer);
}

/// Opens the gateway's flattened function-tool envelope, up to the
/// "inputSchema" value. The caller writes the schema and the closing brace.
fn writeFunctionSchemaOpen(
    writer: *std.Io.Writer,
    name: []const u8,
    description: []const u8,
) !void {
    try writer.writeAll("{\"type\":\"function\",\"name\":");
    try std.json.Stringify.value(name, .{}, writer);
    try writer.writeAll(",\"description\":");
    try std.json.Stringify.value(description, .{}, writer);
    try writer.writeAll(",\"inputSchema\":");
}

pub fn writeBuiltinFunctionSchema(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    schema: FunctionSchema,
) !void {
    const description = try cappedDescriptionAlloc(alloc, schema.description);
    defer mem_utils.free(alloc, description);
    try writeFunctionSchemaOpen(writer, schema.name, description);
    try writeObjectSchema(alloc, writer, schema.input_schema);
    try writer.writeByte('}');
}

pub fn builtinFunctionSchemaJsonAlloc(alloc: std.mem.Allocator, schema: FunctionSchema) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try writeBuiltinFunctionSchema(alloc, &out.writer, schema);
    return try out.toOwnedSlice();
}

/// Envelope for a dynamic (MCP) tool whose input schema is already rendered
/// JSON. Caller owns the returned slice.
pub fn dynamicFunctionSchemaJsonAlloc(
    alloc: std.mem.Allocator,
    name: []const u8,
    description: []const u8,
    input_schema_json: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try writeFunctionSchemaOpen(&out.writer, name, description);
    try out.writer.writeAll(input_schema_json);
    try out.writer.writeByte('}');
    return try out.toOwnedSlice();
}

pub fn writeObjectSchema(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    schema: ObjectSchema,
) anyerror!void {
    if (schema.one_of.len > 0) {
        try writer.writeAll("{\"oneOf\":[");
        for (schema.one_of, 0..) |alternative, index| {
            if (index > 0) try writer.writeByte(',');
            try writeObjectSchema(alloc, writer, alternative);
        }
        try writer.writeAll("]}");
        return;
    }

    try writer.writeAll("{\"type\":\"object\",\"properties\":{");
    for (schema.properties, 0..) |property, index| {
        if (index > 0) try writer.writeByte(',');
        try std.json.Stringify.value(property.name, .{}, writer);
        try writer.writeByte(':');
        try writePropertySchema(alloc, writer, property);
    }
    try writer.writeByte('}');
    if (schema.additional_properties) |value| {
        try writer.writeAll(",\"additionalProperties\":");
        try writer.writeAll(if (value) "true" else "false");
    }
    if (schema.min_properties != no_u32_bound) try writer.print(",\"minProperties\":{d}", .{schema.min_properties});
    if (schema.max_properties != no_u32_bound) try writer.print(",\"maxProperties\":{d}", .{schema.max_properties});
    if (schema.required.len > 0) {
        try writer.writeAll(",\"required\":[");
        for (schema.required, 0..) |name, index| {
            if (index > 0) try writer.writeByte(',');
            try std.json.Stringify.value(name, .{}, writer);
        }
        try writer.writeByte(']');
    }
    try writer.writeByte('}');
}

fn writePropertySchema(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    property: Property,
) anyerror!void {
    if (property.json_type == .any) {
        try writer.writeByte('{');
        if (property.description.len > 0) {
            try writer.writeAll("\"description\":");
            try writeCappedDescriptionJsonString(alloc, writer, property.description);
        }
        try writer.writeByte('}');
        return;
    }
    if (property.nullable) |nullable| {
        var concrete = property;
        concrete.nullable = null;
        try writer.writeAll("{\"anyOf\":[");
        try writePropertySchema(alloc, writer, concrete);
        try writer.writeAll(",{\"type\":\"null\"}]");
        if (nullable.description.len > 0) {
            try writer.writeAll(",\"description\":");
            try writeCappedDescriptionJsonString(
                alloc,
                writer,
                nullable.description,
            );
        }
        try writer.writeByte('}');
        return;
    }
    if (property.shape) |shape| {
        switch (shape.*) {
            .object => |object_schema| {
                try writeObjectSchema(alloc, writer, object_schema.*);
                return;
            },
            else => {},
        }
    }
    try writer.writeAll("{\"type\":");
    try std.json.Stringify.value(@tagName(property.json_type), .{}, writer);
    if (property.shape) |shape| {
        switch (shape.*) {
            .enum_values => |values| {
                try writer.writeAll(",\"enum\":[");
                for (values, 0..) |value, index| {
                    if (index > 0) try writer.writeByte(',');
                    try std.json.Stringify.value(value, .{}, writer);
                }
                try writer.writeByte(']');
            },
            else => {},
        }
    }
    const bounds = property.bounds orelse &no_property_bounds;
    if (bounds.min_length != no_u32_bound) try writer.print(",\"minLength\":{d}", .{bounds.min_length});
    if (bounds.max_length != no_u32_bound) try writer.print(",\"maxLength\":{d}", .{bounds.max_length});
    if (bounds.minimum != no_u64_bound) try writer.print(",\"minimum\":{d}", .{bounds.minimum});
    if (bounds.maximum != no_u64_bound) try writer.print(",\"maximum\":{d}", .{bounds.maximum});
    if (property.description.len > 0) {
        try writer.writeAll(",\"description\":");
        try writeCappedDescriptionJsonString(alloc, writer, property.description);
    }
    if (bounds.min_items != no_u32_bound) try writer.print(",\"minItems\":{d}", .{bounds.min_items});
    if (bounds.max_items != no_u32_bound) try writer.print(",\"maxItems\":{d}", .{bounds.max_items});
    if (property.shape) |shape| {
        switch (shape.*) {
            .array_values => |values| {
                try writer.writeAll(",\"items\":{");
                if (values.json_type != .any) {
                    try writer.writeAll("\"type\":");
                    try std.json.Stringify.value(@tagName(values.json_type), .{}, writer);
                }
                if (values.enum_values.len > 0) {
                    try writer.writeAll(if (values.json_type == .any) "\"enum\":[" else ",\"enum\":[");
                    for (values.enum_values, 0..) |value, index| {
                        if (index > 0) try writer.writeByte(',');
                        try std.json.Stringify.value(value, .{}, writer);
                    }
                    try writer.writeByte(']');
                }
                try writer.writeByte('}');
            },
            .array_objects => |items| {
                try writer.writeAll(",\"items\":");
                try writeObjectSchema(alloc, writer, items.*);
            },
            .array_items => |item| {
                try writer.writeAll(",\"items\":");
                try writePropertySchema(alloc, writer, item.*);
            },
            else => {},
        }
    }
    try writer.writeByte('}');
}

/// One line for prompts that list tools in prose rather than as JSON Schema.
/// Keeps every property name, `?` for optional, type, enum, union variant,
/// bound and description; descriptions are capped like the JSON form.
pub fn writeCompactFunctionSignature(writer: *std.Io.Writer, function: FunctionSchema) std.Io.Writer.Error!void {
    try writer.writeAll(function.name);
    try writer.writeByte('(');
    try writeCompactObject(writer, function.input_schema);
    try writer.writeByte(')');
    if (function.description.len == 0) return;
    try writer.writeAll(" — ");
    try writeCappedDescription(writer, function.description);
}

fn writeCappedDescription(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    if (text.len <= description_max_bytes) return writer.writeAll(text);
    try writer.writeAll(text[0 .. description_max_bytes - truncation_marker.len]);
    try writer.writeAll(truncation_marker);
}

fn writeCompactObject(writer: *std.Io.Writer, schema: ObjectSchema) std.Io.Writer.Error!void {
    if (schema.one_of.len > 0) {
        for (schema.one_of, 0..) |alternative, index| {
            if (index > 0) try writer.writeAll(" | ");
            try writeCompactObject(writer, alternative);
        }
        return;
    }
    try writer.writeByte('{');
    for (schema.properties, 0..) |property, index| {
        if (index > 0) try writer.writeAll(", ");
        try writer.writeAll(property.name);
        const required = for (schema.required) |name| {
            if (std.mem.eql(u8, name, property.name)) break true;
        } else false;
        try writer.writeAll(if (required) ": " else "?: ");
        try writeCompactProperty(writer, property);
    }
    if (schema.additional_properties == true) try writer.writeAll(if (schema.properties.len > 0) ", ..." else "...");
    try writer.writeByte('}');
    try writeCompactRange(writer, "properties ", schema.min_properties, schema.max_properties);
}

fn writeCompactProperty(writer: *std.Io.Writer, property: Property) std.Io.Writer.Error!void {
    // An unconstrained value already admits null.
    const nullable = if (property.json_type == .any) null else property.nullable;
    if (property.json_type == .any) {
        try writer.writeAll("any");
    } else {
        try writeCompactType(writer, property);
        if (nullable != null) try writer.writeAll("|null");
    }
    const nullable_description = if (nullable) |metadata| metadata.description else "";
    if (property.description.len == 0 and nullable_description.len == 0) return;
    try writer.writeAll(" (");
    try writeCappedDescription(writer, property.description);
    if (property.description.len > 0 and nullable_description.len > 0) try writer.writeAll("; ");
    try writeCappedDescription(writer, nullable_description);
    try writer.writeByte(')');
}

fn writeCompactType(writer: *std.Io.Writer, property: Property) std.Io.Writer.Error!void {
    if (property.shape) |shape| switch (shape.*) {
        .enum_values => |values| try writeCompactEnum(writer, values),
        .object => |object| try writeCompactObject(writer, object.*),
        .array_values => |items| {
            try writer.writeAll("array<");
            if (items.enum_values.len > 0) {
                try writeCompactEnum(writer, items.enum_values);
            } else {
                try writer.writeAll(@tagName(items.json_type));
            }
            try writer.writeByte('>');
        },
        .array_objects => |items| {
            try writer.writeAll("array<");
            try writeCompactObject(writer, items.*);
            try writer.writeByte('>');
        },
        .array_items => |item| {
            try writer.writeAll("array<");
            try writeCompactProperty(writer, item.*);
            try writer.writeByte('>');
        },
    } else try writer.writeAll(@tagName(property.json_type));
    const bounds = property.bounds orelse &no_property_bounds;
    try writeCompactRange(writer, "length ", bounds.min_length, bounds.max_length);
    try writeCompactRange(writer, "", bounds.minimum, bounds.maximum);
    try writeCompactRange(writer, "items ", bounds.min_items, bounds.max_items);
}

fn writeCompactEnum(writer: *std.Io.Writer, values: []const []const u8) std.Io.Writer.Error!void {
    for (values, 0..) |value, index| {
        if (index > 0) try writer.writeByte('|');
        try std.json.Stringify.value(value, .{}, writer);
    }
}

/// `[label min..max]`, either end omitted when unbounded.
fn writeCompactRange(writer: *std.Io.Writer, label: []const u8, min: anytype, max: @TypeOf(min)) std.Io.Writer.Error!void {
    const unbounded = std.math.maxInt(@TypeOf(min));
    if (min == unbounded and max == unbounded) return;
    try writer.print("[{s}", .{label});
    if (min != unbounded) try writer.print("{d}", .{min});
    try writer.writeAll("..");
    if (max != unbounded) try writer.print("{d}", .{max});
    try writer.writeByte(']');
}

test "JSON tool descriptions longer than 1024 bytes pass through verbatim" {
    const alloc = std.testing.allocator;
    const description = "x" ** 2048 ++ "\n\"quoted\"";
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeCappedDescriptionJsonString(alloc, &out.writer, description);

    const parsed = try std.json.parseFromSlice([]const u8, alloc, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(description, parsed.value);
}

test "JSON tool descriptions longer than 8192 bytes end in an explicit truncation marker" {
    const alloc = std.testing.allocator;
    const description = "x" ** 8193;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeCappedDescriptionJsonString(alloc, &out.writer, description);

    const parsed = try std.json.parseFromSlice([]const u8, alloc, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 8192), parsed.value.len);
    try std.testing.expectEqualStrings(description[0 .. 8192 - truncation_marker.len], parsed.value[0 .. 8192 - truncation_marker.len]);
    try std.testing.expect(std.mem.endsWith(u8, parsed.value, truncation_marker));
}

test "compact function signatures keep names, optionality, types, enums, unions, bounds and descriptions" {
    const alloc = std.testing.allocator;
    const signature = struct {
        fn render(function: FunctionSchema) ![]u8 {
            var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer out.deinit();
            try writeCompactFunctionSignature(&out.writer, function);
            return out.toOwnedSlice();
        }
    }.render;

    const read = try signature(.{
        .name = "read_file",
        .description = "Read a known file path.",
        .input_schema = .{
            .properties = &.{
                .{ .name = "path", .json_type = .string },
                .{ .name = "start_line", .json_type = .integer, .description = "1-based first line." },
                .{ .name = "line_count", .json_type = .integer },
            },
            .required = &.{"path"},
            .additional_properties = false,
        },
    });
    defer alloc.free(read);
    try std.testing.expectEqualStrings("read_file({path: string, start_line?: integer (1-based first line.), line_count?: integer}) — Read a known file path.", read);

    const nested = ObjectSchema{ .properties = &.{.{ .name = "kind", .json_type = .string, .shape = &.{ .enum_values = &.{"x"} } }}, .required = &.{"kind"}, .additional_properties = true };
    const union_schema = ObjectSchema{ .one_of = &.{
        .{ .properties = &.{ .{ .name = "action", .json_type = .string, .shape = &.{ .enum_values = &.{"run"} } }, .{ .name = "command", .json_type = .string, .bounds = &.{ .max_length = 64 } } }, .required = &.{ "action", "command" } },
        .{ .properties = &.{ .{ .name = "action", .json_type = .string, .shape = &.{ .enum_values = &.{"stop"} } }, .{ .name = "force", .json_type = .boolean } }, .required = &.{"action"} },
    } };
    const item = Property{ .name = "", .json_type = .string, .bounds = &.{ .min_length = 1 } };
    const nullable = NullableMetadata{ .description = "null clears it." };
    const rich = try signature(.{
        .name = "rich",
        .description = "",
        .input_schema = .{
            .properties = &.{
                .{ .name = "request", .json_type = .object, .shape = &.{ .object = &union_schema } },
                .{ .name = "mode", .json_type = .string, .shape = &.{ .enum_values = &.{ "a", "b" } }, .description = "Pick one." },
                .{ .name = "fields", .json_type = .array, .shape = &.{ .array_values = .{ .json_type = .string, .enum_values = &.{ "ip", "port" } } }, .bounds = &.{ .min_items = 1 } },
                .{ .name = "ids", .json_type = .array, .shape = &.{ .array_values = .{ .json_type = .integer } } },
                .{ .name = "rows", .json_type = .array, .shape = &.{ .array_objects = &nested } },
                .{ .name = "commands", .json_type = .array, .shape = &.{ .array_items = &item }, .bounds = &.{ .min_items = 1, .max_items = 4 } },
                .{ .name = "wait", .json_type = .integer, .bounds = &.{ .minimum = 0, .maximum = 300 } },
                .{ .name = "input", .json_type = .any, .description = "Any JSON." },
                .{ .name = "note", .json_type = .string, .nullable = &nullable },
                .{ .name = "options", .json_type = .object },
            },
            .required = &.{"request"},
            .min_properties = 2,
            .max_properties = 2,
        },
    });
    defer alloc.free(rich);
    try std.testing.expectEqualStrings(
        "rich({request: {action: \"run\", command: string[length ..64]} | {action: \"stop\", force?: boolean}, " ++
            "mode?: \"a\"|\"b\" (Pick one.), fields?: array<\"ip\"|\"port\">[items 1..], ids?: array<integer>, " ++
            "rows?: array<{kind: \"x\", ...}>, commands?: array<string[length 1..]>[items 1..4], wait?: integer[0..300], " ++
            "input?: any (Any JSON.), note?: string|null (null clears it.), options?: object}[properties 2..2])",
        rich,
    );

    const long = try signature(.{ .name = "long", .description = "y" ** 8193 });
    defer alloc.free(long);
    try std.testing.expect(std.mem.endsWith(u8, long, truncation_marker));
    try std.testing.expectEqual(@as(usize, "long({}) — ".len + 8192), long.len);
}
