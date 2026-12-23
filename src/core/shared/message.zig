const std = @import("std");
const mem_utils = @import("mem_utils.zig");
const types = @import("types.zig");

/// Role assigned to a request message.
pub const Role = enum {
    system,
    user,
    assistant,
    tool,
};

/// Tool call emitted by the gateway and replayed in assistant messages.
pub const ToolCall = types.ToolCall;

/// Content carried by a request message.
const Content = union(enum) {
    text: []const u8,

    /// Returns the borrowed text for the active content variant.
    pub fn asText(self: Content) []const u8 {
        return switch (self) {
            .text => |value| value,
        };
    }
};

/// One role-tagged request message. Explicit flags track ownership because
/// `ToolCall` byte slices do not encode it at the type level.
pub const Message = struct {
    role: Role,
    content: ?Content = null,
    images: []const types.ImageAttachment = &.{},
    tool_calls: []const ToolCall = &.{},
    tool_call_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
    tool_result_status: ?types.PersistedToolStatus = null,
    tool_result_memory: ?types.ToolResultMemory = null,
    permission_feedback: bool = false,
    owns_content: bool = false,
    owns_tool_calls: bool = false,

    /// Builds a borrowed system message.
    pub fn systemText(text: []const u8) Message {
        return .{
            .role = .system,
            .content = .{ .text = text },
        };
    }

    /// Builds a borrowed user message.
    pub fn userText(text: []const u8) Message {
        return .{
            .role = .user,
            .content = .{ .text = text },
        };
    }

    /// Builds an owned user message; caller transfers ownership of text to the Message.
    pub fn userOwned(text: []u8) Message {
        return .{
            .role = .user,
            .content = .{ .text = text },
            .owns_content = true,
        };
    }

    /// Builds an assistant message that owns content and tool-call slices.
    pub fn assistantOwned(content: ?[]const u8, tool_calls: []const ToolCall) Message {
        return .{
            .role = .assistant,
            .content = if (content) |text| .{ .text = text } else null,
            .tool_calls = tool_calls,
            .owns_content = content != null,
            .owns_tool_calls = tool_calls.len > 0,
        };
    }

    /// Builds an assistant message that borrows content and tool-call slices.
    pub fn assistantBorrowed(content: ?[]const u8, tool_calls: []const ToolCall) Message {
        return .{
            .role = .assistant,
            .content = if (content) |text| .{ .text = text } else null,
            .tool_calls = tool_calls,
        };
    }

    /// Frees owned message fields and leaves borrowed fields untouched.
    pub fn deinit(self: *Message, alloc: std.mem.Allocator) void {
        if (self.owns_content) {
            mem_utils.free(alloc, self.content.?.asText());
        }
        if (self.owns_tool_calls) freeToolCalls(alloc, self.tool_calls);
        self.* = .{ .role = .user };
    }
};

/// Frees an owned tool-call slice returned by the gateway.
fn freeToolCalls(alloc: std.mem.Allocator, tool_calls: []const ToolCall) void {
    for (tool_calls) |call| types.freeToolCall(alloc, call);
    mem_utils.free(alloc, tool_calls);
}
