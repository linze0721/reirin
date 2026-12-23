//! Scalar resource-template arguments shared by hosted broker forms and MCP
//! resource reads. Names and expansions are caller-owned, never authority.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Argument = struct { name: []const u8, value: []const u8 };

pub fn variables(alloc: Allocator, uri_template: []const u8) ![][]u8 {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    var remaining = uri_template;
    while (std.mem.findScalar(u8, remaining, '{')) |open| {
        const after_open = remaining[open + 1 ..];
        const close = std.mem.findScalar(u8, after_open, '}') orelse return error.McpResourceTemplateInvalid;
        var tokens = std.mem.splitScalar(u8, after_open[0..close], ',');
        while (tokens.next()) |raw| {
            var variable = raw;
            if (variable.len > 0 and std.mem.findScalar(u8, "+#./;?&", variable[0]) != null) variable = variable[1..];
            const modifier = std.mem.indexOfAny(u8, variable, ":*") orelse variable.len;
            const name = variable[0..modifier];
            if (name.len == 0) continue;
            var duplicate = false;
            for (names.items) |previous| {
                if (std.mem.eql(u8, previous, name)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            const owned = try alloc.dupe(u8, name);
            errdefer alloc.free(owned);
            try names.append(alloc, owned);
        }
        remaining = after_open[close + 1 ..];
    }
    return names.toOwnedSlice(alloc);
}

pub fn freeVariables(alloc: Allocator, names: [][]u8) void {
    for (names) |name| alloc.free(name);
    alloc.free(names);
}

pub fn expand(alloc: Allocator, uri_template: []const u8, arguments: []const Argument) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var remaining = uri_template;
    while (std.mem.findScalar(u8, remaining, '{')) |open| {
        try out.writer.writeAll(remaining[0..open]);
        const after_open = remaining[open + 1 ..];
        const close = std.mem.findScalar(u8, after_open, '}') orelse return error.McpResourceTemplateInvalid;
        const expression = after_open[0..close];
        if (expression.len == 0) return error.McpResourceTemplateInvalid;
        const operator = if (std.mem.findScalar(u8, "+#./;?&", expression[0]) != null) expression[0] else @as(u8, 0);
        const prefix: []const u8 = switch (operator) {
            '#' => "#",
            '.' => ".",
            '/' => "/",
            ';' => ";",
            '?' => "?",
            '&' => "&",
            else => "",
        };
        const separator: []const u8 = switch (operator) {
            '.' => ".",
            '/' => "/",
            ';' => ";",
            '?', '&' => "&",
            else => ",",
        };
        try out.writer.writeAll(prefix);
        var tokens = std.mem.splitScalar(u8, if (operator == 0) expression else expression[1..], ',');
        var index: usize = 0;
        while (tokens.next()) |raw| : (index += 1) {
            const modifier = std.mem.indexOfAny(u8, raw, ":*") orelse raw.len;
            const name = raw[0..modifier];
            const value = for (arguments) |argument| {
                if (std.mem.eql(u8, argument.name, name)) break argument.value;
            } else return error.McpResourceTemplateArgumentMissing;
            if (index > 0) try out.writer.writeAll(separator);
            if (operator == ';' or operator == '?' or operator == '&') {
                try writeValue(&out.writer, name, false);
                try out.writer.writeByte('=');
            }
            try writeValue(&out.writer, value, operator == '+' or operator == '#');
        }
        remaining = after_open[close + 1 ..];
    }
    try out.writer.writeAll(remaining);
    return out.toOwnedSlice();
}

fn writeValue(writer: *std.Io.Writer, value: []const u8, allow_reserved: bool) !void {
    const hex = "0123456789ABCDEF";
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-._~", byte) != null or (allow_reserved and std.mem.findScalar(u8, ":/?#[]@!$&'()*+,;=", byte) != null)) {
            try writer.writeByte(byte);
        } else {
            try writer.writeByte('%');
            try writer.writeByte(hex[byte >> 4]);
            try writer.writeByte(hex[byte & 0x0f]);
        }
    }
}

test "MCP resource template expands every argument with its operator encoding" {
    const alloc = std.testing.allocator;
    const template = "custom://project/{project}/{path}{?lang,mode}";
    const names = try variables(alloc, template);
    defer freeVariables(alloc, names);
    try std.testing.expectEqual(@as(usize, 4), names.len);
    for (names, [_][]const u8{ "project", "path", "lang", "mode" }) |actual, expected| try std.testing.expectEqualStrings(expected, actual);
    const result = try expand(alloc, template, &.{ .{ .name = "project", .value = "alpha team" }, .{ .name = "path", .value = "src/lib" }, .{ .name = "lang", .value = "en" }, .{ .name = "mode", .value = "fast" } });
    defer alloc.free(result);
    try std.testing.expectEqualStrings("custom://project/alpha%20team/src%2Flib?lang=en&mode=fast", result);
}
