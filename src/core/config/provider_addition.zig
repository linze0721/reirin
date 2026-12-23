const std = @import("std");
const configured_provider = @import("configured_provider.zig");
const settings_store = @import("settings_store.zig");
const provider_keys = @import("../auth/provider_keys.zig");

pub const Step = enum { name, protocol, base_url, auth, api_key, confirm };

/// Local draft. Nothing is persisted until explicit confirmation. The API key
/// lives only in `key_buf`, is never returned by `value`, and is wiped on
/// open, close, and when Back leaves the credential step.
pub const Draft = struct {
    step: ?Step = null,
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    url_buf: [2048]u8 = undefined,
    url_len: usize = 0,
    key_buf: [provider_keys.max_key_bytes]u8 = undefined,
    key_len: usize = 0,
    protocol: configured_provider.Protocol = .@"openai-chat-completions",
    auth: configured_provider.Auth = .bearer,

    pub fn open(self: *Draft) void {
        self.reset(.name);
    }

    pub fn close(self: *Draft) void {
        self.reset(null);
    }

    fn reset(self: *Draft, step: ?Step) void {
        self.wipeKey();
        self.* = .initial(step);
    }

    /// Naming the undefined buffers keeps LLVM from materializing a
    /// zero-filled rodata template of the whole draft.
    pub fn initial(step: ?Step) Draft {
        return .{
            .step = step,
            .name_buf = undefined,
            .url_buf = undefined,
            .key_buf = undefined,
        };
    }

    pub fn back(self: *Draft) void {
        self.step = switch (self.step orelse return) {
            .name => .name,
            .protocol => .name,
            .base_url => .protocol,
            .auth => .base_url,
            .api_key => .auth,
            .confirm => if (self.auth == .none) .auth else .api_key,
        };
        // Returning to the credential step or earlier requires re-entry.
        self.wipeKey();
    }

    /// Text to prefill for the current step. Never exposes the API key.
    pub fn value(self: *const Draft) []const u8 {
        return switch (self.step orelse return "") {
            .name => self.name_buf[0..self.name_len],
            .base_url => self.url_buf[0..self.url_len],
            else => "",
        };
    }

    /// Validates before advancing. Rejected input leaves the draft unchanged.
    pub fn accept(self: *Draft, text: []const u8, registry: configured_provider.Registry) !void {
        switch (self.step orelse return error.InvalidStep) {
            .name => {
                try configured_provider.validate_id(text);
                if (registry.get(text) != null) return error.ProviderAlreadyExists;
                @memcpy(self.name_buf[0..text.len], text);
                self.name_len = text.len;
                self.step = .protocol;
            },
            .protocol => {
                self.protocol = std.meta.stringToEnum(configured_provider.Protocol, text) orelse return error.InvalidProtocol;
                self.step = .base_url;
            },
            .base_url => {
                const normalized = try configured_provider.validate_base_url(self.protocol, text);
                @memcpy(self.url_buf[0..normalized.len], normalized);
                self.url_len = normalized.len;
                self.step = .auth;
            },
            .auth => {
                self.auth = if (std.mem.eql(u8, text, "none")) .none else if (std.mem.eql(u8, text, "bearer")) .bearer else if (std.mem.eql(u8, text, "x-api-key")) .x_api_key else return error.InvalidAuth;
                self.step = if (self.auth == .none) .confirm else .api_key;
            },
            .api_key => {
                try provider_keys.validate_key(text);
                self.wipeKey();
                @memcpy(self.key_buf[0..text.len], text);
                self.key_len = text.len;
                self.step = .confirm;
            },
            .confirm => return error.InvalidStep,
        }
    }

    /// Borrows this draft. Valid only after all fields have been accepted.
    pub fn addition(self: *const Draft) settings_store.ProviderAddition {
        return .{
            .id = self.name_buf[0..self.name_len],
            .protocol = self.protocol,
            .base_url = self.url_buf[0..self.url_len],
            .auth = self.auth,
        };
    }

    /// Borrowed key to store on save; null for `none` or before entry.
    pub fn apiKey(self: *const Draft) ?[]const u8 {
        if (self.auth == .none or self.key_len == 0) return null;
        return self.key_buf[0..self.key_len];
    }

    /// Display-safe key hint for the confirm screen: bullets plus the last
    /// four characters only when the key is long enough to keep them safe.
    pub fn keyHint(self: *const Draft, buf: *[32]u8) []const u8 {
        const bullets = "••••";
        const key = self.apiKey() orelse return "";
        if (key.len < 12) return bullets;
        return std.fmt.bufPrint(buf, bullets ++ "{s}", .{key[key.len - 4 ..]}) catch unreachable;
    }

    fn wipeKey(self: *Draft) void {
        std.crypto.secureZero(u8, @volatileCast(self.key_buf[0..]));
        self.key_len = 0;
    }
};

/// Every field of the desktop's one-screen provider form.
pub const Form = struct {
    name: []const u8,
    protocol: []const u8,
    base_url: []const u8,
    auth: []const u8,
    api_key: []const u8 = "",
};

/// The rejection of each wizard step; `confirm` never carries one.
pub const FormErrors = std.enums.EnumArray(Step, ?anyerror);

/// Runs `form` through the wizard's own per-step validation, continuing past a
/// rejected field so the form shows every error at once. On success the draft
/// is at `confirm`, ready for `addition` and `apiKey`. The caller closes it.
pub fn fill(draft: *Draft, form: Form, registry: configured_provider.Registry) FormErrors {
    var errors: FormErrors = .initFill(null);
    draft.open();
    const fields = [_]struct { Step, []const u8 }{
        .{ .name, form.name },
        .{ .protocol, form.protocol },
        .{ .base_url, form.base_url },
        .{ .auth, form.auth },
        .{ .api_key, form.api_key },
    };
    var failed = false;
    for (fields) |entry| {
        if (entry[0] == .api_key and draft.auth == .none) continue;
        draft.step = entry[0];
        draft.accept(entry[1], registry) catch |err| {
            errors.set(entry[0], err);
            failed = true;
        };
    }
    draft.step = if (failed) .name else .confirm;
    return errors;
}

test "provider wizard draft validates before advancing and supports back and cancellation" {
    var draft: Draft = .{};
    draft.open();
    try std.testing.expectError(error.InvalidProviderId, draft.accept("bad/name", .{}));
    try std.testing.expectEqual(Step.name, draft.step.?);
    try draft.accept("second", .{});
    draft.back();
    try std.testing.expectEqualStrings("second", draft.value());
    try draft.accept("second", .{});
    try draft.accept("openai-responses", .{});
    try std.testing.expectError(error.InsecureBaseUrl, draft.accept("http://example.com", .{}));
    try draft.accept("https://example.com/v1/", .{});
    try draft.accept("bearer", .{});
    try std.testing.expectError(error.MissingApiKey, draft.accept("", .{}));
    try std.testing.expectError(error.InvalidApiKey, draft.accept("has space", .{}));
    try std.testing.expectEqual(Step.api_key, draft.step.?);
    try draft.accept("$SECOND_KEY", .{});
    try std.testing.expectEqual(Step.confirm, draft.step.?);
    const addition = draft.addition();
    try std.testing.expectEqualStrings("https://example.com/v1", addition.base_url);
    try std.testing.expectEqual(configured_provider.Auth.bearer, addition.auth);
    try std.testing.expectEqualStrings("$SECOND_KEY", draft.apiKey().?);
    draft.back();
    try std.testing.expectEqual(Step.api_key, draft.step.?);
    draft.back();
    try draft.accept("none", .{});
    try std.testing.expectEqual(Step.confirm, draft.step.?);
    try std.testing.expect(draft.addition().auth == .none);
    draft.close();
    try std.testing.expect(draft.step == null);
}

test "provider form reports every rejected field at once and fills a valid draft" {
    const definitions = [_]configured_provider.Definition{.{ .id = "existing", .protocol = .@"openai-chat-completions", .base_url = "http://localhost/v1", .auth = .none }};
    const registry: configured_provider.Registry = .{ .definitions = &definitions };
    var draft: Draft = .{};
    defer draft.close();
    const rejected = fill(&draft, .{ .name = "existing", .protocol = "openai-responses", .base_url = "http://example.com", .auth = "bearer", .api_key = "has space" }, registry);
    try std.testing.expectEqual(@as(?anyerror, error.ProviderAlreadyExists), rejected.get(.name));
    try std.testing.expectEqual(@as(?anyerror, null), rejected.get(.protocol));
    try std.testing.expectEqual(@as(?anyerror, error.InsecureBaseUrl), rejected.get(.base_url));
    try std.testing.expectEqual(@as(?anyerror, error.InvalidApiKey), rejected.get(.api_key));
    try std.testing.expect(draft.step.? != .confirm);

    const valid = fill(&draft, .{ .name = "fresh", .protocol = "anthropic-messages", .base_url = "https://example.com/v1/", .auth = "x-api-key", .api_key = "fresh-key" }, registry);
    for (std.enums.values(Step)) |step| try std.testing.expectEqual(@as(?anyerror, null), valid.get(step));
    try std.testing.expectEqual(Step.confirm, draft.step.?);
    try std.testing.expectEqualStrings("https://example.com", draft.addition().base_url);
    try std.testing.expect(draft.addition().model == null);
    try std.testing.expectEqual(configured_provider.Auth.x_api_key, draft.addition().auth);
    try std.testing.expectEqualStrings("fresh-key", draft.apiKey().?);

    const keyless = fill(&draft, .{ .name = "local", .protocol = "openai-chat-completions", .base_url = "http://localhost:1234/v1", .auth = "none", .api_key = "bad key" }, registry);
    try std.testing.expectEqual(@as(?anyerror, null), keyless.get(.api_key));
    try std.testing.expect(draft.addition().auth == .none);
}

test "provider wizard draft keeps the typed key out of value and wipes it on back and close" {
    const key = "sk-live-1234567890abcd";
    var draft: Draft = .{};
    draft.open();
    try draft.accept("remote", .{});
    try draft.accept("openai-chat-completions", .{});
    try draft.accept("https://example.com/v1", .{});
    try draft.accept("bearer", .{});
    try draft.accept(key, .{});
    try std.testing.expectEqualStrings("", draft.value());
    try std.testing.expectEqualStrings(key, draft.apiKey().?);
    try std.testing.expectEqual(configured_provider.Auth.bearer, draft.addition().auth);
    var hint_buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("••••abcd", draft.keyHint(&hint_buf));

    // Every step's value stays key-free while editing.
    for (std.enums.values(Step)) |step| {
        draft.step = step;
        try std.testing.expect(std.mem.find(u8, draft.value(), key) == null);
    }

    draft.step = .confirm;
    draft.back();
    try std.testing.expectEqual(Step.api_key, draft.step.?);
    try std.testing.expect(draft.apiKey() == null);
    try std.testing.expect(std.mem.find(u8, &draft.key_buf, key) == null);

    try draft.accept("short", .{});
    try std.testing.expectEqualStrings("••••", draft.keyHint(&hint_buf));
    draft.close();
    try std.testing.expect(draft.apiKey() == null);
    try std.testing.expect(std.mem.find(u8, &draft.key_buf, "short") == null);
}

test "provider wizard draft rejects existing names and supports all protocols" {
    const definitions = [_]configured_provider.Definition{.{ .id = "existing", .protocol = .@"openai-chat-completions", .base_url = "http://localhost/v1", .auth = .none }};
    var draft: Draft = .{};
    draft.open();
    try std.testing.expectError(error.ProviderAlreadyExists, draft.accept("existing", .{ .definitions = &definitions }));
    for ([_][]const u8{ "openai-chat-completions", "openai-responses", "anthropic-messages" }) |protocol| {
        draft.open();
        try draft.accept("new", .{});
        try draft.accept(protocol, .{});
        try draft.accept("https://example.com", .{});
        try draft.accept("x-api-key", .{});
        try draft.accept("api-key-value", .{});
        try std.testing.expectEqualStrings(protocol, @tagName(draft.addition().protocol));
        try std.testing.expect(draft.addition().auth == .x_api_key);
    }
}
