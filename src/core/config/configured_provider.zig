const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const types = @import("../shared/types.zig");
const model_capabilities = @import("model_capabilities.zig");
const Allocator = std.mem.Allocator;

pub const max_providers = 32;
const max_models = 256;
pub const max_id_bytes = 64;
pub const max_model_bytes = 1024;
const max_url_bytes = 2048;
const max_json_bytes = 1024 * 1024;

pub const ParseError = Allocator.Error || error{
    InvalidJson,
    DuplicateField,
    LimitExceeded,
    InvalidObject,
    UnknownField,
    MissingField,
    InvalidProviderId,
    ReservedProviderId,
    InvalidProtocol,
    InvalidBaseUrl,
    InsecureBaseUrl,
    InvalidAuth,
    InvalidToolChoiceMode,
    InvalidModelId,
    InvalidModelMetadata,
    InvalidPromptCacheKey,
};

pub const Protocol = enum {
    @"openai-chat-completions",
    @"openai-responses",
    @"anthropic-messages",

    pub fn supportsJsonObject(self: Protocol) bool {
        return switch (self) {
            .@"openai-chat-completions", .@"openai-responses" => true,
            .@"anthropic-messages" => false,
        };
    }
};
pub const ToolChoiceMode = enum { omit, send };

/// Describes a credential slot, never a credential value. Resolution belongs at
/// the effectful edge; `none` must omit credential headers rather than supply a
/// token. `bearer` sends `Authorization: Bearer`, `x_api_key` sends `x-api-key`.
/// Credentialed kinds load the key stored for the provider ID.
pub const Auth = enum { none, bearer, x_api_key };

pub const ModelMetadata = struct {
    id: []const u8,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
    /// Optional wire controls for Chat Completions, independent of output capacity metadata.
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    max_tokens: ?u32 = null,
    supports_tool_use: ?bool = null,
    supports_vision: ?bool = null,
    /// Null uses the documented model default; explicit `none` disables it.
    computer: ?model_capabilities.Computer = null,
    /// Declares model support for the optional priority control. Only the
    /// Responses protocol can expose it; the user's Fast preference enables it.
    supports_fast_mode: ?bool = null,
    /// Named effort labels, each valid for `types.ReasoningEffort.parse`.
    /// Null means unspecified (adapters apply their protocol default); an
    /// empty list means the model exposes no effort control.
    reasoning_efforts: ?[]const []const u8 = null,

    fn deinit(self: ModelMetadata, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
        if (self.reasoning_efforts) |efforts| free_efforts(alloc, efforts);
    }
};

fn free_efforts(alloc: Allocator, efforts: []const []const u8) void {
    for (efforts) |effort| mem_utils.free(alloc, effort);
    mem_utils.free(alloc, efforts);
}

/// Registry owns all slices. Treat definitions as immutable while borrowed by
/// requests; destroying the registry invalidates every definition and lookup.
pub const Definition = struct {
    id: []const u8,
    protocol: Protocol,
    base_url: []const u8,
    auth: Auth,
    tool_choice_mode: ToolChoiceMode = .omit,
    reviewer_model: ?[]const u8 = null,
    /// Sends an OpenAI `prompt_cache_key` so requests sharing a stable prefix
    /// land on the same cache shard. Disable for servers that reject it.
    prompt_cache_key: bool = true,
    model_metadata: []const ModelMetadata = &.{},

    /// Caller owns the returned URL. Anthropic prefixes are canonicalized
    /// before a Definition is loaded or saved.
    pub fn endpoint_url(self: Definition, alloc: Allocator) Allocator.Error![]u8 {
        const suffix = switch (self.protocol) {
            .@"openai-chat-completions" => "/chat/completions",
            .@"openai-responses" => "/responses",
            .@"anthropic-messages" => "/v1/messages",
        };
        return std.mem.concat(alloc, u8, &.{ self.base_url, suffix });
    }

    /// Caller owns the returned model listing URL.
    pub fn models_url(self: Definition, alloc: Allocator) Allocator.Error![]u8 {
        const suffix = if (self.protocol == .@"anthropic-messages") "/v1/models" else "/models";
        return std.mem.concat(alloc, u8, &.{ self.base_url, suffix });
    }

    /// Borrowed metadata; absence and unspecified fields remain unknown.
    pub fn model(self: Definition, id: []const u8) ?*const ModelMetadata {
        if (id.len > max_model_bytes) return null;
        for (self.model_metadata) |*metadata| {
            if (std.mem.eql(u8, metadata.id, id)) return metadata;
        }
        return null;
    }

    /// Non-secret route provenance, stable across stored key rotation.
    /// Length framing prevents ambiguous concatenations.
    /// This does not snapshot model/compatibility policy or authorize a send.
    pub fn binding_identity(self: Definition) [32]u8 {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("reirin-configured-provider-v1");
        hash_part(&hash, self.id);
        hash_part(&hash, @tagName(self.protocol));
        hash_part(&hash, self.base_url);
        hash_part(&hash, @tagName(self.auth));
        return hash.finalResult();
    }

    fn deinit(self: Definition, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
        mem_utils.free(alloc, self.base_url);
        if (self.reviewer_model) |id| mem_utils.free(alloc, id);
        for (self.model_metadata) |metadata| metadata.deinit(alloc);
        mem_utils.free(alloc, self.model_metadata);
    }
};

/// A `"<provider-id>/<model-id>"` reference to a configured connection. The
/// split is at the first '/': provider IDs never contain it, while model IDs
/// may contain both '/' and ':' (`vendor/model:tag`).
pub const ModelRef = struct {
    provider_id: []const u8,
    model: []const u8,

    pub const Error = error{ InvalidModelRef, UnknownProvider, LimitExceeded, InvalidModelId };

    /// Splits without checking the registry; returns borrows into `value`.
    pub fn split(value: []const u8) error{ InvalidModelRef, LimitExceeded, InvalidModelId }!ModelRef {
        const separator = std.mem.findScalar(u8, value, '/') orelse return error.InvalidModelRef;
        const provider_id = value[0..separator];
        const model_id = value[separator + 1 ..];
        if (provider_id.len == 0) return error.InvalidModelRef;
        try validate_model_id(model_id);
        return .{ .provider_id = provider_id, .model = model_id };
    }

    /// Returns borrows into `value`. The provider must exist in `registry`.
    pub fn parse(registry: Registry, value: []const u8) Error!ModelRef {
        const ref = try split(value);
        if (registry.get(ref.provider_id) == null) return error.UnknownProvider;
        return ref;
    }

    /// For inputs that also accept a bare model ID (`--model`, `/model`, ACP
    /// model selection): a reference only when the prefix names a
    /// configured provider, else null and the whole value is a bare model ID
    /// for the active provider. A provider ID therefore shadows a model vendor
    /// prefix of the same name (`openai/gpt-4.1` names provider `openai` when
    /// one is configured); write `<provider-id>/openai/gpt-4.1` in that case.
    pub fn parse_argument(registry: Registry, value: []const u8) ?ModelRef {
        return parse(registry, value) catch null;
    }

    /// Canonical `provider/model` form. Caller owns the returned bytes.
    pub fn format_alloc(self: ModelRef, alloc: Allocator) Allocator.Error![]u8 {
        return std.mem.concat(alloc, u8, &.{ self.provider_id, "/", self.model });
    }

    pub fn dupe(self: ModelRef, alloc: Allocator) Allocator.Error!ModelRef {
        const provider_id = try mem_utils.dupe(alloc, self.provider_id);
        errdefer mem_utils.free(alloc, provider_id);
        return .{ .provider_id = provider_id, .model = try mem_utils.dupe(alloc, self.model) };
    }

    pub fn deinit(self: ModelRef, alloc: Allocator) void {
        mem_utils.free(alloc, self.provider_id);
        mem_utils.free(alloc, self.model);
    }
};

pub const Registry = struct {
    definitions: []const Definition = &.{},
    /// Owned routes for web search and the vision fallback; each names a
    /// provider in `definitions`. Null leaves the feature unavailable.
    search_model: ?ModelRef = null,
    vision_model: ?ModelRef = null,

    /// Parse the providers object itself, not the surrounding settings object.
    /// All returned storage is owned, independent of `providers`, and must be
    /// freed with deinit using the same allocator. Errors leave no owned state.
    /// PRECONDITION: the caller's JSON parser must reject duplicate keys at all
    /// depths (including providers in the enclosing settings). Value's ObjectMap
    /// cannot retain evidence of duplicates already discarded by another parser.
    pub fn parse(alloc: Allocator, providers: std.json.Value) ParseError!Registry {
        if (providers != .object) return error.InvalidObject;
        if (providers.object.count() > max_providers) return error.LimitExceeded;
        const definitions = try alloc.alloc(Definition, providers.object.count());
        var initialized: usize = 0;
        errdefer {
            for (definitions[0..initialized]) |definition| definition.deinit(alloc);
            mem_utils.free(alloc, definitions);
        }
        var iterator = providers.object.iterator();
        while (iterator.next()) |entry| {
            definitions[initialized] = try parse_definition(alloc, entry.key_ptr.*, entry.value_ptr.*);
            initialized += 1;
        }
        return .{ .definitions = definitions };
    }

    /// Bounded, duplicate-rejecting convenience parser for a raw providers object.
    /// std.json.Value parses iteratively; input size also bounds nesting/work.
    /// The temporary JSON tree is released before returning the owned registry.
    pub fn parse_json(alloc: Allocator, json: []const u8) ParseError!Registry {
        if (json.len > max_json_bytes) return error.LimitExceeded;
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, json, .{
            .duplicate_field_behavior = .@"error",
            .max_value_len = max_url_bytes,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DuplicateField => return error.DuplicateField,
            error.ValueTooLong => return error.LimitExceeded,
            else => return error.InvalidJson,
        };
        defer parsed.deinit();
        return parse(alloc, parsed.value);
    }

    /// Independent immutable snapshot for another host on the same connection.
    pub fn dupe(self: Registry, alloc: Allocator) Allocator.Error!Registry {
        var result: Registry = .{};
        errdefer result.deinit(alloc);
        const definitions = try alloc.alloc(Definition, self.definitions.len);
        var initialized: usize = 0;
        errdefer {
            for (definitions[0..initialized]) |definition| definition.deinit(alloc);
            alloc.free(definitions);
        }
        for (self.definitions, definitions) |source, *target| {
            target.* = source;
            target.id = try mem_utils.dupe(alloc, source.id);
            errdefer mem_utils.free(alloc, target.id);
            target.base_url = try mem_utils.dupe(alloc, source.base_url);
            errdefer mem_utils.free(alloc, target.base_url);
            target.reviewer_model = if (source.reviewer_model) |text| try mem_utils.dupe(alloc, text) else null;
            errdefer if (target.reviewer_model) |text| mem_utils.free(alloc, text);
            const metadata = try alloc.alloc(ModelMetadata, source.model_metadata.len);
            var metadata_count: usize = 0;
            errdefer {
                for (metadata[0..metadata_count]) |entry| entry.deinit(alloc);
                alloc.free(metadata);
            }
            for (source.model_metadata, metadata) |entry, *owned| {
                owned.* = entry;
                owned.id = try mem_utils.dupe(alloc, entry.id);
                errdefer mem_utils.free(alloc, owned.id);
                if (entry.reasoning_efforts) |efforts| {
                    const copied = try alloc.alloc([]const u8, efforts.len);
                    var count: usize = 0;
                    errdefer {
                        for (copied[0..count]) |text| mem_utils.free(alloc, text);
                        alloc.free(copied);
                    }
                    for (efforts, copied) |text, *destination| {
                        destination.* = try mem_utils.dupe(alloc, text);
                        count += 1;
                    }
                    owned.reasoning_efforts = copied;
                }
                metadata_count += 1;
            }
            target.model_metadata = metadata;
            initialized += 1;
        }
        if (self.search_model) |ref| result.search_model = try ref.dupe(alloc);
        if (self.vision_model) |ref| result.vision_model = try ref.dupe(alloc);
        result.definitions = definitions;
        return result;
    }

    pub fn deinit(self: *Registry, alloc: Allocator) void {
        for (self.definitions) |definition| definition.deinit(alloc);
        mem_utils.free(alloc, self.definitions);
        if (self.search_model) |ref| ref.deinit(alloc);
        if (self.vision_model) |ref| ref.deinit(alloc);
        self.* = .{};
    }

    /// Returns a borrow valid until registry teardown. IDs are case-sensitive.
    pub fn get(self: Registry, id: []const u8) ?*const Definition {
        if (id.len > max_id_bytes) return null;
        for (self.definitions) |*definition| {
            if (std.mem.eql(u8, definition.id, id)) return definition;
        }
        return null;
    }

    /// First `model_metadata` ID in settings order, the default model for a
    /// provider without a saved choice. Borrowed until registry teardown.
    pub fn default_model(self: Registry, id: []const u8) ?[]const u8 {
        const definition = self.get(id) orelse return null;
        return if (definition.model_metadata.len > 0) definition.model_metadata[0].id else null;
    }
};

fn parse_definition(alloc: Allocator, id: []const u8, value: std.json.Value) ParseError!Definition {
    try validate_id(id);
    try check_fields(value, &.{ "protocol", "base_url", "auth", "tool_choice_mode", "reviewer_model", "prompt_cache_key", "model_metadata" });
    const protocol_value = try required(value, "protocol");
    if (protocol_value != .string) return error.InvalidProtocol;
    const protocol = std.meta.stringToEnum(Protocol, protocol_value.string) orelse return error.InvalidProtocol;
    const url = try required(value, "base_url");
    if (url != .string) return error.InvalidBaseUrl;
    const normalized = try validate_base_url(protocol, url.string);
    const auth = try parse_auth(try required(value, "auth"));
    var mode: ToolChoiceMode = .omit;
    if (value.object.get("tool_choice_mode")) |choice| {
        if (choice != .string) return error.InvalidToolChoiceMode;
        mode = if (std.mem.eql(u8, choice.string, "omit")) .omit else if (std.mem.eql(u8, choice.string, "send")) .send else return error.InvalidToolChoiceMode;
    }
    var reviewer: ?[]const u8 = null;
    if (value.object.get("reviewer_model")) |model_value| {
        if (model_value != .string) return error.InvalidModelId;
        try validate_model_id(model_value.string);
        reviewer = model_value.string;
    }
    var cache_key = true;
    if (value.object.get("prompt_cache_key")) |flag| {
        if (flag != .bool) return error.InvalidPromptCacheKey;
        cache_key = flag.bool;
    }

    const owned_id = try mem_utils.dupe(alloc, id);
    errdefer mem_utils.free(alloc, owned_id);
    const owned_url = try mem_utils.dupe(alloc, normalized);
    errdefer mem_utils.free(alloc, owned_url);
    const owned_reviewer = if (reviewer) |model_id| try mem_utils.dupe(alloc, model_id) else null;
    errdefer if (owned_reviewer) |model_id| mem_utils.free(alloc, model_id);
    return .{
        .id = owned_id,
        .protocol = protocol,
        .base_url = owned_url,
        .auth = auth,
        .tool_choice_mode = mode,
        .reviewer_model = owned_reviewer,
        .prompt_cache_key = cache_key,
        .model_metadata = if (value.object.get("model_metadata")) |metadata| try parse_metadata(alloc, metadata) else &.{},
    };
}

fn parse_auth(value: std.json.Value) ParseError!Auth {
    if (value == .object and value.object.contains("env")) return error.InvalidAuth;
    try check_fields(value, &.{"type"});
    const kind = try required(value, "type");
    if (kind != .string) return error.InvalidAuth;
    if (std.mem.eql(u8, kind.string, "none")) return .none;
    if (std.mem.eql(u8, kind.string, "bearer")) return .bearer;
    if (std.mem.eql(u8, kind.string, "x-api-key")) return .x_api_key;
    return error.InvalidAuth;
}

fn parse_metadata(alloc: Allocator, value: std.json.Value) ParseError![]const ModelMetadata {
    if (value != .object) return error.InvalidObject;
    if (value.object.count() > max_models) return error.LimitExceeded;
    const models = try alloc.alloc(ModelMetadata, value.object.count());
    var initialized: usize = 0;
    errdefer {
        for (models[0..initialized]) |metadata| metadata.deinit(alloc);
        mem_utils.free(alloc, models);
    }
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        try validate_model_id(entry.key_ptr.*);
        const metadata = entry.value_ptr.*;
        try check_fields(metadata, &.{ "context_window", "max_output_tokens", "temperature", "top_p", "max_tokens", "supports_tool_use", "supports_vision", "supports_fast_mode", "reasoning_efforts", "computer" });
        const context = try positive_limit(metadata.object.get("context_window"));
        const output = try positive_limit(metadata.object.get("max_output_tokens"));
        if (context != null and output != null and output.? >= context.?) return error.InvalidModelMetadata;
        const temperature = try optional_number(metadata.object.get("temperature"));
        if (temperature) |number| if (number < 0 or number > 2) return error.InvalidModelMetadata;
        const top_p = try optional_number(metadata.object.get("top_p"));
        if (top_p) |number| if (number <= 0 or number > 1) return error.InvalidModelMetadata;
        const max_tokens = try positive_limit(metadata.object.get("max_tokens"));
        const tools = try optional_bool(metadata.object.get("supports_tool_use"));
        const vision = try optional_bool(metadata.object.get("supports_vision"));
        const fast = try optional_bool(metadata.object.get("supports_fast_mode"));
        const computer: ?model_capabilities.Computer = if (metadata.object.get("computer")) |computer_value| blk: {
            if (computer_value != .string) return error.InvalidModelMetadata;
            break :blk std.meta.stringToEnum(model_capabilities.Computer, computer_value.string) orelse return error.InvalidModelMetadata;
        } else null;
        if (metadata.object.get("reasoning_efforts")) |efforts| try validate_efforts(efforts);
        const id = try mem_utils.dupe(alloc, entry.key_ptr.*);
        errdefer mem_utils.free(alloc, id);
        models[initialized] = .{
            .id = id,
            .context_window = context,
            .max_output_tokens = output,
            .temperature = temperature,
            .top_p = top_p,
            .max_tokens = max_tokens,
            .supports_tool_use = tools,
            .supports_vision = vision,
            .supports_fast_mode = fast,
            .computer = computer,
            .reasoning_efforts = if (metadata.object.get("reasoning_efforts")) |efforts| try dupe_efforts(alloc, efforts.array.items) else null,
        };
        initialized += 1;
    }
    return models;
}

/// Entries must be distinct named efforts; `auto` is the implicit default, not an option.
fn validate_efforts(value: std.json.Value) ParseError!void {
    if (value != .array) return error.InvalidModelMetadata;
    const items = value.array.items;
    if (items.len > types.ReasoningEffort.max_options) return error.InvalidModelMetadata;
    for (items, 0..) |item, index| {
        if (item != .string) return error.InvalidModelMetadata;
        const effort = types.ReasoningEffort.parse(item.string) orelse return error.InvalidModelMetadata;
        if (effort.isDefault()) return error.InvalidModelMetadata;
        for (items[0..index]) |previous| {
            if (std.mem.eql(u8, previous.string, item.string)) return error.InvalidModelMetadata;
        }
    }
}

fn dupe_efforts(alloc: Allocator, items: []const std.json.Value) Allocator.Error![]const []const u8 {
    const efforts = try alloc.alloc([]const u8, items.len);
    var initialized: usize = 0;
    errdefer {
        for (efforts[0..initialized]) |effort| mem_utils.free(alloc, effort);
        mem_utils.free(alloc, efforts);
    }
    for (items) |item| {
        efforts[initialized] = try mem_utils.dupe(alloc, item.string);
        initialized += 1;
    }
    return efforts;
}

fn positive_limit(value: ?std.json.Value) ParseError!?u32 {
    const present = value orelse return null;
    if (present != .integer or present.integer <= 0 or present.integer > std.math.maxInt(u32)) return error.InvalidModelMetadata;
    return @intCast(present.integer);
}

fn optional_number(value: ?std.json.Value) ParseError!?f64 {
    const present = value orelse return null;
    const number: f64 = switch (present) {
        .float => |number| number,
        .integer => |number| @floatFromInt(number),
        else => return error.InvalidModelMetadata,
    };
    if (!std.math.isFinite(number)) return error.InvalidModelMetadata;
    return number;
}

fn optional_bool(value: ?std.json.Value) ParseError!?bool {
    const present = value orelse return null;
    if (present != .bool) return error.InvalidModelMetadata;
    return present.bool;
}

fn check_fields(value: std.json.Value, allowed: []const []const u8) ParseError!void {
    if (value != .object) return error.InvalidObject;
    if (value.object.count() > allowed.len) return error.UnknownField;
    for (value.object.keys()) |key| {
        for (allowed) |name| {
            if (std.mem.eql(u8, key, name)) break;
        } else return error.UnknownField;
    }
}

fn required(value: std.json.Value, name: []const u8) ParseError!std.json.Value {
    return value.object.get(name) orelse error.MissingField;
}

// Named connection IDs are ASCII [A-Za-z][A-Za-z0-9_-]*. Built-in names are
// reserved case-insensitively, matching the existing provider selector.
pub fn validate_id(id: []const u8) error{ LimitExceeded, InvalidProviderId, ReservedProviderId }!void {
    if (id.len > max_id_bytes) return error.LimitExceeded;
    if (id.len == 0 or !std.ascii.isAlphabetic(id[0])) return error.InvalidProviderId;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return error.InvalidProviderId;
    }
    for ([_][]const u8{ "gateway", "codex", "grok" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(id, reserved)) return error.ReservedProviderId;
    }
}

pub fn validate_model_id(id: []const u8) error{ LimitExceeded, InvalidModelId }!void {
    if (id.len > max_model_bytes) return error.LimitExceeded;
    if (id.len == 0 or !std.unicode.utf8ValidateSlice(id)) return error.InvalidModelId;
    if (std.mem.trim(u8, id, " \t\r\n").len != id.len) return error.InvalidModelId;
    for (id) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidModelId;
    }
}

/// Returns a borrow, removing only one optional trailing slash. No decoding,
/// case folding, default-port removal, or path-prefix rewriting is performed.
/// Plain http is accepted only for loopback hosts.
pub fn validate_url(url: []const u8) ParseError![]const u8 {
    if (url.len > max_url_bytes) return error.LimitExceeded;
    for (url) |byte| {
        if (byte <= 0x20 or byte >= 0x7f or byte == '\\') return error.InvalidBaseUrl;
    }
    const uri = std.Uri.parse(url) catch return error.InvalidBaseUrl;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return error.InvalidBaseUrl;
    const host = (uri.host orelse return error.InvalidBaseUrl).percent_encoded;
    if (host.len == 0) return error.InvalidBaseUrl;
    // Check the complete authority: Uri.parse alone accepts some malformed
    // bracket suffixes and parseInt accepts signs/underscores in ports.
    const rest = url[uri.scheme.len + 1 ..];
    if (!std.mem.startsWith(u8, rest, "//")) return error.InvalidBaseUrl;
    const authority = rest[2 .. 2 + (std.mem.findScalar(u8, rest[2..], '/') orelse rest.len - 2)];
    if (!std.mem.startsWith(u8, authority, host)) return error.InvalidBaseUrl;
    const port = authority[host.len..];
    if (port.len != 0) {
        if (port[0] != ':' or port.len < 2 or port.len > 6) return error.InvalidBaseUrl;
        for (port[1..]) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidBaseUrl;
        const number = std.fmt.parseInt(u16, port[1..], 10) catch return error.InvalidBaseUrl;
        if (number == 0) return error.InvalidBaseUrl;
    }
    if (host[0] == '[') {
        if (host.len < 3 or host[host.len - 1] != ']') return error.InvalidBaseUrl;
        _ = std.Io.net.Ip6Address.parse(host[1 .. host.len - 1], 0) catch return error.InvalidBaseUrl;
    } else {
        if (host.len > 253) return error.InvalidBaseUrl;
        var labels = std.mem.splitScalar(u8, host, '.');
        while (labels.next()) |label| {
            if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return error.InvalidBaseUrl;
            for (label) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') return error.InvalidBaseUrl;
        }
    }
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.InsecureBaseUrl;
        if (!std.mem.eql(u8, host, "127.0.0.1") and !std.mem.eql(u8, host, "[::1]") and !std.ascii.eqlIgnoreCase(host, "localhost")) return error.InsecureBaseUrl;
    }
    // Preserve encoded path bytes but reject malformed escapes and encoded
    // controls so later HTTP construction cannot reinterpret unsafe bytes.
    const path = uri.path.percent_encoded;
    var index: usize = 0;
    while (index < path.len) : (index += 1) {
        const byte = path[index];
        if (byte == '%') {
            if (path.len - index < 3) return error.InvalidBaseUrl;
            const decoded = std.fmt.parseInt(u8, path[index + 1 ..][0..2], 16) catch return error.InvalidBaseUrl;
            if (!std.ascii.isHex(path[index + 1]) or !std.ascii.isHex(path[index + 2]) or decoded < 0x20 or decoded == 0x7f) return error.InvalidBaseUrl;
            index += 2;
        } else if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "/-._~!$&'()*+,;=:@", byte) == null) return error.InvalidBaseUrl;
    }
    return if (std.mem.endsWith(u8, url, "/")) url[0 .. url.len - 1] else url;
}

/// Anthropic accepts a URL copied with or without its versioned path.
/// The canonical prefix is idempotent and leaves the authority untouched.
pub fn validate_base_url(protocol: Protocol, url: []const u8) ParseError![]const u8 {
    var base = try validate_url(url);
    if (protocol != .@"anthropic-messages") return base;
    const authority_start = std.mem.find(u8, base, "://").? + 3;
    const path_start = std.mem.findScalarPos(u8, base, authority_start, '/') orelse return base;
    base = std.mem.trimEnd(u8, base, "/");
    while (std.mem.endsWith(u8, base[path_start..], "/v1")) {
        base = std.mem.trimEnd(u8, base[0 .. base.len - 3], "/");
    }
    return base;
}

fn hash_part(hash: *std.crypto.hash.sha2.Sha256, part: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(part.len), .big);
    hash.update(&length);
    hash.update(part);
}

const test_json =
    \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1/","auth":{"type":"none"}},
    \\"router":{"protocol":"openai-chat-completions","base_url":"https://openrouter.ai/api/v1","auth":{"type":"bearer"},"tool_choice_mode":"send","reviewer_model":"openai/review","prompt_cache_key":false,"model_metadata":{"openai/gpt-4.1":{"context_window":8192,"max_output_tokens":1024,"supports_tool_use":true,"supports_vision":false,"supports_fast_mode":true,"reasoning_efforts":["low","high"]},"plain":{"supports_fast_mode":false,"reasoning_efforts":[]},"unknown":{}}}}
;

test "configured provider owns definitions and preserves unknown metadata" {
    const alloc = std.testing.allocator;
    const input = try alloc.dupe(u8, test_json);
    var registry = try Registry.parse_json(alloc, input);
    alloc.free(input);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), registry.definitions.len);
    const local = registry.get("local").?;
    try std.testing.expectEqual(Auth.none, local.auth);
    try std.testing.expectEqual(ToolChoiceMode.omit, local.tool_choice_mode);
    try std.testing.expect(local.reviewer_model == null);
    try std.testing.expect(local.prompt_cache_key);
    const chat = try local.endpoint_url(alloc);
    defer alloc.free(chat);
    try std.testing.expectEqualStrings("http://localhost:11434/v1/chat/completions", chat);
    const router = registry.get("router").?;
    try std.testing.expectEqual(Auth.bearer, router.auth);
    try std.testing.expectEqualStrings("openai/review", router.reviewer_model.?);
    try std.testing.expectEqual(ToolChoiceMode.send, router.tool_choice_mode);
    try std.testing.expect(!router.prompt_cache_key);
    const metadata = router.model("openai/gpt-4.1").?;
    try std.testing.expectEqual(@as(?u32, 8192), metadata.context_window);
    try std.testing.expectEqual(@as(?u32, 1024), metadata.max_output_tokens);
    try std.testing.expectEqual(@as(?bool, true), metadata.supports_tool_use);
    try std.testing.expectEqual(@as(?bool, false), metadata.supports_vision);
    try std.testing.expectEqual(@as(?bool, true), metadata.supports_fast_mode);
    try std.testing.expectEqual(@as(usize, 2), metadata.reasoning_efforts.?.len);
    try std.testing.expectEqualStrings("low", metadata.reasoning_efforts.?[0]);
    try std.testing.expectEqualStrings("high", metadata.reasoning_efforts.?[1]);
    try std.testing.expectEqual(@as(usize, 0), router.model("plain").?.reasoning_efforts.?.len);
    try std.testing.expectEqual(@as(?bool, false), router.model("plain").?.supports_fast_mode);
    const unknown = router.model("unknown").?;
    try std.testing.expect(unknown.context_window == null and unknown.max_output_tokens == null);
    try std.testing.expect(unknown.supports_tool_use == null and unknown.supports_vision == null);
    try std.testing.expect(unknown.supports_fast_mode == null);
    try std.testing.expect(unknown.reasoning_efforts == null);
    try std.testing.expect(router.model("missing") == null);
    try std.testing.expect(registry.get("Router") == null);
}

test "configured provider computer metadata preserves all overrides and unspecified models" {
    const alloc = std.testing.allocator;
    const json = "{\"p\":{\"protocol\":\"anthropic-messages\",\"base_url\":\"https://example.com\",\"auth\":{\"type\":\"none\"},\"model_metadata\":{\"off\":{\"computer\":\"none\"},\"toolset\":{\"computer\":\"anthropic_toolset\"},\"legacy\":{\"computer\":\"anthropic_20251124\"},\"responses\":{\"computer\":\"openai_computer\"},\"unspecified\":{}}}}";
    var registry = try Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);
    const definition = registry.get("p").?;
    try std.testing.expectEqual(@as(?model_capabilities.Computer, .none), definition.model("off").?.computer);
    try std.testing.expectEqual(@as(?model_capabilities.Computer, .anthropic_toolset), definition.model("toolset").?.computer);
    try std.testing.expectEqual(@as(?model_capabilities.Computer, .anthropic_20251124), definition.model("legacy").?.computer);
    try std.testing.expectEqual(@as(?model_capabilities.Computer, .openai_computer), definition.model("responses").?.computer);
    try std.testing.expectEqual(@as(?model_capabilities.Computer, null), definition.model("unspecified").?.computer);
}

test "model references split at the first slash against configured providers" {
    const alloc = std.testing.allocator;
    var registry = try Registry.parse_json(alloc, test_json);
    defer registry.deinit(alloc);

    const cases = [_][3][]const u8{
        .{ "router/openai/gpt-4.1", "router", "openai/gpt-4.1" },
        .{ "local/qwen3:8b", "local", "qwen3:8b" },
        .{ "local/vendor/model:tag", "local", "vendor/model:tag" },
    };
    for (cases) |case| {
        const ref = try ModelRef.parse(registry, case[0]);
        try std.testing.expectEqualStrings(case[1], ref.provider_id);
        try std.testing.expectEqualStrings(case[2], ref.model);
        try std.testing.expectEqualStrings(case[1], ModelRef.parse_argument(registry, case[0]).?.provider_id);
    }

    // Provider-required contexts reject bare, unknown, and malformed references.
    try std.testing.expectError(error.InvalidModelRef, ModelRef.parse(registry, "bare-model"));
    try std.testing.expectError(error.InvalidModelRef, ModelRef.parse(registry, "local:qwen3"));
    try std.testing.expectError(error.InvalidModelRef, ModelRef.parse(registry, "/model"));
    try std.testing.expectError(error.InvalidModelId, ModelRef.parse(registry, "local/"));
    try std.testing.expectError(error.UnknownProvider, ModelRef.parse(registry, "openai/gpt-4.1"));
    try std.testing.expectError(error.UnknownProvider, ModelRef.parse(registry, "Router/x"));

    // Bare-accepting contexts treat an unknown prefix as part of the model ID.
    for ([_][]const u8{ "openai/gpt-4.1", "llama3:8b", "bare-model", "local/" }) |raw| {
        try std.testing.expect(ModelRef.parse_argument(registry, raw) == null);
    }

    const canonical = try (ModelRef{ .provider_id = "local", .model = "vendor/model:tag" }).format_alloc(alloc);
    defer alloc.free(canonical);
    try std.testing.expectEqualStrings("local/vendor/model:tag", canonical);
    const round_trip = try ModelRef.parse(registry, canonical);
    try std.testing.expectEqualStrings("vendor/model:tag", round_trip.model);
}

test "configured provider registry canonicalizes Anthropic endpoint prefixes only" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { protocol: Protocol, url: []const u8, base: []const u8, endpoint: []const u8, models: []const u8 }{
        .{ .protocol = .@"anthropic-messages", .url = "https://example.com", .base = "https://example.com", .endpoint = "/v1/messages", .models = "/v1/models" },
        .{ .protocol = .@"anthropic-messages", .url = "https://example.com/v1", .base = "https://example.com", .endpoint = "/v1/messages", .models = "/v1/models" },
        .{ .protocol = .@"anthropic-messages", .url = "https://example.com/proxy/v1/", .base = "https://example.com/proxy", .endpoint = "/v1/messages", .models = "/v1/models" },
        .{ .protocol = .@"openai-chat-completions", .url = "https://example.com/v1", .base = "https://example.com/v1", .endpoint = "/chat/completions", .models = "/models" },
        .{ .protocol = .@"openai-responses", .url = "https://example.com/v1", .base = "https://example.com/v1", .endpoint = "/responses", .models = "/models" },
    };
    for (cases) |case| {
        const json = try std.fmt.allocPrint(alloc, "{{\"test-provider\":{{\"protocol\":\"{s}\",\"base_url\":\"{s}\",\"auth\":{{\"type\":\"none\"}}}}}}", .{ @tagName(case.protocol), case.url });
        defer alloc.free(json);
        var registry = try Registry.parse_json(alloc, json);
        defer registry.deinit(alloc);
        const definition = registry.get("test-provider").?;
        try std.testing.expectEqualStrings(case.base, definition.base_url);
        const endpoint = try definition.endpoint_url(alloc);
        defer alloc.free(endpoint);
        const models = try definition.models_url(alloc);
        defer alloc.free(models);
        try std.testing.expectEqualStrings(case.base, endpoint[0..case.base.len]);
        try std.testing.expectEqualStrings(case.endpoint, endpoint[case.base.len..]);
        try std.testing.expectEqualStrings(case.base, models[0..case.base.len]);
        try std.testing.expectEqualStrings(case.models, models[case.base.len..]);
    }
}

test "configured provider URL policy and prefix normalization" {
    const valid = [_][2][]const u8{
        .{ "https://example.com", "https://example.com" },
        .{ "https://example.com/", "https://example.com" },
        .{ "https://example.com/api/v1/", "https://example.com/api/v1" },
        .{ "https://example.com/a//b/%2f/", "https://example.com/a//b/%2f" },
        .{ "http://localhost", "http://localhost" },
        .{ "http://127.0.0.1:80/v1", "http://127.0.0.1:80/v1" },
        .{ "http://[::1]:65535/v1", "http://[::1]:65535/v1" },
        .{ "HTTPS://Example.com/API/V1", "HTTPS://Example.com/API/V1" },
        .{ "https://[2001:db8::1]/v1", "https://[2001:db8::1]/v1" },
    };
    for (valid) |pair| try std.testing.expectEqualStrings(pair[1], try validate_url(pair[0]));
    const invalid = [_][]const u8{
        "",                          "https:/example.com",      "https://",                  "https://user:secret@example.com", "https://@example.com",      "https://example.com?",  "https://example.com#",
        "https://example.com/\r\nx", "https://example.com/a b", "https://example.com\\evil", "https://example.com/%0a",         "https://example.com/%7f",   "https://example.com/%", "https://example.com/%zz",
        "https://example.com:",      "https://example.com:+80", "https://example.com:-1",    "https://example.com:8_0",         "https://example.com:65536", "https://example.com:0", "https://example.com:abc",
        "https://[::1]extra",        "https://[::1]extra:80",   "https://[not-ip]:80",       "https://::1",                     "https://%6cocalhost",       "https://bad..host",     "https://-bad.host",
        "https://bad_host",
    };
    for (invalid) |url| try std.testing.expectError(error.InvalidBaseUrl, validate_url(url));
    const insecure = [_][]const u8{ "http://example.com", "ftp://example.com", "http://127.0.0.2", "http://127.1", "http://2130706433", "http://localhost.evil", "http://[::ffff:127.0.0.1]", "http://[0:0:0:0:0:0:0:1]" };
    for (insecure) |url| try std.testing.expectError(error.InsecureBaseUrl, validate_url(url));
}

test "configured provider binding identity separates name endpoint and auth kind" {
    var registry = try Registry.parse_json(std.testing.allocator, test_json);
    defer registry.deinit(std.testing.allocator);
    const original = registry.get("router").?.*;
    const identity = original.binding_identity();
    var changed = original;
    changed.id = "other";
    try std.testing.expect(!std.mem.eql(u8, &identity, &changed.binding_identity()));
    changed = original;
    changed.base_url = "https://example.com/api/v1";
    try std.testing.expect(!std.mem.eql(u8, &identity, &changed.binding_identity()));
    changed = original;
    changed.auth = .x_api_key;
    try std.testing.expect(!std.mem.eql(u8, &identity, &changed.binding_identity()));
    changed.auth = .none;
    try std.testing.expect(!std.mem.eql(u8, &identity, &changed.binding_identity()));
    changed = original;
    changed.protocol = .@"openai-responses";
    const responses = changed.binding_identity();
    try std.testing.expect(!std.mem.eql(u8, &identity, &responses));
    changed.protocol = .@"anthropic-messages";
    try std.testing.expect(!std.mem.eql(u8, &identity, &changed.binding_identity()));
    try std.testing.expect(!std.mem.eql(u8, &responses, &changed.binding_identity()));
    changed = original;
    changed.base_url = try validate_url("https://openrouter.ai/api/v1/");
    try std.testing.expectEqual(identity, changed.binding_identity());
}

test "configured provider parses every protocol and derives its endpoint" {
    const alloc = std.testing.allocator;
    var registry = try Registry.parse_json(alloc,
        \\{"chat":{"protocol":"openai-chat-completions","base_url":"https://example.com/v1/","auth":{"type":"bearer"}},
        \\"resp":{"protocol":"openai-responses","base_url":"https://example.com/v1","auth":{"type":"bearer"}},
        \\"claude":{"protocol":"anthropic-messages","base_url":"https://api.anthropic.com/","auth":{"type":"x-api-key"}}}
    );
    defer registry.deinit(alloc);
    const cases = [_]struct { id: []const u8, protocol: Protocol, url: []const u8 }{
        .{ .id = "chat", .protocol = .@"openai-chat-completions", .url = "https://example.com/v1/chat/completions" },
        .{ .id = "resp", .protocol = .@"openai-responses", .url = "https://example.com/v1/responses" },
        .{ .id = "claude", .protocol = .@"anthropic-messages", .url = "https://api.anthropic.com/v1/messages" },
    };
    for (cases) |case| {
        const definition = registry.get(case.id).?;
        try std.testing.expectEqual(case.protocol, definition.protocol);
        const url = try definition.endpoint_url(alloc);
        defer alloc.free(url);
        try std.testing.expectEqualStrings(case.url, url);
    }
    try std.testing.expectEqual(Auth.bearer, registry.get("resp").?.auth);
    try std.testing.expectEqual(Auth.x_api_key, registry.get("claude").?.auth);
    for ([_][]const u8{ "openai-chat", "OpenAI-Responses", "anthropic", "" }) |name| {
        const json = try std.fmt.allocPrint(alloc, "{{\"local\":{{\"protocol\":\"{s}\",\"base_url\":\"https://example.com\",\"auth\":{{\"type\":\"none\"}}}}}}", .{name});
        defer alloc.free(json);
        try std.testing.expectError(error.InvalidProtocol, Registry.parse_json(alloc, json));
    }
}

test "configured provider duplicate keys are rejected before Value loses evidence" {
    for ([_][]const u8{
        "{\"local\":{},\"local\":{}}",
        "{\"local\":{\"protocol\":1,\"protocol\":2}}",
        "{\"local\":{\"auth\":{\"type\":\"none\",\"type\":\"bearer\"}}}",
        "{\"local\":{\"model_metadata\":{\"model\":{},\"model\":{}}}}",
        "{\"local\":{\"model_metadata\":{\"model\":{\"supports_vision\":true,\"supports_vision\":false}}}}",
        "{\"local\":{\"model_metadata\":{\"model\":{\"supports_fast_mode\":true,\"supports_fast_mode\":false}}}}",
        "{\"local\":{},\"lo\\u0063al\":{}}",
        "{\"p\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"model\":{\"computer\":\"none\",\"computer\":\"anthropic_toolset\"}}}}",
    }) |json| try std.testing.expectError(error.DuplicateField, Registry.parse_json(std.testing.allocator, json));
}

fn test_allocations(alloc: Allocator) !void {
    var registry = try Registry.parse_json(alloc, test_json);
    defer registry.deinit(alloc);
    const definition = registry.get("router").?;
    const chat = try definition.endpoint_url(alloc);
    defer mem_utils.free(alloc, chat);
    _ = definition.binding_identity();
}

test "configured provider allocation failures release partial registry and URLs" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, test_allocations, .{});
}

const test_required_fields = "\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"none\"}";

test "configured provider parses optional Chat Completions wire controls" {
    const alloc = std.testing.allocator;
    const json = "{\"local\":{" ++ test_required_fields ++
        ",\"model_metadata\":{\"minimum\":{\"temperature\":0,\"top_p\":0.5,\"max_tokens\":1}," ++
        "\"maximum\":{\"temperature\":2.0,\"top_p\":1,\"max_tokens\":4294967295,\"max_output_tokens\":10},\"defaults\":{}}}}";
    var registry = try Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);
    const definition = registry.get("local").?;
    const minimum = definition.model("minimum").?;
    try std.testing.expectEqual(@as(?f64, 0), minimum.temperature);
    try std.testing.expectEqual(@as(?f64, 0.5), minimum.top_p);
    try std.testing.expectEqual(@as(?u32, 1), minimum.max_tokens);
    try std.testing.expectEqual(@as(?bool, null), minimum.supports_vision);
    const maximum = definition.model("maximum").?;
    try std.testing.expectEqual(@as(?f64, 2), maximum.temperature);
    try std.testing.expectEqual(@as(?f64, 1), maximum.top_p);
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), maximum.max_tokens);
    try std.testing.expectEqual(@as(?u32, 10), maximum.max_output_tokens);
    try std.testing.expectEqual(@as(?bool, null), maximum.supports_vision);
    const defaults = definition.model("defaults").?;
    try std.testing.expect(defaults.temperature == null and defaults.top_p == null and defaults.max_tokens == null);
}

test "configured provider rejects invalid Chat Completions wire controls" {
    const prefix = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{";
    inline for (.{
        "\"temperature\":-0.1", "\"temperature\":2.1", "\"temperature\":1e999", "\"temperature\":\"1\"",
        "\"top_p\":0",          "\"top_p\":1.1",       "\"top_p\":1e999",       "\"top_p\":null",
        "\"max_tokens\":0",     "\"max_tokens\":-1",   "\"max_tokens\":1.5",    "\"max_tokens\":4294967296",
    }) |field| try std.testing.expectError(error.InvalidModelMetadata, Registry.parse_json(std.testing.allocator, prefix ++ field ++ "}}}}"));
}

test "configured provider invalid schemas fail explicitly" {
    const cases = [_]struct { json: []const u8, err: ParseError }{
        .{ .json = "{", .err = error.InvalidJson },
        .{ .json = "null", .err = error.InvalidObject },
        .{ .json = "[]", .err = error.InvalidObject },
        .{ .json = "{\"\":{}}", .err = error.InvalidProviderId },
        .{ .json = "{\"1local\":{}}", .err = error.InvalidProviderId },
        .{ .json = "{\"local.host\":{}}", .err = error.InvalidProviderId },
        .{ .json = "{\"local/host\":{}}", .err = error.InvalidProviderId },
        .{ .json = "{\" local\":{}}", .err = error.InvalidProviderId },
        .{ .json = "{\"GATEWAY\":{}}", .err = error.ReservedProviderId },
        .{ .json = "{\"codex\":{}}", .err = error.ReservedProviderId },
        .{ .json = "{\"Grok\":{}}", .err = error.ReservedProviderId },
        .{ .json = "{\"local\":null}", .err = error.InvalidObject },
        .{ .json = "{\"local\":{}}", .err = error.MissingField },
        .{ .json = "{\"local\":{\"protocol\":\"responses\"}}", .err = error.InvalidProtocol },
        .{ .json = "{\"local\":{\"protocol\":false}}", .err = error.InvalidProtocol },
        .{ .json = "{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":null}}", .err = error.InvalidBaseUrl },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"secret\":\"not-allowed\"}}", .err = error.UnknownField },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"tool_choice_mode\":\"auto\"}}", .err = error.InvalidToolChoiceMode },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"tool_choice_mode\":null}}", .err = error.InvalidToolChoiceMode },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"reviewer_model\":null}}", .err = error.InvalidModelId },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"reviewer_model\":\"\"}}", .err = error.InvalidModelId },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"reviewer_model\":\"bad\\nmodel\"}}", .err = error.InvalidModelId },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"prompt_cache_key\":\"yes\"}}", .err = error.InvalidPromptCacheKey },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"prompt_cache_key\":null}}", .err = error.InvalidPromptCacheKey },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":null}}", .err = error.InvalidObject },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"\":{}}}}", .err = error.InvalidModelId },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":[]}}}", .err = error.InvalidObject },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"context_window\":0}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"context_window\":-1}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"context_window\":1.5}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"context_window\":4294967296}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"max_output_tokens\":null}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"max_output_tokens\":\"10\"}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"context_window\":1,\"max_output_tokens\":1}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"context_window\":2,\"max_output_tokens\":3}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"supports_tool_use\":1}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"supports_vision\":null}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"supports_fast_mode\":1}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"supports_fast_mode\":\"true\"}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"supports_fast_mode\":null}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"supports_fast_mode\":[]}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"supports_fast_mode\":{}}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"supports_search\":true}}}}", .err = error.UnknownField },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"reasoning_efforts\":\"high\"}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"reasoning_efforts\":[1]}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"reasoning_efforts\":[\"very high\"]}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"reasoning_efforts\":[\"\"]}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"reasoning_efforts\":[\"auto\"]}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"reasoning_efforts\":[\"high\",\"high\"]}}}}", .err = error.InvalidModelMetadata },
        .{ .json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"m\":{\"reasoning_efforts\":[\"a\",\"b\",\"c\",\"d\",\"e\",\"f\",\"g\",\"h\",\"i\",\"j\",\"k\",\"l\",\"m\",\"n\",\"o\",\"p\",\"q\"]}}}}", .err = error.InvalidModelMetadata },
    };
    for (cases) |case| try std.testing.expectError(case.err, Registry.parse_json(std.testing.allocator, case.json));
    for ([_][]const u8{ "null", "true", "0", "[]", "{}", "\"\"", "\"computer\"", "\"Anthropic_toolset\"", "\"anthropic_toolset \"" }) |value| {
        const json = try std.fmt.allocPrint(std.testing.allocator, "{{\"p\":{{{s},\"model_metadata\":{{\"model\":{{\"computer\":{s}}}}}}}}}", .{ test_required_fields, value });
        defer std.testing.allocator.free(json);
        try std.testing.expectError(error.InvalidModelMetadata, Registry.parse_json(std.testing.allocator, json));
    }
}

test "configured provider auth admits stored keys but rejects legacy environment slots" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { json: []const u8, err: ParseError }{
        .{ .json = "null", .err = error.InvalidObject },
        .{ .json = "{}", .err = error.MissingField },
        .{ .json = "{\"type\":false}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"basic\"}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"none\",\"env\":\"KEY\"}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"none\",\"env\":null}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"bearer\",\"env\":null}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"bearer\",\"env\":\"KEY\"}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"x-api-key\",\"env\":\"KEY\"}", .err = error.InvalidAuth },
        .{ .json = "{\"type\":\"bearer\",\"command\":\"get-key\"}", .err = error.UnknownField },
    };
    for (cases) |case| {
        const json = try std.fmt.allocPrint(alloc, "{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com\",\"auth\":{s}}}}}", .{case.json});
        defer alloc.free(json);
        try std.testing.expectError(case.err, Registry.parse_json(alloc, json));
    }
    var registry = try Registry.parse_json(alloc,
        \\{"a":{"protocol":"openai-chat-completions","base_url":"https://example.com","auth":{"type":"bearer"}},
        \\"b":{"protocol":"anthropic-messages","base_url":"https://example.com","auth":{"type":"x-api-key"}}}
    );
    defer registry.deinit(alloc);
    try std.testing.expectEqual(Auth.bearer, registry.get("a").?.auth);
    try std.testing.expectEqual(Auth.x_api_key, registry.get("b").?.auth);
}

test "configured provider scalar bounds and minimum input budget" {
    try validate_id("a" ** max_id_bytes);
    try validate_id("Local_2-test");
    try std.testing.expectError(error.LimitExceeded, validate_id("a" ** (max_id_bytes + 1)));
    try validate_model_id("m" ** max_model_bytes);
    try validate_model_id("vendor/model:tag");
    try validate_model_id("model with internal spaces");
    try std.testing.expectError(error.InvalidModelId, validate_model_id(" leading"));
    try std.testing.expectError(error.InvalidModelId, validate_model_id("trailing "));
    try std.testing.expectError(error.LimitExceeded, validate_model_id("m" ** (max_model_bytes + 1)));
    try std.testing.expectError(error.InvalidModelId, validate_model_id("bad\xff"));
    const prefix = "https://example.com/";
    _ = try validate_url(prefix ++ "a" ** (max_url_bytes - prefix.len));
    try std.testing.expectError(error.LimitExceeded, validate_url(prefix ++ "a" ** (max_url_bytes - prefix.len + 1)));

    const alloc = std.testing.allocator;
    const json = "{\"local\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"small\":{\"context_window\":2,\"max_output_tokens\":1},\"large\":{\"context_window\":4294967295},\"output-only\":{\"max_output_tokens\":1}}}}";
    var registry = try Registry.parse_json(alloc, json);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), registry.get("local").?.model("large").?.context_window);
    try std.testing.expect(registry.get("local").?.model("output-only").?.context_window == null);
}

test "configured provider registry model count and raw input bounds" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();
    const parsed = try std.json.parseFromSlice(std.json.Value, scratch, "{" ++ test_required_fields ++ "}", .{});
    var providers: std.json.Value = .{ .object = .empty };
    for (0..max_providers) |index| {
        try providers.object.put(scratch, try std.fmt.allocPrint(scratch, "local{d}", .{index}), parsed.value);
    }
    var registry = try Registry.parse(alloc, providers);
    registry.deinit(alloc);
    try providers.object.put(scratch, "overflow", parsed.value);
    try std.testing.expectError(error.LimitExceeded, Registry.parse(alloc, providers));

    var metadata: std.json.Value = .{ .object = .empty };
    for (0..max_models) |index| {
        try metadata.object.put(scratch, try std.fmt.allocPrint(scratch, "model/{d}", .{index}), .{ .object = .empty });
    }
    var definition = parsed.value;
    try definition.object.put(scratch, "model_metadata", metadata);
    var one: std.json.Value = .{ .object = .empty };
    try one.object.put(scratch, "local", definition);
    registry = try Registry.parse(alloc, one);
    registry.deinit(alloc);
    try metadata.object.put(scratch, "overflow", .{ .object = .empty });
    try definition.object.put(scratch, "model_metadata", metadata);
    try one.object.put(scratch, "local", definition);
    try std.testing.expectError(error.LimitExceeded, Registry.parse(alloc, one));

    const raw = try alloc.alloc(u8, max_json_bytes + 1);
    defer alloc.free(raw);
    @memset(raw, ' ');
    raw[0] = '{';
    raw[1] = '}';
    registry = try Registry.parse_json(alloc, raw[0..max_json_bytes]);
    registry.deinit(alloc);
    try std.testing.expectError(error.LimitExceeded, Registry.parse_json(alloc, raw));
    registry = try Registry.parse_json(alloc, "{}");
    registry.deinit(alloc);
    registry.deinit(alloc);
}

fn test_invalid_allocations(alloc: Allocator) !void {
    const json = "{\"first\":{" ++ test_required_fields ++ "},\"second\":{" ++ test_required_fields ++ ",\"model_metadata\":{\"valid\":{},\"invalid\":{\"max_output_tokens\":0}}}}";
    var registry = Registry.parse_json(alloc, json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidModelMetadata => return,
        else => return err,
    };
    defer registry.deinit(alloc);
    return error.TestUnexpectedResult;
}

test "configured provider validation failures release earlier definitions and models" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, test_invalid_allocations, .{});
}

test "configured provider snapshot retains model policy independently under allocation failures" {
    const Case = struct {
        fn run(alloc: Allocator) !void {
            var copied: Registry = undefined;
            {
                var source = try Registry.parse_json(alloc,
                    \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost/v1","auth":{"type":"bearer"},"reviewer_model":"review-model","model_metadata":{"turn-model":{"context_window":65536,"temperature":0.75,"top_p":0.5,"max_tokens":512,"supports_vision":false,"reasoning_efforts":["low","high"]}}}}
                );
                defer source.deinit(alloc);
                source.search_model = try (ModelRef{ .provider_id = "local", .model = "turn-model" }).dupe(alloc);
                copied = try source.dupe(alloc);
            }
            defer copied.deinit(alloc);
            const provider = copied.get("local").?;
            try std.testing.expectEqual(Auth.bearer, provider.auth);
            try std.testing.expectEqualStrings("review-model", provider.reviewer_model.?);
            const model = provider.model("turn-model").?;
            try std.testing.expectEqual(@as(?u32, 65536), model.context_window);
            try std.testing.expectEqual(@as(?f64, 0.75), model.temperature);
            try std.testing.expectEqual(@as(?f64, 0.5), model.top_p);
            try std.testing.expectEqual(@as(?u32, 512), model.max_tokens);
            try std.testing.expectEqual(@as(?bool, false), model.supports_vision);
            try std.testing.expectEqual(@as(usize, 2), model.reasoning_efforts.?.len);
            try std.testing.expectEqualStrings("low", model.reasoning_efforts.?[0]);
            try std.testing.expectEqualStrings("high", model.reasoning_efforts.?[1]);
            try std.testing.expectEqualStrings("local", copied.search_model.?.provider_id);
            try std.testing.expectEqualStrings("turn-model", copied.search_model.?.model);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}
