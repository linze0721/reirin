//! Exact request-prefix state at one durable conversation boundary. Missing
//! snapshots are legacy/unpinned boundaries, never permission authority.
const std = @import("std");
const types = @import("types.zig");
const Language = @import("../i18n/i18n.zig").Language;
const Allocator = std.mem.Allocator;

pub const ConversationPins = struct {
    version: u8 = 1,
    prefix: ?Prefix = null,
    response_language: ?Language = null,
    parts: []const Part = &.{},
    dynamic_tools: []const DynamicTool = &.{},

    pub const Prefix = struct {
        provider: []const u8,
        model: []const u8,
        messages: []const ?[]const u8,
    };
    pub const Part = struct {
        key: []const u8,
        pinned: []const u8,
        last: []const u8,
    };
    pub const DynamicTool = struct {
        name: []const u8,
        description: []const u8,
        input_schema_json: []const u8,
        mcp_binding: ?types.McpToolBinding = null,
    };

    /// Returns a deeply owned snapshot; free it with the same allocator.
    pub fn dupe(self: ConversationPins, alloc: Allocator) Allocator.Error!ConversationPins {
        var result: ConversationPins = .{
            .version = self.version,
            .response_language = self.response_language,
        };
        errdefer result.deinit(alloc);
        if (self.prefix) |prefix| {
            const provider = try alloc.dupe(u8, prefix.provider);
            errdefer alloc.free(provider);
            const model = try alloc.dupe(u8, prefix.model);
            errdefer alloc.free(model);
            const messages = try alloc.alloc(?[]const u8, prefix.messages.len);
            var copied: usize = 0;
            errdefer {
                for (messages[0..copied]) |message| if (message) |text| alloc.free(text);
                alloc.free(messages);
            }
            for (prefix.messages, messages) |message, *dest| {
                dest.* = if (message) |text| try alloc.dupe(u8, text) else null;
                copied += 1;
            }
            result.prefix = .{ .provider = provider, .model = model, .messages = messages };
        }
        const parts = try alloc.alloc(Part, self.parts.len);
        var copied_parts: usize = 0;
        errdefer {
            for (parts[0..copied_parts]) |part| {
                alloc.free(part.key);
                alloc.free(part.pinned);
                alloc.free(part.last);
            }
            alloc.free(parts);
        }
        for (self.parts, parts) |part, *dest| {
            const key = try alloc.dupe(u8, part.key);
            errdefer alloc.free(key);
            const pinned = try alloc.dupe(u8, part.pinned);
            errdefer alloc.free(pinned);
            const last = try alloc.dupe(u8, part.last);
            dest.* = .{ .key = key, .pinned = pinned, .last = last };
            copied_parts += 1;
        }
        const tools = try alloc.alloc(DynamicTool, self.dynamic_tools.len);
        var copied_tools: usize = 0;
        errdefer {
            for (tools[0..copied_tools]) |tool| {
                alloc.free(tool.name);
                alloc.free(tool.description);
                alloc.free(tool.input_schema_json);
            }
            alloc.free(tools);
        }
        for (self.dynamic_tools, tools) |tool, *dest| {
            const name = try alloc.dupe(u8, tool.name);
            errdefer alloc.free(name);
            const description = try alloc.dupe(u8, tool.description);
            errdefer alloc.free(description);
            const schema = try alloc.dupe(u8, tool.input_schema_json);
            dest.* = .{ .name = name, .description = description, .input_schema_json = schema, .mcp_binding = tool.mcp_binding };
            copied_tools += 1;
        }
        result.parts = parts;
        result.dynamic_tools = tools;
        return result;
    }

    pub fn deinit(self: ConversationPins, alloc: Allocator) void {
        if (self.prefix) |prefix| {
            alloc.free(prefix.provider);
            alloc.free(prefix.model);
            for (prefix.messages) |message| if (message) |text| alloc.free(text);
            alloc.free(prefix.messages);
        }
        for (self.parts) |part| {
            alloc.free(part.key);
            alloc.free(part.pinned);
            alloc.free(part.last);
        }
        alloc.free(self.parts);
        for (self.dynamic_tools) |tool| {
            alloc.free(tool.name);
            alloc.free(tool.description);
            alloc.free(tool.input_schema_json);
        }
        alloc.free(self.dynamic_tools);
    }

    pub fn validateShape(self: ConversationPins) error{InvalidConversationPins}!void {
        if (self.version != 1) return error.InvalidConversationPins;
        if (self.prefix) |prefix| {
            if (prefix.provider.len == 0 or prefix.model.len == 0) return error.InvalidConversationPins;
        }
        for (self.parts, 0..) |part, index| {
            if (part.key.len == 0) return error.InvalidConversationPins;
            for (self.parts[0..index]) |previous| {
                if (std.mem.eql(u8, previous.key, part.key)) return error.InvalidConversationPins;
            }
        }
        for (self.dynamic_tools, 0..) |tool, index| {
            if (tool.name.len == 0) return error.InvalidConversationPins;
            for (self.dynamic_tools[0..index]) |previous| {
                if (std.mem.eql(u8, previous.name, tool.name)) return error.InvalidConversationPins;
            }
        }
    }

    pub fn validate(self: ConversationPins, alloc: Allocator) (Allocator.Error || error{InvalidConversationPins})!void {
        try self.validateShape();
        for (self.dynamic_tools) |tool| {
            var schema = std.json.parseFromSlice(std.json.Value, alloc, tool.input_schema_json, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidConversationPins,
            };
            schema.deinit();
        }
    }
};

test "conversation pin snapshots clone all owned bytes and release partial copies" {
    const Fixture = struct {
        fn check(alloc: Allocator) !void {
            const original: ConversationPins = .{
                .prefix = .{ .provider = "provider", .model = "model", .messages = &.{ "system\nbytes", null, "" } },
                .response_language = .zh,
                .parts = &.{
                    .{ .key = "runtime_overlay", .pinned = "first\x00overlay", .last = "last\x00overlay" },
                    .{ .key = "code_mode_prompt", .pinned = "JavaScript and schemas", .last = "Lua and schemas" },
                },
                .dynamic_tools = &.{.{ .name = "echo", .description = "description", .input_schema_json = "{\"type\":\"object\"}" }},
            };
            const copy = try original.dupe(alloc);
            defer copy.deinit(alloc);
            try std.testing.expectEqualDeep(original, copy);
            try std.testing.expect(copy.prefix.?.messages[0].?.ptr != original.prefix.?.messages[0].?.ptr);
            try std.testing.expect(copy.parts[0].last.ptr != original.parts[0].last.ptr);
            try std.testing.expect(copy.dynamic_tools[0].input_schema_json.ptr != original.dynamic_tools[0].input_schema_json.ptr);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Fixture.check, .{});
}
