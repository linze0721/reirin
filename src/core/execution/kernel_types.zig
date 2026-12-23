//! Borrowed action results shared by the embedded language kernels.
pub const ToolRequest = struct { name: []const u8, args_json: []const u8 };
pub const Finished = struct { observation: []const u8, logs: []const u8 };
pub const Failed = struct { message: []const u8, logs: []const u8 };
pub const Poll = union(enum) { pending: []const ToolRequest, finished: Finished, failed: Failed };
