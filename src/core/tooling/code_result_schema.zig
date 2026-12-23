//! Prompt notation for the Zig types passed to std.json.Stringify.
const std = @import("std");

pub fn describe(comptime T: type, comptime options: std.json.Stringify.Options) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(20_000);
        break :blk type_shape(T, options);
    };
}

fn type_shape(comptime T: type, comptime options: std.json.Stringify.Options) []const u8 {
    if (T == std.json.Value) return "json";
    return switch (@typeInfo(T)) {
        .bool => "bool",
        .int => "int",
        .float => "num",
        .optional => |optional| type_shape(optional.child, options) ++ "?",
        .pointer => |pointer| if (pointer.size == .slice)
            if (pointer.child == u8 and !options.emit_strings_as_arrays) "str" else "[" ++ type_shape(pointer.child, options) ++ "]"
        else
            @compileError("unsupported code result pointer: " ++ @typeName(T)),
        .@"enum" => |info| if (info.is_exhaustive and !std.meta.hasFn(T, "jsonStringify"))
            "str"
        else
            @compileError("unsupported code result enum: " ++ @typeName(T)),
        .@"struct" => |info| blk: {
            if (@hasDecl(T, "JsonShape")) break :blk type_shape(T.JsonShape, options);
            if (info.is_tuple or std.meta.hasFn(T, "jsonStringify")) {
                @compileError("unsupported code result struct: " ++ @typeName(T));
            }
            comptime var shape: []const u8 = "{";
            comptime var separator: []const u8 = "";
            inline for (info.fields) |field| {
                if (field.type == void) continue;
                const field_info = @typeInfo(field.type);
                const omits_null = field_info == .optional and !options.emit_null_optional_fields;
                const Field = if (omits_null) field_info.optional.child else field.type;
                shape = shape ++ separator ++ field.name ++ (if (omits_null) "?:" else ":") ++ type_shape(Field, options);
                separator = ",";
            }
            break :blk shape ++ "}";
        },
        else => @compileError("unsupported code result type: " ++ @typeName(T)),
    };
}

/// Keep a nullable field present in an object that omits other null optionals.
pub fn RequiredNullable(comptime T: type) type {
    return struct {
        value: ?T,
        const JsonShape = @FieldType(@This(), "value");

        pub fn jsonStringify(self: @This(), writer: *std.json.Stringify) !void {
            try writer.write(self.value);
        }
    };
}
