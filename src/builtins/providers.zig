const provider_set = @import("../core/providers/provider_set.zig");
const configured_provider = @import("../core/config/configured_provider.zig");
const chat_completions = @import("../providers/chat_completions.zig");

/// Transport attempts for one provider request, including the first.
pub const retry_count: usize = 3;
/// Catalog endpoint label passed to model-catalog providers. Configured
/// catalogs come from `model_metadata`, so no request is made to it.
pub const models_path = "";

pub const native = provider_set.Set{
    .configured_fn = configured_bundle,
    .search_provider = @import("../providers/configured_search.zig").provider,
};

pub fn shutdown() void {
    @import("../providers/configured_http.zig").resetSharedTransport();
}

fn configured_bundle(definition: *const configured_provider.Definition) provider_set.Bundle {
    return switch (definition.protocol) {
        .@"openai-chat-completions" => chat_completions.bundle(definition),
        .@"openai-responses" => @import("../providers/responses_adapter.zig").bundle(definition),
        .@"anthropic-messages" => @import("../providers/anthropic_adapter.zig").bundle(definition),
    };
}
