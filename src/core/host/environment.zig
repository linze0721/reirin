const std = @import("std");
const io_mod = @import("../shared/io.zig");

/// The complete, immutable environment captured when a session is created.
/// Descendant workers borrow this map, so the host must join them before deinit.
pub const Environment = struct {
    values: std.process.Environ.Map,
    alloc: std.mem.Allocator,
    log_path: ?[]u8 = null,

    /// Copies source, or captures the current startup/session environment.
    /// A supplied map is authoritative, including when it is empty.
    pub fn init(alloc: std.mem.Allocator, source: ?*const std.process.Environ.Map) !Environment {
        return .{ .alloc = alloc, .values = if (source) |value| try value.clone(alloc) else try io_mod.cloneEnvironMap(alloc) };
    }

    /// Captures the protocol environment object without inheriting daemon keys.
    /// Both names and values are owned by the resulting map.
    pub fn initValues(alloc: std.mem.Allocator, value: std.json.Value) !Environment {
        if (value != .object) return error.InvalidEnvironment;
        var values: std.process.Environ.Map = .init(alloc);
        errdefer values.deinit();
        var entries = value.object.iterator();
        while (entries.next()) |entry| {
            const key = entry.key_ptr.*;
            if (!std.process.Environ.Map.validateKeyForPut(key)) return error.InvalidEnvironment;
            if (entry.value_ptr.* != .string) return error.InvalidEnvironment;
            const text = entry.value_ptr.string;
            if (std.mem.findScalar(u8, text, 0) != null) return error.InvalidEnvironment;
            try values.put(key, text);
        }
        return .{ .alloc = alloc, .values = values };
    }

    /// Logging is host metadata, never an injected subprocess environment key.
    pub fn setLogPath(self: *Environment, path: ?[]const u8) !void {
        const owned = if (path) |value| try self.alloc.dupe(u8, value) else null;
        if (self.log_path) |previous| self.alloc.free(previous);
        self.log_path = owned;
    }

    pub fn deinit(self: *Environment) void {
        self.values.deinit();
        if (self.log_path) |path| self.alloc.free(path);
        self.* = undefined;
    }

    pub fn map(self: *const Environment) *const std.process.Environ.Map {
        return &self.values;
    }

    /// Bind around synchronous session work and before io_mod.spawnThread.
    /// Missing keys never fall back to the daemon process environment.
    pub fn bind(self: *const Environment) io_mod.EnvironmentScope {
        return io_mod.bindEnvironmentWithLogPath(self.map(), self.log_path);
    }
};

test "session environment captures an independent full map" {
    const alloc = std.testing.allocator;
    var source: std.process.Environ.Map = .init(alloc);
    defer source.deinit();
    try source.put("SESSION_MARKER", "captured");
    var captured = try Environment.init(alloc, &source);
    defer captured.deinit();
    try source.put("SESSION_MARKER", "changed");
    try source.put("ONLY_LATER", "not-captured");
    try std.testing.expectEqualStrings("captured", captured.map().get("SESSION_MARKER").?);
    try std.testing.expect(captured.map().get("ONLY_LATER") == null);

    var scope = captured.bind();
    defer scope.deinit();
    var inherited = try Environment.init(alloc, null);
    defer inherited.deinit();
    try std.testing.expectEqualStrings("captured", inherited.map().get("SESSION_MARKER").?);
    try std.testing.expect(inherited.map().get("ONLY_LATER") == null);
}

test "protocol environment owns values and empty object inherits nothing" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.environ.put("OUTER_ONLY", "not-inherited");
    var captured = blk: {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"SESSION_MARKER\":\"session-value\",\"EMPTY\":\"\"}", .{});
        defer parsed.deinit();
        break :blk try Environment.initValues(alloc, parsed.value);
    };
    defer captured.deinit();
    try std.testing.expectEqualStrings("session-value", captured.map().get("SESSION_MARKER").?);
    try std.testing.expectEqualStrings("", captured.map().get("EMPTY").?);
    var outer_scope = captured.bind();
    defer outer_scope.deinit();

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{}", .{});
    defer parsed.deinit();
    var empty = try Environment.initValues(alloc, parsed.value);
    defer empty.deinit();
    var empty_scope = empty.bind();
    defer empty_scope.deinit();
    try std.testing.expect(io_mod.getenv("SESSION_MARKER") == null);
    try std.testing.expect(io_mod.environMap() == empty.map());
    try std.testing.expect(empty.map().get("HOME") == null);
    try std.testing.expect(io_mod.getenv("OUTER_ONLY") == null);
}

test "protocol environment rejects names and values that cannot be spawned" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "null",
        "[]",
        "{\"\":\"value\"}",
        "{\"BAD=NAME\":\"value\"}",
        "{\"BAD\\u0000NAME\":\"value\"}",
        "{\"NAME\":true}",
        "{\"NAME\":\"bad\\u0000value\"}",
    }) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidEnvironment, Environment.initValues(alloc, parsed.value));
    }
}
