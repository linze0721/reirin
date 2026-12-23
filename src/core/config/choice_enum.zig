const std = @import("std");

/// Canonical choice ids in declaration order.
pub fn Choice(comptime E: type) type {
    return struct {
        pub const names = blk: {
            const fields = std.meta.fields(E);
            var out: [fields.len][]const u8 = undefined;
            for (fields, 0..) |field, index| out[index] = field.name;
            break :blk out;
        };

        /// Comma-separated ids for usage errors and diagnostics.
        pub const choices = blk: {
            var text: []const u8 = "";
            for (names, 0..) |name, index| {
                text = text ++ (if (index == 0) "" else ", ") ++ name;
            }
            break :blk text;
        };

        pub fn parse(raw: []const u8) ?E {
            return std.meta.stringToEnum(E, raw);
        }

        pub fn id(self: E) []const u8 {
            return @tagName(self);
        }
    };
}
