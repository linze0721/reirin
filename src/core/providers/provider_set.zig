const std = @import("std");
const stream_provider = @import("../agent/stream_provider.zig");
const model_provider = @import("../config/model_provider.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const configured_provider = @import("../config/configured_provider.zig");
const gateway_provider = @import("gateway_provider.zig");
const web_search_provider = @import("../tooling/web_search_provider.zig");
const auto_classifier = @import("../permissions/auto_classifier.zig");
const review_engine = @import("../config/review_engine.zig");
const model_catalog = @import("model_catalog.zig");
const config_runtime = @import("../config/config_runtime.zig");
const settings_store = @import("../config/settings_store.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

pub const Bundle = struct {
    pub const Capabilities = struct {
        reirin_search: bool = false,
        vision_fallback: bool = false,
        /// Wire protocol of the selected configured provider; null for
        /// host-managed bundles. Picks the snapcompact billing family.
        protocol: ?configured_provider.Protocol = null,
    };

    capabilities: Capabilities = .{},
    /// Low-cost model used for session title generation side calls.
    /// Null disables generated titles for the provider.
    title_model: ?[]const u8 = null,
    fallback_model_capabilities_fn: *const fn ([]const u8) model_capabilities.Capabilities = emptyModelCapabilities,
    agent_stream: ?stream_provider.Provider = null,
    cli_model_catalog: ?gateway_provider.CliModelCatalogProvider = null,
    model_catalog: ?model_catalog.Provider = null,
    permission_reviewer: ?auto_classifier.Provider = null,
    reirin_search: ?web_search_provider.Provider = null,

    pub fn agent_stream_or_unavailable(self: Bundle) stream_provider.Provider {
        return self.agent_stream orelse stream_provider.unavailable_provider;
    }

    /// Capabilities for a model absent from the fetched catalog: the catalog
    /// provider's synchronous lookup when it has one (configured providers
    /// report their protocol defaults), otherwise the bundle's static fallback.
    pub fn fallbackModelCapabilities(self: Bundle, model: []const u8) model_capabilities.Capabilities {
        if (self.model_catalog) |catalog| if (catalog.lookupCapabilities(model)) |capabilities| return capabilities;
        return self.fallback_model_capabilities_fn(model);
    }
};

fn emptyModelCapabilities(_: []const u8) model_capabilities.Capabilities {
    return .{};
}

/// A configured `provider:model` route resolved against the registry.
/// Borrows the registry that owns `definition`.
pub const Route = struct {
    provider: model_provider.ProviderId,
    definition: *const configured_provider.Definition,
    bundle: Bundle,
    model: []const u8,
};

pub const ConfiguredFactory = struct {
    context: *anyopaque,
    bundle_fn: *const fn (*anyopaque, *const configured_provider.Definition) Bundle,
};

/// Every provider is a user-configured connection; `select` binds the
/// identity against `definitions` and dispatches through `configured_fn`.
pub const Set = struct {
    definitions: []const configured_provider.Definition = &.{},
    /// Borrowed from the same registry as `definitions`; null = unavailable.
    search_model: ?configured_provider.ModelRef = null,
    vision_model: ?configured_provider.ModelRef = null,
    configured_fn: ?*const fn (*const configured_provider.Definition) Bundle = null,
    /// Executes `web_search` through `search_model`'s hosted search tool.
    search_provider: ?web_search_provider.Provider = null,
    /// Host-managed surfaces (JS SDK) supply one fixed bundle instead of a
    /// registry; it serves every provider identity.
    host_bundle: ?Bundle = null,
    /// Hosts that own transport but use the registry (Node-API) build each
    /// bundle with per-runtime context; takes precedence over `configured_fn`.
    host_configured: ?ConfiguredFactory = null,
    /// Host-managed surfaces (SDK) pass the settings-shaped provider JSON
    /// (`providers`, `model`, optional `search_model`/`vision_model`) here;
    /// the minimal kernel parses it at initialize. Borrowed for the run.
    host_settings_json: ?[]const u8 = null,

    fn bundleFor(self: Set, definition: *const configured_provider.Definition) ?Bundle {
        if (self.host_configured) |factory| return factory.bundle_fn(factory.context, definition);
        const factory = self.configured_fn orelse return null;
        return factory(definition);
    }

    pub fn select(self: Set, provider: model_provider.ProviderId) Bundle {
        if (self.host_bundle) |bundle| return bundle;
        const definitions = self.registry();
        const bound = provider.bind(definitions) catch return .{};
        const definition = definitions.get(bound.label()).?;
        var bundle = self.bundleFor(definition) orelse return .{};
        bundle.capabilities.protocol = definition.protocol;
        if (self.searchRoute() != null) {
            bundle.capabilities.reirin_search = true;
            bundle.reirin_search = self.search_provider;
        }
        bundle.capabilities.vision_fallback = self.visionRoute() != null;
        return bundle;
    }

    pub fn registry(self: Set) configured_provider.Registry {
        return .{ .definitions = self.definitions };
    }

    /// Resolves `ref` to its bound provider and adapter bundle; null when the
    /// reference is unset, the provider is unknown, or no factory exists.
    pub fn route(self: Set, ref: ?configured_provider.ModelRef) ?Route {
        const target = ref orelse return null;
        const definitions = self.registry();
        const unbound = model_provider.parse(target.provider_id) orelse return null;
        const bound = unbound.bind(definitions) catch return null;
        const definition = definitions.get(target.provider_id).?;
        const bundle = self.bundleFor(definition) orelse return null;
        return .{ .provider = bound, .definition = definition, .bundle = bundle, .model = target.model };
    }

    /// Hosted web search exists only for protocols with a server-side search
    /// tool; Chat Completions has none.
    pub fn searchRoute(self: Set) ?Route {
        if (self.search_provider == null) return null;
        const resolved = self.route(self.search_model) orelse return null;
        return switch (resolved.definition.protocol) {
            .@"openai-chat-completions" => null,
            .@"openai-responses", .@"anthropic-messages" => resolved,
        };
    }

    /// Every configured protocol accepts inline images and structured output.
    pub fn visionRoute(self: Set) ?Route {
        const resolved = self.route(self.vision_model) orelse return null;
        if (resolved.bundle.agent_stream == null) return null;
        return resolved;
    }
};

/// One application-owned setting shared by root and child contexts. Publication
/// copies bounded model bytes; each review snapshots them before releasing the
/// mutex, so editing never waits for network IO or invalidates an active review.
/// Provider definitions are immutable and must outlive all review borrowers.
pub const ReviewModel = struct {
    mutex: std.Io.Mutex = .init,
    bytes: [settings_store.max_model_bytes]u8 = undefined,
    len: usize = 0,
    providers: Set = .{},
    engine: std.atomic.Value(review_engine.Engine) = .init(.model),

    /// UI-thread borrowed view, valid until the next UI-thread publication.
    pub fn value(self: *const ReviewModel) ?[]const u8 {
        return if (self.len == 0) null else self.bytes[0..self.len];
    }

    /// Call only with a validated model, after persistence succeeds (or during
    /// startup). No allocation or failure is possible at this publication point.
    pub fn set(self: *ReviewModel, model: ?[]const u8, providers: Set) void {
        const value_bytes = model orelse "";
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        @memcpy(self.bytes[0..value_bytes.len], value_bytes);
        self.len = value_bytes.len;
        self.providers = providers;
    }

    pub fn setEngine(self: *ReviewModel, engine: review_engine.Engine) void {
        self.engine.store(engine, .release);
    }

    pub fn currentEngine(self: *const ReviewModel) review_engine.Engine {
        return self.engine.load(.acquire);
    }

    pub fn resetSession(_: *ReviewModel) void {}

    pub fn source(self: *ReviewModel) auto_classifier.LiveProvider {
        return .{ .context = self, .review_fn = review };
    }

    /// The model reviewer for one review: the selected review model's
    /// provider, else the caller's root or child provider.
    const ModelPath = struct {
        model: []const u8,
        providers: Set,
        fallback: ?auto_classifier.Provider,

        fn provider(self: *ModelPath) auto_classifier.Provider {
            return .{ .context = self, .review_fn = reviewOnModel };
        }

        fn reviewOnModel(raw: ?*anyopaque, alloc: Allocator, input: auto_classifier.ProviderInput, request: auto_classifier.ReviewRequest) anyerror!auto_classifier.ParseOutcome {
            const self: *ModelPath = @ptrCast(@alignCast(raw.?));
            const selection = config_runtime.resolveModelArgument(self.providers.registry(), self.model);
            var routed_input = input;
            routed_input.reviewer_model = selection.model;
            if (selection.provider) |selected| {
                const reviewer = self.providers.select(selected).permission_reviewer orelse
                    return .{ .invalid = .reviewer_unconfigured };
                var credential = try auth_runtime.prepareCredential(alloc, selected) orelse
                    return .{ .invalid = .provider_failed };
                defer credential.deinit(alloc);
                routed_input.credential = credential.token;
                routed_input.credential_source = credential.source;
                routed_input.account_id = credential.accountId();
                routed_input.tenant = null;
                routed_input.endpoint = self.providers.registry().get(selected.label()).?.base_url;
                return reviewer.review_fn(reviewer.context, alloc, routed_input, request);
            }
            const reviewer = self.fallback orelse return .{ .invalid = .reviewer_unconfigured };
            return reviewer.review_fn(reviewer.context, alloc, routed_input, request);
        }
    };

    fn review(
        raw: *anyopaque,
        fallback: ?auto_classifier.Provider,
        alloc: Allocator,
        input: auto_classifier.ProviderInput,
        request: auto_classifier.ReviewRequest,
    ) !auto_classifier.ParseOutcome {
        const self: *ReviewModel = @ptrCast(@alignCast(raw));
        var bytes: [settings_store.max_model_bytes]u8 = undefined;
        self.mutex.lockUncancelable(io_mod.getIo());
        const len = self.len;
        @memcpy(bytes[0..len], self.bytes[0..len]);
        const providers = self.providers;
        self.mutex.unlock(io_mod.getIo());

        var model_path: ModelPath = .{ .model = bytes[0..len], .providers = providers, .fallback = fallback };
        return ModelPath.reviewOnModel(&model_path, alloc, input, request);
    }
};

test "provider set binds configured identities and fails closed on unknown providers" {
    const alloc = std.testing.allocator;
    var registry = try configured_provider.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"}}}
    );
    defer registry.deinit(alloc);
    const Fake = struct {
        fn bundle(definition: *const configured_provider.Definition) Bundle {
            return .{ .title_model = definition.id };
        }
    };
    const providers = Set{ .definitions = registry.definitions, .configured_fn = Fake.bundle };
    try std.testing.expectEqualStrings("local", providers.select(model_provider.parse("local").?).title_model.?);
    try std.testing.expect(providers.select(model_provider.parse("remote").?).title_model == null);
    try std.testing.expect(providers.select(.unselected).title_model == null);
    var changed = try model_provider.parse("local").?.bind(registry);
    changed.configured.binding.?[0] ^= 1;
    try std.testing.expect(providers.select(changed).title_model == null);
}

test "live review model routes configured slash references with their own credentials" {
    const test_env = @import("../shared/test_env.zig");
    const provider_keys = @import("../auth/provider_keys.zig");
    const Review = struct {
        expected_model: []const u8 = "",
        expected_provider: []const u8 = "",
        expected_credential: []const u8 = "",
        expected_endpoint: []const u8 = "",
        calls: usize = 0,
        fallback_calls: usize = 0,
        unavailable: bool = false,

        fn bundle(raw: *anyopaque, definition: *const configured_provider.Definition) Bundle {
            const self: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(std.mem.eql(u8, self.expected_provider, definition.id));
            return .{ .permission_reviewer = if (self.unavailable) null else .{ .context = self, .review_fn = review } };
        }

        fn review(raw: ?*anyopaque, _: Allocator, input: auto_classifier.ProviderInput, _: auto_classifier.ReviewRequest) !auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try std.testing.expectEqualStrings(self.expected_model, input.reviewer_model);
            try std.testing.expectEqualStrings(self.expected_credential, input.credential);
            try std.testing.expectEqualStrings(self.expected_endpoint, input.endpoint);
            try std.testing.expect(input.credential_source == .configured);
            try std.testing.expect(input.account_id == null);
            self.calls += 1;
            return .evidence_incomplete;
        }

        fn fallback(raw: ?*anyopaque, _: Allocator, _: auto_classifier.ProviderInput, _: auto_classifier.ReviewRequest) !auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.fallback_calls += 1;
            return .evidence_incomplete;
        }
    };
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try provider_keys.put(alloc, "router", "router-secret");
    try provider_keys.put(alloc, "local", "local-secret");
    const definitions =
        \\{"router":{"protocol":"openai-responses","base_url":"https://router.example/v1","auth":{"type":"bearer"}},
        \\"local":{"protocol":"anthropic-messages","base_url":"https://local.example","auth":{"type":"x-api-key"}}}
    ;
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", "{\"providers\":" ++ definitions ++ "}");
    var registry = try configured_provider.Registry.parse_json(alloc, definitions);
    defer registry.deinit(alloc);
    var fixture: Review = .{};
    const providers: Set = .{ .definitions = registry.definitions, .host_configured = .{ .context = &fixture, .bundle_fn = Review.bundle } };
    var selection: ReviewModel = .{};
    const classifier: auto_classifier.Classifier = .{
        .provider = .{ .context = &fixture, .review_fn = Review.fallback },
        .live_provider = selection.source(),
        .provider_input = .{ .credential = "conversation-secret", .endpoint = "https://conversation.example", .account_id = "conversation-account" },
    };
    const request: auto_classifier.ReviewRequest = .{
        .review_turn = .{ .model = "conversation-model", .pending_assistant = .{ .role = .assistant }, .target_call_id = "call", .origin = .root },
        .targets = &.{},
        .action = .{ .tool = .{ .tool_name = "test", .arguments_json = "{}" } },
    };
    fixture.expected_provider = "router";
    fixture.expected_model = "openai/gpt-4.1";
    fixture.expected_credential = "router-secret";
    fixture.expected_endpoint = "https://router.example/v1";
    selection.set("router/openai/gpt-4.1", providers);
    try std.testing.expect((try classifier.review(alloc, request)) == .evidence_incomplete);
    fixture.expected_provider = "local";
    fixture.expected_model = "vendor/model:tag";
    fixture.expected_credential = "local-secret";
    fixture.expected_endpoint = "https://local.example";
    selection.set("local/vendor/model:tag", providers);
    try std.testing.expect((try classifier.review(alloc, request)) == .evidence_incomplete);
    try std.testing.expectEqual(@as(usize, 2), fixture.calls);
    try std.testing.expectEqual(@as(usize, 0), fixture.fallback_calls);
    try std.testing.expectEqualStrings("conversation-secret", classifier.provider_input.credential);
    try std.testing.expectEqualStrings("https://conversation.example", classifier.provider_input.endpoint);

    fixture.unavailable = true;
    try std.testing.expectEqual(auto_classifier.InvalidReason.reviewer_unconfigured, (try classifier.review(alloc, request)).invalid);
    fixture.unavailable = false;
    try std.testing.expect(try provider_keys.remove(alloc, "local"));
    try std.testing.expectEqual(auto_classifier.InvalidReason.provider_failed, (try classifier.review(alloc, request)).invalid);
    try provider_keys.put(alloc, "local", "local-secret");
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json",
        \\{"providers":{"local":{"protocol":"anthropic-messages","base_url":"https://changed.example","auth":{"type":"x-api-key"}}}}
    );
    try std.testing.expectEqual(auto_classifier.InvalidReason.provider_failed, (try classifier.review(alloc, request)).invalid);
    try std.testing.expectEqual(@as(usize, 2), fixture.calls);
    try std.testing.expectEqual(@as(usize, 0), fixture.fallback_calls);
}
