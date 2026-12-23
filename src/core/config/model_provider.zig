const std = @import("std");
const types = @import("../shared/types.zig");

const configured_provider = @import("configured_provider.zig");

/// Identity of a user-configured provider connection from settings.json.
/// The single-variant union keeps `.configured` call sites and payload access
/// stable; there are no built-in providers.
pub const ProviderId = union(enum) {
    configured: Configured,

    pub const Configured = struct {
        bytes: [configured_provider.max_id_bytes]u8 = @splat(0),
        len: u8,
        binding: ?[32]u8 = null,
    };

    /// Placeholder before any configured provider is selected. It names no
    /// connection, so binding and selection fail closed.
    pub const unselected: ProviderId = .{ .configured = .{ .len = 0 } };

    /// Comptime-validated unbound identity, for fixtures and defaults.
    pub fn named(comptime name: []const u8) ProviderId {
        comptime {
            configured_provider.validate_id(name) catch @compileError("invalid provider id: " ++ name);
        }
        var result: ProviderId = .{ .configured = .{ .len = name.len } };
        @memcpy(result.configured.bytes[0..name.len], name);
        return result;
    }

    /// Comptime identity bound to a fixed fake definition hash, for fixtures
    /// that persist or replay identities (which require a binding).
    pub fn boundForTest(comptime name: []const u8) ProviderId {
        var result = named(name);
        result.configured.binding = @splat(0x5a);
        return result;
    }

    /// Borrows the inline name.
    pub fn label(self: *const ProviderId) []const u8 {
        return self.configured.bytes[0..self.configured.len];
    }

    pub fn isSelected(self: ProviderId) bool {
        return self.configured.len > 0;
    }

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !ProviderId {
        const value = try std.json.innerParse(std.json.Value, alloc, source, options);
        return parse_saved(value) catch return error.UnexpectedToken;
    }

    pub fn jsonParseFromValue(_: std.mem.Allocator, value: std.json.Value, _: std.json.ParseOptions) !ProviderId {
        return parse_saved(value) catch return error.UnexpectedToken;
    }

    pub fn jsonStringify(self: ProviderId, writer: anytype) !void {
        const binding = self.configured.binding orelse return error.WriteFailed;
        const encoded = std.fmt.bytesToHex(binding, .lower);
        try writer.write(.{ .name = self.label(), .binding = encoded[0..] });
    }

    pub fn eql(self: ProviderId, other: ProviderId) bool {
        return std.mem.eql(
            u8,
            self.configured.bytes[0..self.configured.len],
            other.configured.bytes[0..other.configured.len],
        );
    }

    pub fn bind(self: ProviderId, registry: configured_provider.Registry) error{ UnknownConfiguredProvider, ConfiguredProviderChanged }!ProviderId {
        if (!self.isSelected()) return error.UnknownConfiguredProvider;
        const definition = registry.get(self.label()) orelse return error.UnknownConfiguredProvider;
        const binding = definition.binding_identity();
        if (self.configured.binding) |expected| {
            if (!std.mem.eql(u8, &binding, &expected)) return error.ConfiguredProviderChanged;
        }
        var bound = self;
        bound.configured.binding = binding;
        return bound;
    }

    pub fn same_authority(self: ProviderId, other: ProviderId) bool {
        if (!self.eql(other)) return false;
        const first = self.configured.binding orelse return false;
        const second = other.configured.binding orelse return false;
        return std.mem.eql(u8, &first, &second);
    }
};

/// Name-only key for provider-keyed stores whose lookups never inspect
/// binding identity. Narrower than ProviderId so bounded maps copy less.
pub const NameKey = struct {
    bytes: [configured_provider.max_id_bytes]u8 = @splat(0),
    len: u8 = 0,

    pub fn fromProvider(provider: ProviderId) NameKey {
        var key: NameKey = .{};
        const name = provider.label();
        key.len = @intCast(name.len);
        @memcpy(key.bytes[0..name.len], name);
        return key;
    }

    pub fn label(self: *const NameKey) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn eqlName(self: *const NameKey, name: []const u8) bool {
        return self.len == name.len and std.mem.eql(u8, self.bytes[0..self.len], name);
    }

    pub fn eqlProvider(self: *const NameKey, provider: ProviderId) bool {
        return self.eqlName(provider.label());
    }
};

pub const ProviderSelection = struct {
    provider: ProviderId,
    model: []const u8,
};

/// Parses a configured provider name. Removed built-in names (`gateway`,
/// `codex`, `grok`) stay reserved by `validate_id`, so old values fail closed.
pub fn parse(value: []const u8) ?ProviderId {
    configured_provider.validate_id(value) catch return null;
    var result: ProviderId = .{ .configured = .{ .len = @intCast(value.len) } };
    @memcpy(result.configured.bytes[0..value.len], value);
    return result;
}

/// Persisted identities are always `{name, binding}` objects. Bare strings,
/// including the removed built-ins, are rejected.
pub fn parse_saved(value: std.json.Value) error{InvalidProviderBinding}!ProviderId {
    if (value != .object or value.object.count() != 2) return error.InvalidProviderBinding;
    const name = value.object.get("name") orelse return error.InvalidProviderBinding;
    const encoded = value.object.get("binding") orelse return error.InvalidProviderBinding;
    if (name != .string or encoded != .string or encoded.string.len != 64) return error.InvalidProviderBinding;
    var provider = parse(name.string) orelse return error.InvalidProviderBinding;
    var binding: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&binding, encoded.string) catch return error.InvalidProviderBinding;
    provider.configured.binding = binding;
    return provider;
}

pub fn authorizesCredential(provider: ProviderId, source: ?types.CredentialSource) bool {
    _ = provider;
    const selected = source orelse return false;
    return selected == .host_managed or selected == .configured;
}

test "configured provider identity serializes its binding and rejects rebinding" {
    const alloc = std.testing.allocator;
    var registry = try configured_provider.Registry.parse_json(alloc, "{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{\"type\":\"none\"}}}");
    defer registry.deinit(alloc);
    const unbound = parse("local").?;
    const bound = try unbound.bind(registry);
    try std.testing.expect(!unbound.same_authority(bound));
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    try std.json.Stringify.value(bound, .{}, &output.writer);
    var decoded = try std.json.parseFromSlice(ProviderId, alloc, output.written(), .{});
    defer decoded.deinit();
    try std.testing.expectEqualStrings("local", decoded.value.label());
    try std.testing.expect(decoded.value.same_authority(bound));
    var changed = bound;
    changed.configured.binding.?[0] ^= 1;
    try std.testing.expectError(error.ConfiguredProviderChanged, changed.bind(registry));
    try std.testing.expectError(error.UnknownConfiguredProvider, bound.bind(.{}));
    try std.testing.expectError(error.UnknownConfiguredProvider, ProviderId.unselected.bind(registry));
    try std.testing.expectError(error.InvalidProviderBinding, parse_saved(.{ .string = "local" }));
    try std.testing.expect(!authorizesCredential(bound, null));
    try std.testing.expect(authorizesCredential(bound, .configured));
}

test "removed built-in provider names fail closed" {
    for ([_][]const u8{ "gateway", "codex", "GROK" }) |name| {
        try std.testing.expect(parse(name) == null);
        try std.testing.expectError(error.InvalidProviderBinding, parse_saved(.{ .string = name }));
    }
}

test "persisted provider identities reject malformed bindings" {
    const binding = "00" ** 32;
    const cases = [_][]const u8{
        "null",
        "[]",
        "\"local\"",
        "{}",
        "{\"name\":\"local\"}",
        "{\"binding\":\"" ++ binding ++ "\"}",
        "{\"name\":null,\"binding\":\"" ++ binding ++ "\"}",
        "{\"name\":\"local\",\"binding\":null}",
        "{\"name\":\"local\",\"binding\":\"" ++ "00" ** 31 ++ "\"}",
        "{\"name\":\"local\",\"binding\":\"" ++ "00" ** 33 ++ "\"}",
        "{\"name\":\"local\",\"binding\":\"" ++ "gg" ** 32 ++ "\"}",
        "{\"name\":\"local\",\"binding\":\"" ++ binding ++ "\",\"extra\":true}",
        "{\"name\":\"bad/name\",\"binding\":\"" ++ binding ++ "\"}",
        "{\"name\":\"gateway\",\"binding\":\"" ++ binding ++ "\"}",
    };
    for (cases) |json| {
        try std.testing.expectError(error.UnexpectedToken, std.json.parseFromSlice(ProviderId, std.testing.allocator, json, .{}));
    }
}
