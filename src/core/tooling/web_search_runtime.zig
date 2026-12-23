const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_result_errors = @import("tool_result_errors.zig");
const model_request_budget = @import("model_request_budget.zig");
const session_usage = @import("../session/session_usage.zig");
const web_search_contract = @import("web_search_contract.zig");
const web_search_policy = @import("web_search_policy.zig");
const web_search_provider = @import("web_search_provider.zig");
const configured_provider = @import("../config/configured_provider.zig");
const provider_set = @import("../providers/provider_set.zig");
const secret = @import("../auth/secret.zig");
const test_builtin_tools = if (@import("builtin").is_test)
    @import("../../builtins/tools.zig")
else
    struct {};

const Allocator = std.mem.Allocator;

pub const Config = struct {
    provider: ?web_search_provider.Provider = null,
    policy: ?web_search_policy.WebSearchPolicy = null,
    inputs: Inputs = .{},
};

pub const Inputs = web_search_provider.Inputs;

const OwnedInputs = struct {
    definition: ?*const configured_provider.Definition,
    model: []u8,
    credential: ?[]u8,
    // The usage pointer and allocator borrow the parent session's lifetime.
    usage: ?*session_usage.Usage,
    usage_allocator: Allocator,

    fn deinit(self: *OwnedInputs, alloc: Allocator) void {
        mem_utils.free(alloc, self.model);
        if (self.credential) |value| secret.zeroAndFree(alloc, value);
        self.* = undefined;
    }

    fn borrowed(self: *const OwnedInputs) Inputs {
        return .{
            .definition = self.definition,
            .model = self.model,
            .credential = self.credential,
            .usage = self.usage,
            .usage_allocator = self.usage_allocator,
        };
    }
};

pub const ExecutionOutput = web_search_contract.ExecutionOutput;

pub const Runtime = struct {
    provider: ?web_search_provider.Provider,
    policy: web_search_policy.WebSearchPolicy,
    inputs: Inputs,
    config_mutex: std.Io.Mutex = .init,
    fallback_cancel_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn init(config: Config) Runtime {
        return .{
            .provider = config.provider,
            .policy = config.policy orelse if (config.provider) |provider| provider.policy else .{},
            .inputs = config.inputs,
        };
    }

    /// Installs the provider and its route together; a session whose
    /// provider set changed must not search through a stale route.
    pub fn configure(self: *Runtime, provider: ?web_search_provider.Provider, inputs: Inputs) void {
        self.config_mutex.lockUncancelable(io_mod.getIo());
        defer self.config_mutex.unlock(io_mod.getIo());
        self.provider = provider;
        if (provider) |value| self.policy = value.policy;
        self.inputs = inputs;
    }

    /// Wires the runtime to the provider set's search route. Returns the
    /// dispatch backend, or null when no usable search route exists.
    pub fn configureFromSet(
        self: *Runtime,
        providers: provider_set.Set,
        usage: ?*session_usage.Usage,
        usage_allocator: Allocator,
    ) ?tool_dispatch.WebSearchBackend {
        const route = providers.searchRoute() orelse {
            self.configure(null, .{});
            return null;
        };
        self.configure(providers.search_provider, .{
            .definition = route.definition,
            .model = route.model,
            .usage = usage,
            .usage_allocator = usage_allocator,
        });
        return self.dispatchBackend();
    }

    pub fn dispatchBackend(self: *Runtime) tool_dispatch.WebSearchBackend {
        return .{ .ctx = @ptrCast(self), .execute_fn = executeForDispatch };
    }

    pub fn execute(
        self: *Runtime,
        alloc: Allocator,
        request: web_search_contract.Request,
        cancel_flag: *std.atomic.Value(bool),
    ) !ExecutionOutput {
        return self.executeWithProgress(alloc, request, cancel_flag, null, null);
    }

    pub fn executeWithProgress(
        self: *Runtime,
        alloc: Allocator,
        input: web_search_contract.Request,
        cancel_flag: *std.atomic.Value(bool),
        on_progress: ?web_search_contract.ProgressFn,
        progress_ctx: ?*anyopaque,
    ) !ExecutionOutput {
        const started_at_ms = io_mod.milliTimestamp();
        var inputs = try self.inputsSnapshot(alloc);
        defer inputs.deinit(alloc);
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        const provider = inputs.provider orelse return error.MissingWebSearchProvider;

        var policy = inputs.policy;
        if (try provider.preferredBackends(inputs.owned.borrowed())) |preferred_backends| {
            policy.preferred_backends = preferred_backends;
        }
        const selected_backend = web_search_policy.selectBackend(policy, .{
            .has_allowed_domains = hasValues(input.allowed_domains),
            .has_blocked_domains = hasValues(input.blocked_domains),
        }) orelse return error.UnsupportedWebSearchFeatures;
        if (!model_request_budget.searchWorkerInputFitsLimit(
            provider.input_overhead_bytes,
            input.query,
            input.allowed_domains,
            input.blocked_domains,
            policy.max_input_bytes,
        )) return error.WebSearchRequestTooLarge;
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;

        const request = web_search_contract.ProviderRequest{
            .telemetry_ctx = input.telemetry_ctx,
            .backend = selected_backend.id,
            .query = input.query,
            .allowed_domains = input.allowed_domains,
            .blocked_domains = input.blocked_domains,
            .max_uses = policy.max_uses,
            .max_results = policy.max_results,
            .max_output_tokens = policy.max_output_tokens,
            .max_output_chars = policy.max_output_chars,
            .timeout_ms = policy.timeout_ms,
            .cancel_flag = cancel_flag,
        };

        const model = inputs.owned.model;
        var response = try provider.execute(alloc, inputs.owned.borrowed(), request, on_progress, progress_ctx);
        defer response.deinit(alloc);

        const usage = response.usage;
        const web_search_requests = if (usage) |value| value.web_search_requests else 0;
        const results = response.takeContent();
        const duration_ms = elapsedMs(started_at_ms, io_mod.milliTimestamp());
        telemetry.log(.info, "web_search", input.telemetry_ctx, "complete backend={s} model={s} duration_ms={d} requests={d} stop_reason={s}", .{
            selected_backend.id.value,
            model,
            duration_ms,
            web_search_requests,
            response.stop_reason orelse "(none)",
        });
        return .{
            .output = .{
                .query = input.query,
                .results = results,
                .incomplete = hasTerminalIncomplete(results),
                .duration_ms = duration_ms,
                .web_search_requests = web_search_requests,
            },
            .inner_usage = usage,
        };
    }

    const Snapshot = struct {
        provider: ?web_search_provider.Provider,
        policy: web_search_policy.WebSearchPolicy,
        owned: OwnedInputs,

        fn deinit(self: *Snapshot, alloc: Allocator) void {
            self.owned.deinit(alloc);
        }
    };

    fn inputsSnapshot(self: *Runtime, alloc: Allocator) !Snapshot {
        self.config_mutex.lockUncancelable(io_mod.getIo());
        defer self.config_mutex.unlock(io_mod.getIo());
        const model = try mem_utils.dupe(alloc, self.inputs.model);
        errdefer mem_utils.free(alloc, model);
        const credential = if (self.inputs.credential) |value| try mem_utils.dupe(alloc, value) else null;
        return .{
            .provider = self.provider,
            .policy = self.policy,
            .owned = .{
                .definition = self.inputs.definition,
                .model = model,
                .credential = credential,
                .usage = self.inputs.usage,
                .usage_allocator = self.inputs.usage_allocator,
            },
        };
    }
};

const ProgressForwarder = struct {
    dispatch: tool_dispatch.DispatchContext,

    fn onProgress(raw_ctx: *anyopaque, progress: web_search_contract.Progress) !void {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        const callback = self.dispatch.on_web_search_progress orelse return;
        const callback_ctx = self.dispatch.web_search_progress_ctx orelse return;
        const update: types.WebSearchProgress = switch (progress) {
            .query_update => |query| .{ .query_started = query },
            .results_received => |entry| .{ .results_received = .{
                .query = entry.query,
                .result_count = entry.result_count,
            } },
        };
        callback(callback_ctx, self.dispatch.tool_call_id, update) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.ToolProgressPublicationFailed,
        };
    }
};

fn executeForDispatch(
    raw_ctx: *anyopaque,
    ctx: tool_dispatch.DispatchContext,
    request: web_search_contract.Request,
) anyerror!web_search_contract.ExecutionOutput {
    const self: *Runtime = @ptrCast(@alignCast(raw_ctx));
    var progress_forwarder = ProgressForwarder{ .dispatch = ctx };
    var contextual_request = request;
    contextual_request.telemetry_ctx = ctx.telemetry_ctx;
    return self.executeWithProgress(
        ctx.allocator,
        contextual_request,
        ctx.cancel_flag orelse &self.fallback_cancel_flag,
        if (ctx.on_web_search_progress != null) ProgressForwarder.onProgress else null,
        if (ctx.on_web_search_progress != null) @ptrCast(&progress_forwarder) else null,
    );
}

fn elapsedMs(started_at_ms: i64, finished_at_ms: i64) u64 {
    if (finished_at_ms <= started_at_ms) return 0;
    return @intCast(finished_at_ms - started_at_ms);
}

fn hasValues(maybe_strings: ?[]const []const u8) bool {
    return if (maybe_strings) |strings| strings.len > 0 else false;
}

fn hasTerminalIncomplete(items: []const web_search_contract.ResultItem) bool {
    for (items) |item| {
        if (item == .terminal_incomplete) return true;
    }
    return false;
}

const FakeProvider = struct {
    calls: usize = 0,
    last_backend: ?web_search_contract.SearchBackendId = null,
    response_kind: enum { empty, source } = .empty,

    fn provider(self: *@This()) web_search_provider.Provider {
        return .{
            .context = @ptrCast(self),
            .policy = test_policy,
            .preferred_backends_fn = preferredBackends,
            .execute_fn = executeProvider,
        };
    }

    fn preferredBackends(_: ?*anyopaque, _: Inputs) !?[]const web_search_contract.SearchBackendId {
        return null;
    }

    fn executeProvider(
        raw_ctx: ?*anyopaque,
        alloc: Allocator,
        _: Inputs,
        request: web_search_contract.ProviderRequest,
        on_progress: ?web_search_contract.ProgressFn,
        progress_ctx: ?*anyopaque,
    ) !web_search_contract.ProviderResponse {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx orelse return error.MissingTestProvider));
        return execute(@ptrCast(self), alloc, request, on_progress, progress_ctx);
    }

    fn execute(
        raw_ctx: *anyopaque,
        alloc: Allocator,
        request: web_search_contract.ProviderRequest,
        _: ?web_search_contract.ProgressFn,
        _: ?*anyopaque,
    ) anyerror!web_search_contract.ProviderResponse {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        self.calls += 1;
        self.last_backend = request.backend;
        return switch (self.response_kind) {
            .empty => .{},
            .source => .{
                .content = try alloc.dupe(web_search_contract.ResultItem, &.{
                    .{ .search = .{
                        .tool_use_id = try mem_utils.dupe(alloc, "search_1"),
                        .content = try alloc.dupe(web_search_contract.Source, &.{
                            .{
                                .title = try mem_utils.dupe(alloc, "Zig release"),
                                .url = try mem_utils.dupe(alloc, "https://ziglang.org/download/"),
                            },
                        }),
                    } },
                }),
                .usage = .{ .input_tokens = 12, .output_tokens = 34, .web_search_requests = 1 },
            },
        };
    }
};

const test_primary_backend = web_search_contract.SearchBackendId{ .value = "test.primary" };
const test_secondary_backend = web_search_contract.SearchBackendId{ .value = "test.secondary" };
const test_backend_order = [_]web_search_contract.SearchBackendId{ test_primary_backend, test_secondary_backend };
const test_backend_policies = [_]web_search_policy.BackendPolicy{
    .{
        .id = test_primary_backend,
        .features = .{
            .max_uses = .best_effort,
            .allowed_domains = .pass_through,
            .blocked_domains = .pass_through,
            .ordered_sources = true,
            .usage = true,
            .terminal_incomplete = true,
            .timeout = true,
            .cancellation = true,
            .result_bounds = .post_filter,
        },
    },
    .{
        .id = test_secondary_backend,
        .features = .{
            .max_uses = .best_effort,
            .allowed_domains = .pass_through,
            .blocked_domains = .pass_through,
            .ordered_sources = true,
            .usage = true,
            .terminal_incomplete = true,
            .timeout = true,
            .cancellation = true,
            .result_bounds = .pass_through,
        },
    },
};
const test_policy = web_search_policy.WebSearchPolicy{
    .preferred_backends = &test_backend_order,
    .backend_policies = &test_backend_policies,
};

fn fakeRuntime(fake: *FakeProvider) Runtime {
    return Runtime.init(.{
        .provider = fake.provider(),
        .inputs = .{ .model = "private-worker" },
    });
}

test "runtime falls back before request when first backend cannot satisfy strict filter" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    var unsupported = test_backend_policies[0];
    unsupported.features.allowed_domains = .unsupported;
    const backends = [_]web_search_policy.BackendPolicy{
        unsupported,
        test_backend_policies[1],
    };
    runtime.policy.backend_policies = &backends;
    var cancel_flag = std.atomic.Value(bool).init(false);
    const allowed_domains = [_][]const u8{"ziglang.org"};
    const input = web_search_contract.Request{
        .query = "latest Zig release",
        .allowed_domains = &allowed_domains,
    };

    var output = try runtime.execute(alloc, input, &cancel_flag);
    defer output.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expect(test_secondary_backend.eql(fake.last_backend.?));
}

test "unsupported strict filters perform zero backend search requests" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    var unsupported = test_backend_policies[0];
    unsupported.features.allowed_domains = .unsupported;
    runtime.policy.preferred_backends = &.{test_primary_backend};
    runtime.policy.backend_policies = &.{unsupported};
    var cancel_flag = std.atomic.Value(bool).init(false);
    const allowed_domains = [_][]const u8{"ziglang.org"};
    const input = web_search_contract.Request{
        .query = "latest Zig release",
        .allowed_domains = &allowed_domains,
    };

    try std.testing.expectError(error.UnsupportedWebSearchFeatures, runtime.execute(alloc, input, &cancel_flag));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "oversized worker request performs zero backend search requests" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    runtime.policy.max_input_bytes = 8;
    var cancel_flag = std.atomic.Value(bool).init(false);
    const input = web_search_contract.Request{ .query = "latest Zig release" };

    try std.testing.expectError(error.WebSearchRequestTooLarge, runtime.execute(alloc, input, &cancel_flag));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

var permission_decider_calls: usize = 0;

fn denyPermission(_: *const tool_dispatch.Tool, _: tool_dispatch.ToolInput, _: tool_dispatch.DispatchContext) @import("../permissions/permission_gate.zig").Decision {
    permission_decider_calls += 1;
    return .{ .action = .deny, .reason = "test deny" };
}

fn allowPermission(_: *const tool_dispatch.Tool, _: tool_dispatch.ToolInput, _: tool_dispatch.DispatchContext) @import("../permissions/permission_gate.zig").Decision {
    permission_decider_calls += 1;
    return .{ .action = .allow, .reason = "test allow" };
}

test "denied web_search performs zero backend search requests" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    const registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.web_search} };

    permission_decider_calls = 0;
    var result = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .permission_decider = denyPermission,
        .tool_capabilities = .{ .web_search_runtime_ready = true },
        .web_search_backend = runtime.dispatchBackend(),
    }, registry, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"latest Zig release\"}",
    });
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), permission_decider_calls);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "invalid web_search performs zero backend search requests" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    const registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.web_search} };

    permission_decider_calls = 0;
    var result = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .permission_decider = allowPermission,
        .tool_capabilities = .{ .web_search_runtime_ready = true },
        .web_search_backend = runtime.dispatchBackend(),
    }, registry, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"x\"}",
    });
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), permission_decider_calls);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "allowed web_search invokes selected backend exactly once" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{ .response_kind = .source };
    var runtime = fakeRuntime(&fake);
    const registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.web_search} };

    permission_decider_calls = 0;
    var result = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .permission_decider = allowPermission,
        .tool_capabilities = .{ .web_search_runtime_ready = true },
        .web_search_backend = runtime.dispatchBackend(),
    }, registry, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"latest Zig release\"}",
    });
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), permission_decider_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.body, "Zig release") != null);
    try std.testing.expectEqual(@as(u32, 1), result.inner_usage.?.web_search_requests);
    try std.testing.expectEqual(@as(u32, 1), result.web_search_completion.?.searches);
}

test "cancelled registered web_search performs zero backend requests" {
    const alloc = std.testing.allocator;
    var fake = FakeProvider{};
    var runtime = fakeRuntime(&fake);
    const registry = tool_dispatch.Registry{ .tools = &.{test_builtin_tools.web_search} };
    var cancel_flag = std.atomic.Value(bool).init(true);

    permission_decider_calls = 0;
    var result = try tool_dispatch.dispatchToolCall(.{
        .allocator = alloc,
        .cancel_flag = &cancel_flag,
        .permission_decider = allowPermission,
        .tool_capabilities = .{ .web_search_runtime_ready = true },
        .web_search_backend = runtime.dispatchBackend(),
    }, registry, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"latest Zig release\"}",
    });
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), permission_decider_calls);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(.failure, result.status);
    try std.testing.expect(try tool_result_errors.isToolExecutionFailedOutput(result.body));
}

const SearchConfigStress = struct {
    runtime: *Runtime,
    inputs: Inputs,

    fn run(self: SearchConfigStress) void {
        for (0..2000) |_| self.runtime.configure(null, self.inputs);
    }
};

test "web_search input snapshots stay coherent during parallel reconfiguration" {
    var runtime = Runtime.init(.{});
    const inputs_a = Inputs{ .credential = "key-a", .model = "model-a" };
    const inputs_b = Inputs{ .credential = "key-b", .model = "model-b" };
    runtime.configure(null, inputs_a);

    const thread_a = try std.Thread.spawn(.{}, SearchConfigStress.run, .{SearchConfigStress{ .runtime = &runtime, .inputs = inputs_a }});
    defer thread_a.join();
    const thread_b = try std.Thread.spawn(.{}, SearchConfigStress.run, .{SearchConfigStress{ .runtime = &runtime, .inputs = inputs_b }});
    defer thread_b.join();

    for (0..2000) |_| {
        var snapshot = try runtime.inputsSnapshot(std.testing.allocator);
        defer snapshot.deinit(std.testing.allocator);
        const matches_a = std.mem.eql(u8, snapshot.owned.credential.?, "key-a") and std.mem.eql(u8, snapshot.owned.model, "model-a");
        const matches_b = std.mem.eql(u8, snapshot.owned.credential.?, "key-b") and std.mem.eql(u8, snapshot.owned.model, "model-b");
        try std.testing.expect(matches_a or matches_b);
    }
}

fn fakeConfiguredBundle(_: *const configured_provider.Definition) provider_set.Bundle {
    return .{};
}

test "web_search route requires a hosted-search protocol search_model" {
    const alloc = std.testing.allocator;
    var registry = try configured_provider.Registry.parse_json(alloc,
        \\{"chat":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:1/v1","auth":{"type":"none"}},
        \\ "resp":{"protocol":"openai-responses","base_url":"http://127.0.0.1:1/v1","auth":{"type":"none"}}}
    );
    defer registry.deinit(alloc);
    var fake = FakeProvider{};
    var providers = provider_set.Set{ .definitions = registry.definitions, .configured_fn = fakeConfiguredBundle, .search_provider = fake.provider() };
    var runtime = Runtime.init(.{});

    // Unset search_model: no route, no capability, runtime cleared.
    try std.testing.expect(runtime.configureFromSet(providers, null, alloc) == null);
    try std.testing.expect(!providers.select(model_provider_mod.parse("chat").?).capabilities.reirin_search);

    // Chat Completions has no hosted search tool.
    providers.search_model = .{ .provider_id = "chat", .model = "m" };
    try std.testing.expect(runtime.configureFromSet(providers, null, alloc) == null);
    try std.testing.expect(runtime.provider == null);
    try std.testing.expect(!providers.select(model_provider_mod.parse("chat").?).capabilities.reirin_search);

    providers.search_model = .{ .provider_id = "resp", .model = "gpt-search" };
    try std.testing.expect(runtime.configureFromSet(providers, null, alloc) != null);
    try std.testing.expectEqualStrings("gpt-search", runtime.inputs.model);
    try std.testing.expectEqualStrings("resp", runtime.inputs.definition.?.id);
    try std.testing.expect(providers.select(model_provider_mod.parse("chat").?).capabilities.reirin_search);
}

const model_provider_mod = @import("../config/model_provider.zig");
