const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const configured_provider = @import("../config/configured_provider.zig");
const settings_store = @import("../config/settings_store.zig");
const secret = @import("../auth/secret.zig");
const i18n = @import("../i18n/i18n.zig");
const messages = @import("../i18n/messages/cli.zig");

const AdditionArgs = struct {
    /// Strings borrow argv. The URL is normalized by configured_provider.
    addition: settings_store.ProviderAddition,
    /// The caller reads the key from stdin for bearer and x-api-key.
    api_key_stdin: bool = false,
    json: bool = false,
};

const ParseError = configured_provider.ParseError || error{
    MissingProviderName,
    MissingProtocol,
    MissingBaseUrl,
    MissingAuth,
    MissingCredentialSource,
    UnexpectedApiKey,
    ApiKeyArgument,
    MissingFlagValue,
    DuplicateFlag,
    UnknownFlag,
    UnexpectedArgument,
};

/// A single `add` is still a provider selection, not an incomplete addition.
pub fn is_add(args: []const [:0]const u8) bool {
    return args.len >= 2 and std.mem.eql(u8, args[0], "add");
}

/// Also used on parse failures, including duplicate --json flags.
pub fn wants_json(args: []const [:0]const u8) bool {
    for (args) |arg| if (std.mem.eql(u8, arg, "--json")) return true;
    return false;
}

/// Parses the arguments after `provider add`, without resolving credentials or I/O.
pub fn parse_add(args: []const [:0]const u8) ParseError!AdditionArgs {
    if (args.len == 0 or std.mem.startsWith(u8, args[0], "-")) return error.MissingProviderName;
    try configured_provider.validate_id(args[0]);

    const Flag = enum { protocol, @"base-url", auth, model, json, @"api-key-stdin" };
    var values: [4]?[]const u8 = @splat(null);
    var json = false;
    var api_key_stdin = false;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (!std.mem.startsWith(u8, arg, "--")) return error.UnexpectedArgument;
        // Never accept a key as an argv value; it would leak via ps and history.
        if (std.mem.eql(u8, arg, "--api-key") or std.mem.startsWith(u8, arg, "--api-key=")) return error.ApiKeyArgument;
        const flag = std.meta.stringToEnum(Flag, arg[2..]) orelse return error.UnknownFlag;
        switch (flag) {
            .json, .@"api-key-stdin" => {
                const seen = if (flag == .json) &json else &api_key_stdin;
                if (seen.*) return error.DuplicateFlag;
                seen.* = true;
                continue;
            },
            else => {},
        }
        const slot = @intFromEnum(flag);
        if (values[slot] != null) return error.DuplicateFlag;
        index += 1;
        if (index == args.len or std.mem.startsWith(u8, args[index], "--")) return error.MissingFlagValue;
        values[slot] = args[index];
    }

    const protocol_name = values[0] orelse return error.MissingProtocol;
    const protocol = std.meta.stringToEnum(configured_provider.Protocol, protocol_name) orelse return error.InvalidProtocol;
    const base_url = try configured_provider.validate_base_url(protocol, values[1] orelse return error.MissingBaseUrl);
    const auth_name = values[2] orelse return error.MissingAuth;
    const auth: configured_provider.Auth = if (std.mem.eql(u8, auth_name, "none")) .none else if (std.mem.eql(u8, auth_name, "bearer")) .bearer else if (std.mem.eql(u8, auth_name, "x-api-key")) .x_api_key else return error.InvalidAuth;
    if (auth == .none and api_key_stdin) return error.UnexpectedApiKey;
    if (auth != .none and !api_key_stdin) return error.MissingCredentialSource;
    const model = values[3];
    if (model) |id| try configured_provider.validate_model_id(id);
    return .{
        .addition = .{ .id = args[0], .protocol = protocol, .base_url = base_url, .auth = auth, .model = model },
        .api_key_stdin = api_key_stdin,
        .json = json,
    };
}

/// Maximum stdin bytes read for `--api-key-stdin`, including a trailing newline.
const max_stdin_key_bytes = @import("../auth/provider_keys.zig").max_key_bytes + 2;

/// Reads a key for `--api-key-stdin`, trimming one trailing newline (LF or
/// CRLF). Caller owns the key and must release it with `secret.zeroAndFree`.
/// Oversize input is rejected rather than truncated.
pub fn read_stdin_key(alloc: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
    const raw = reader.allocRemaining(alloc, .limited(max_stdin_key_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.InvalidApiKey,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ApiKeyReadFailed,
    };
    var len = raw.len;
    if (len > 0 and raw[len - 1] == '\n') len -= 1;
    if (len > 0 and raw[len - 1] == '\r') len -= 1;
    errdefer secret.zeroAndFree(alloc, raw);
    if (raw.len > max_stdin_key_bytes) return error.InvalidApiKey;
    if (len == 0) return error.MissingApiKey;
    const key = try mem_utils.dupe(alloc, raw[0..len]);
    secret.zeroAndFree(alloc, raw);
    return key;
}

/// Diagnostics never echo raw arguments, which may contain an accidental secret.
/// JSON callers pass `.en` so machine-readable payloads remain locale-independent.
pub fn error_message(err: anyerror, locale: i18n.Locale) ?[]const u8 {
    return switch (err) {
        error.MissingProviderName => messages.text(locale, .provider_missing_provider_name),
        error.MissingProtocol => messages.text(locale, .provider_missing_protocol),
        error.MissingBaseUrl => messages.text(locale, .provider_missing_base_url),
        error.MissingAuth => messages.text(locale, .provider_missing_auth),
        error.MissingCredentialSource => messages.text(locale, .provider_missing_credential_source),
        error.UnexpectedApiKey => messages.text(locale, .provider_unexpected_api_key),
        error.ApiKeyArgument => messages.text(locale, .provider_api_key_argument),
        error.MissingApiKey => messages.text(locale, .provider_missing_api_key),
        error.InvalidApiKey => messages.text(locale, .provider_invalid_api_key),
        error.ApiKeyReadFailed => messages.text(locale, .provider_api_key_read_failed),
        error.MissingFlagValue => messages.text(locale, .provider_missing_flag_value),
        error.DuplicateFlag => messages.text(locale, .provider_duplicate_flag),
        error.UnknownFlag => messages.text(locale, .provider_unknown_flag),
        error.UnexpectedArgument => messages.text(locale, .provider_unexpected_argument),
        error.InvalidProviderId => messages.text(locale, .provider_invalid_provider_id),
        error.ReservedProviderId => messages.text(locale, .provider_reserved_provider_id),
        error.InvalidProtocol => messages.text(locale, .provider_invalid_protocol),
        error.InvalidBaseUrl => messages.text(locale, .provider_invalid_base_url),
        error.InsecureBaseUrl => messages.text(locale, .provider_insecure_base_url),
        error.InvalidAuth => messages.text(locale, .provider_invalid_auth),
        error.InvalidModelId => messages.text(locale, .provider_invalid_model_id),
        error.LimitExceeded => messages.text(locale, .provider_limit_exceeded),
        else => null,
    };
}

test "provider add parser accepts every protocol and auth kind" {
    for ([_][:0]const u8{ "openai-chat-completions", "openai-responses", "anthropic-messages" }) |protocol| {
        const parsed = try parse_add(&.{ "local", "--model", "org/model:latest", "--auth", "none", "--base-url", "http://localhost:11434/v1/", "--protocol", protocol, "--json" });
        try std.testing.expect(parsed.json);
        try std.testing.expectEqualStrings("local", parsed.addition.id);
        try std.testing.expectEqualStrings(protocol, @tagName(parsed.addition.protocol));
        const expected_url = if (parsed.addition.protocol == .@"anthropic-messages") "http://localhost:11434" else "http://localhost:11434/v1";
        try std.testing.expectEqualStrings(expected_url, parsed.addition.base_url);
        try std.testing.expect(parsed.addition.auth == .none);
        try std.testing.expectEqualStrings("org/model:latest", parsed.addition.model.?);
    }
    for ([_][:0]const u8{ "bearer", "x-api-key" }) |auth| {
        const stdin = try parse_add(&.{ "remote", "--protocol", "openai-responses", "--base-url", "https://example.com/v1", "--auth", auth, "--api-key-stdin", "--model", "model" });
        try std.testing.expect(stdin.api_key_stdin);
        try std.testing.expectEqual(std.mem.eql(u8, auth, "bearer"), stdin.addition.auth == .bearer);
    }
}

test "provider add parser rejects malformed flags and removed environment credentials" {
    const base = [_][:0]const u8{ "local", "--protocol", "openai-responses", "--base-url", "https://example.com/v1", "--auth", "none", "--model", "model" };
    try std.testing.expectError(error.MissingProviderName, parse_add(&.{}));
    try std.testing.expectError(error.MissingProviderName, parse_add(&.{"--json"}));
    try std.testing.expectError(error.MissingProtocol, parse_add(&.{"local"}));
    try std.testing.expectError(error.MissingBaseUrl, parse_add(base[0..3]));
    try std.testing.expectError(error.MissingAuth, parse_add(base[0..5]));
    try std.testing.expect((try parse_add(base[0..7])).addition.model == null);
    try std.testing.expectError(error.MissingFlagValue, parse_add(&.{ "local", "--protocol" }));
    try std.testing.expectError(error.MissingFlagValue, parse_add(&.{ "local", "--protocol", "--json" }));
    try std.testing.expectError(error.UnknownFlag, parse_add(&(base ++ .{"--json=true"})));
    try std.testing.expectError(error.ApiKeyArgument, parse_add(&(base ++ .{ "--api-key", "not-a-secret" })));
    try std.testing.expectError(error.ApiKeyArgument, parse_add(&(base ++ .{"--api-key=not-a-secret"})));
    try std.testing.expectError(error.UnexpectedArgument, parse_add(&(base ++ .{"extra"})));
    inline for (.{ "--protocol", "--base-url", "--auth", "--model" }) |flag| {
        try std.testing.expectError(error.DuplicateFlag, parse_add(&(base ++ .{ flag, "ignored" })));
    }
    try std.testing.expectError(error.DuplicateFlag, parse_add(&(base ++ .{ "--json", "--json" })));
    try std.testing.expectError(error.DuplicateFlag, parse_add(&(base ++ .{ "--api-key-stdin", "--api-key-stdin" })));

    const Case = struct { id: [:0]const u8 = "local", protocol: [:0]const u8 = "openai-responses", url: [:0]const u8 = "https://example.com/v1", auth: [:0]const u8 = "none", model: [:0]const u8 = "model", err: ParseError };
    for ([_]Case{
        .{ .id = "gateway", .err = error.ReservedProviderId },
        .{ .protocol = "openai", .err = error.InvalidProtocol },
        .{ .url = "https://user:secret@example.com", .err = error.InvalidBaseUrl },
        .{ .url = "http://example.com", .err = error.InsecureBaseUrl },
        .{ .auth = "secret", .err = error.InvalidAuth },
        .{ .auth = "bearer", .err = error.MissingCredentialSource },
        .{ .auth = "x-api-key", .err = error.MissingCredentialSource },
        .{ .model = "model\n", .err = error.InvalidModelId },
    }) |case| {
        try std.testing.expectError(case.err, parse_add(&.{ case.id, "--protocol", case.protocol, "--base-url", case.url, "--auth", case.auth, "--model", case.model }));
    }
    try std.testing.expectError(error.UnknownFlag, parse_add(&(base ++ .{ "--auth-env", "KEY" })));
    try std.testing.expectError(error.UnexpectedApiKey, parse_add(&.{ "local", "--protocol", "openai-responses", "--base-url", "https://example.com", "--model", "model", "--auth", "none", "--api-key-stdin" }));
}

test "provider add stdin key trims one newline and rejects empty or oversize input" {
    const alloc = std.testing.allocator;
    for ([_]struct { input: []const u8, key: []const u8 }{
        .{ .input = "sk-abc\n", .key = "sk-abc" },
        .{ .input = "sk-abc\r\n", .key = "sk-abc" },
        .{ .input = "sk-abc", .key = "sk-abc" },
        .{ .input = "sk abc\n", .key = "sk abc" },
        .{ .input = "sk-abc\n\n", .key = "sk-abc\n" },
        .{ .input = "k" ** (max_stdin_key_bytes - 2) ++ "\r\n", .key = "k" ** (max_stdin_key_bytes - 2) },
    }) |case| {
        var reader: std.Io.Reader = .fixed(case.input);
        const key = try read_stdin_key(alloc, &reader);
        defer secret.zeroAndFree(alloc, key);
        try std.testing.expectEqualStrings(case.key, key);
    }
    for ([_][]const u8{ "", "\n", "\r\n" }) |input| {
        var reader: std.Io.Reader = .fixed(input);
        try std.testing.expectError(error.MissingApiKey, read_stdin_key(alloc, &reader));
    }
    for ([_][]const u8{
        "k" ** (max_stdin_key_bytes + 1),
        "k" ** (max_stdin_key_bytes + 2),
    }) |input| {
        var reader: std.Io.Reader = .fixed(input);
        try std.testing.expectError(error.InvalidApiKey, read_stdin_key(alloc, &reader));
    }
}
