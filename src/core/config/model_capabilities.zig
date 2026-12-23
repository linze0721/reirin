const std = @import("std");
const types = @import("../shared/types.zig");
const configured_provider = @import("configured_provider.zig");
const ComputerNativeTools = @import("computer_native_tools.zig").ComputerNativeTools;

pub const ResolvedProviderOptions = struct {
    reasoning: ?types.ReasoningEffort = null,
    fast: bool = false,
    parallel_tool_calls: ?bool = null,
};

pub const ReasoningEffortOptions = struct {
    /// Unused slots stay `.auto` so value equality is well defined.
    values: [types.ReasoningEffort.max_options]types.ReasoningEffort = @splat(.auto),
    len: usize = 0,

    pub fn fromSlice(source: []const types.ReasoningEffort) ReasoningEffortOptions {
        var result: ReasoningEffortOptions = .{};
        result.len = @min(source.len, result.values.len);
        for (source[0..result.len], 0..) |value, index| result.values[index] = value;
        return result;
    }

    pub fn slice(self: *const ReasoningEffortOptions) []const types.ReasoningEffort {
        return self.values[0..self.len];
    }
};

pub const ImageInputSupport = enum {
    unknown,
    non_native,
    native,
};

pub const Computer = enum {
    none,
    anthropic_toolset,
    anthropic_20251124,
    openai_computer,
};

const anthropic_20251124_models = [_][]const u8{
    "claude-opus-4-7",
    "claude-opus-4-6",
    "claude-sonnet-4-6",
    "claude-opus-4-5",
    "claude-opus-4-5-20251101",
};

/// Resolve the model's native computer wire format on its actual transport.
/// Null identifies gateway routing; a model ID alone must never enable it.
/// Explicit overrides win over the mode, but incompatible formats fail closed.
pub fn resolveComputer(protocol: ?configured_provider.Protocol, model: []const u8, override: ?Computer, mode: ComputerNativeTools) Computer {
    const transport = protocol orelse return .none;
    if (transport == .@"openai-chat-completions") return .none;
    const computer: Computer = override orelse switch (mode) {
        .on => computerDefault(model),
        .off => .none,
    };
    return switch (computer) {
        .none => .none,
        .anthropic_toolset, .anthropic_20251124 => if (transport == .@"anthropic-messages") computer else .none,
        .openai_computer => if (transport == .@"openai-responses") computer else .none,
    };
}

fn computerDefault(model: []const u8) Computer {
    // Official Claude API compatibility table (2026-10-23). Older models that
    // require computer_20250124 are intentionally outside the supported formats.
    // https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool
    const anthropic_toolset = [_][]const u8{
        "claude-fable-5-1",
        "claude-mythos-5-1",
        "claude-fable-5",
        "claude-mythos-5",
        "claude-opus-5-5",
        "claude-opus-5",
        "claude-sonnet-5-5",
        "claude-sonnet-5",
        "claude-opus-4-8",
        "claude-haiku-5-5",
    };
    for (anthropic_toolset) |id| if (std.mem.eql(u8, model, id)) return .anthropic_toolset;
    for (anthropic_20251124_models) |id| if (std.mem.eql(u8, model, id)) return .anthropic_20251124;
    // Documented models accepting the updated Responses computer tool. The
    // preview model instead requires a different, unsupported wire format.
    // https://openai.com/index/introducing-gpt-5-4/
    // https://openai.com/index/introducing-gpt-5-4-mini-and-nano/
    // https://developers.openai.com/api/docs/guides/tools-computer-use
    const openai_computer = [_][]const u8{ "gpt-5.4", "gpt-5.4-mini", "gpt-6-astra" };
    for (openai_computer) |id| if (std.mem.eql(u8, model, id)) return .openai_computer;
    return .none;
}

pub const GatewayMetadata = struct {
    supports_reasoning: bool = false,
    reasoning_efforts: ReasoningEffortOptions = .{},
    supports_fast_mode: bool = false,
    supports_tool_use: bool = false,
    supports_vision: bool = false,
    supports_file_input: bool = false,
    image_input_known: bool = true,
    supports_web_search: bool = false,
    supports_explicit_caching: bool = false,
    supports_implicit_caching: bool = false,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
};

pub const Capabilities = struct {
    supports_reasoning: bool = false,
    reasoning_efforts: ReasoningEffortOptions = .{},
    supports_fast_mode: bool = false,
    intrinsic_fast: bool = false,
    supports_tool_use: bool = false,
    /// Native JSON-object output on the selected transport, not inferred from a model ID.
    supports_json_object: bool = false,
    /// Native computer format, gated by the provider's selected transport.
    computer: Computer = .none,
    /// Raw settings override, kept separate so modes can replace inferred defaults.
    computer_override: ?Computer = null,
    supports_vision: bool = false,
    supports_file_input: bool = false,
    image_input_support: ImageInputSupport = .unknown,
    supports_web_search: bool = false,
    supports_explicit_caching: bool = false,
    supports_implicit_caching: bool = false,
    parallel_tool_calls: ?bool = null,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
};

pub const ResolveError = error{Cancelled};

pub const Resolver = struct {
    ctx: *anyopaque,
    resolve_fn: *const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        model: []const u8,
    ) ResolveError!Capabilities,

    pub fn resolve(self: Resolver, arena: std.mem.Allocator, model: []const u8) ResolveError!Capabilities {
        return self.resolve_fn(self.ctx, arena, model);
    }
};

pub fn mergeCapabilities(capabilities_value: Capabilities, gateway_metadata: ?GatewayMetadata) Capabilities {
    var capabilities = capabilities_value;
    if (gateway_metadata) |metadata| {
        capabilities.supports_reasoning = metadata.supports_reasoning or metadata.reasoning_efforts.len > 0;
        capabilities.reasoning_efforts = metadata.reasoning_efforts;
        capabilities.supports_fast_mode = metadata.supports_fast_mode;
        capabilities.supports_tool_use = metadata.supports_tool_use;
        if (metadata.image_input_known) {
            capabilities.supports_vision = metadata.supports_vision;
            capabilities.supports_file_input = metadata.supports_file_input;
            capabilities.image_input_support = if (metadata.supports_vision and metadata.supports_file_input)
                .native
            else
                .non_native;
        }
        capabilities.supports_web_search = metadata.supports_web_search;
        capabilities.supports_explicit_caching = metadata.supports_explicit_caching;
        capabilities.supports_implicit_caching = metadata.supports_implicit_caching;
        if (metadata.context_window) |window| capabilities.context_window = window;
        if (metadata.max_output_tokens) |tokens| capabilities.max_output_tokens = tokens;
    }
    return capabilities;
}

pub fn resolveCapabilities(model: []const u8, gateway_metadata: ?GatewayMetadata) Capabilities {
    return mergeCapabilities(capabilitiesForModel(model), gateway_metadata);
}

pub fn capabilitiesForModel(model: []const u8) Capabilities {
    return .{ .intrinsic_fast = std.mem.endsWith(u8, model, "-fast") };
}

pub fn resolveForApp(comptime App: type, app: *App, model: []const u8) Capabilities {
    const generic = capabilitiesForModel(model);
    var capabilities = if (comptime @hasDecl(App, "resolvedModelCapabilities"))
        app.resolvedModelCapabilities(model)
    else
        generic;
    capabilities.intrinsic_fast = capabilities.intrinsic_fast or generic.intrinsic_fast;
    return capabilities;
}

pub fn reasoningEffortSupported(capabilities: Capabilities, effort: types.ReasoningEffort) bool {
    if (effort.isDefault()) return true;
    for (capabilities.reasoning_efforts.slice()) |option| {
        if (option.eql(effort)) return true;
    }
    return false;
}

pub fn reasoningEffortIndex(capabilities: Capabilities, effort: types.ReasoningEffort) usize {
    if (effort.isDefault()) return 0;
    for (capabilities.reasoning_efforts.slice(), 0..) |option, i| {
        if (option.eql(effort)) return i + 1;
    }
    return 0;
}

pub fn reasoningEffortAtIndex(capabilities: Capabilities, index: usize) types.ReasoningEffort {
    if (index == 0 or capabilities.reasoning_efforts.len == 0) return .auto;
    return capabilities.reasoning_efforts.values[(index - 1) % capabilities.reasoning_efforts.len];
}

pub fn reasoningEffortLabelAtIndex(capabilities: *const Capabilities, index: usize) []const u8 {
    if (index == 0 or capabilities.reasoning_efforts.len == 0) return "default";
    return capabilities.reasoning_efforts.values[(index - 1) % capabilities.reasoning_efforts.len].displayLabel();
}

pub fn reasoningEffortOptionCount(capabilities: Capabilities) usize {
    return if (capabilities.reasoning_efforts.len == 0) 0 else capabilities.reasoning_efforts.len + 1;
}

pub fn resolveProviderOptionsForCapabilities(
    capabilities: Capabilities,
    effort: types.ReasoningEffort,
    fast_mode: bool,
) ResolvedProviderOptions {
    var resolved: ResolvedProviderOptions = .{
        .parallel_tool_calls = capabilities.parallel_tool_calls,
    };
    if (!effort.isDefault() and reasoningEffortSupported(capabilities, effort)) {
        resolved.reasoning = effort;
    }
    resolved.fast = fast_mode and capabilities.supports_fast_mode;
    return resolved;
}
