const std = @import("std");
const configured_provider = @import("../config/configured_provider.zig");
const session_usage = @import("../session/session_usage.zig");
const web_search_contract = @import("web_search_contract.zig");
const web_search_policy = @import("web_search_policy.zig");

const Allocator = std.mem.Allocator;

/// The configured `search_model` route one search executes against. The
/// definition borrows the provider registry, which outlives every search.
pub const Inputs = struct {
    definition: ?*const configured_provider.Definition = null,
    model: []const u8 = "",
    /// Explicit credential bytes; null resolves the definition's auth slot
    /// from the environment at request time.
    credential: ?[]const u8 = null,
    usage: ?*session_usage.Usage = null,
    usage_allocator: Allocator = std.heap.c_allocator,
};

/// Backends are chosen per route because hosted search features differ by
/// protocol; null keeps the policy's default order.
pub const PreferredBackendsFn = *const fn (?*anyopaque, Inputs) anyerror!?[]const web_search_contract.SearchBackendId;

pub const ExecuteFn = *const fn (
    ?*anyopaque,
    Allocator,
    Inputs,
    web_search_contract.ProviderRequest,
    ?web_search_contract.ProgressFn,
    ?*anyopaque,
) anyerror!web_search_contract.ProviderResponse;

pub const Provider = struct {
    context: ?*anyopaque = null,
    policy: web_search_policy.WebSearchPolicy,
    input_overhead_bytes: usize = 0,
    preferred_backends_fn: PreferredBackendsFn,
    execute_fn: ExecuteFn,

    pub fn preferredBackends(self: Provider, inputs: Inputs) !?[]const web_search_contract.SearchBackendId {
        return self.preferred_backends_fn(self.context, inputs);
    }

    pub fn execute(
        self: Provider,
        alloc: Allocator,
        inputs: Inputs,
        request: web_search_contract.ProviderRequest,
        on_progress: ?web_search_contract.ProgressFn,
        progress_ctx: ?*anyopaque,
    ) !web_search_contract.ProviderResponse {
        return self.execute_fn(self.context, alloc, inputs, request, on_progress, progress_ctx);
    }
};
