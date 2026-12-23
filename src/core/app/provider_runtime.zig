const app_state = @import("app_state.zig");
const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const model_provider = @import("../config/model_provider.zig");
const configured_provider = @import("../config/configured_provider.zig");
const settings_store = @import("../config/settings_store.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;
// Matches the configured-provider parser's bound; removals never reclaim a slot
// in a live runtime, so retained descriptor arrays are bounded as well.
const max_live_providers = 32;

const RetiredDefinitions = struct {
    definitions: []const configured_provider.Definition,
    next: ?*RetiredDefinitions = null,
};

/// Owns only the new singleton's payload, the candidate descriptor array, and
/// retirement bookkeeping. Existing definition payloads remain runtime-owned.
/// Keep the runtime alive and do not adopt another addition before adopting
/// this candidate. Call deinit on cancellation and after adoption.
const PreparedAddition = struct {
    alloc: Allocator,
    owner: *Runtime,
    singleton: configured_provider.Registry,
    definitions: []configured_provider.Definition,
    retirement: ?*RetiredDefinitions,

    pub fn deinit(self: *PreparedAddition) void {
        self.singleton.deinit(self.alloc);
        mem_utils.free(self.alloc, self.definitions);
        self.definitions = &.{};
        if (self.retirement) |retirement| self.alloc.destroy(retirement);
        self.retirement = null;
    }
};

fn parseAddition(alloc: Allocator, addition: settings_store.ProviderAddition) configured_provider.ParseError!configured_provider.Registry {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();
    var auth: std.json.ObjectMap = .empty;
    try auth.put(arena, "type", .{ .string = switch (addition.auth) {
        .none => "none",
        .bearer => "bearer",
        .x_api_key => "x-api-key",
    } });
    var metadata: std.json.ObjectMap = .empty;
    if (addition.model) |model_id| try metadata.put(arena, model_id, .{ .object = .empty });
    var definition: std.json.ObjectMap = .empty;
    try definition.put(arena, "protocol", .{ .string = @tagName(addition.protocol) });
    try definition.put(arena, "base_url", .{ .string = addition.base_url });
    try definition.put(arena, "auth", .{ .object = auth });
    try definition.put(arena, "model_metadata", .{ .object = metadata });
    var providers: std.json.ObjectMap = .empty;
    try providers.put(arena, addition.id, .{ .object = definition });
    // The temporary tree borrows input strings; parse validates, normalizes,
    // and owns all returned storage independently of both input and arena.
    return configured_provider.Registry.parse(alloc, .{ .object = providers });
}

pub const Runtime = struct {
    const Self = @This();

    alloc: Allocator,
    active_provider: model_provider.ProviderId = .unselected,
    model: std.ArrayList(u8) = .empty,
    definitions: configured_provider.Registry = .{},
    registry_mutex: std.Io.Mutex = .init,
    retired_definitions: ?*RetiredDefinitions = null,
    model_requests_blocked: bool = false,
    addition_draft: @import("../config/provider_addition.zig").Draft = .{},
    addition_interaction: @import("../host/interactions.zig").PendingInteraction = .{},

    pub fn init(alloc: Allocator) Self {
        return .{ .alloc = alloc, .addition_draft = .initial(null) };
    }

    /// All borrowers, including background catalog and child tasks, must have
    /// stopped before teardown. Only the current registry owns nested payloads.
    pub fn deinit(self: *Self) void {
        self.addition_interaction.cancel();
        self.addition_draft.close();
        self.model.deinit(self.alloc);
        self.definitions.deinit(self.alloc);
        while (self.retired_definitions) |retired| {
            self.retired_definitions = retired.next;
            mem_utils.free(self.alloc, retired.definitions);
            self.alloc.destroy(retired);
        }
        self.* = undefined;
    }

    /// A borrowed immutable view, valid until runtime teardown even after an
    /// addition. Never deinit this view. Synchronizes with add-only publication;
    /// startup must install the initial registry before exposing the runtime.
    pub fn registrySnapshot(self: *const Self) configured_provider.Registry {
        const mutex = @constCast(&self.registry_mutex);
        mutex.lockUncancelable(io_mod.getIo());
        defer mutex.unlock(io_mod.getIo());
        return self.definitions;
    }

    /// UI-thread preparation; no live state changes. Deinit the returned owner
    /// on cancellation or after adoptAddition. Finish all preparation before
    /// saving settings, then adopt on that same thread without another adoption
    /// intervening. Duplicate IDs and the live cap are checked before saving.
    pub fn prepareAddition(self: *Self, addition: settings_store.ProviderAddition) (configured_provider.ParseError || error{ProviderAlreadyExists})!PreparedAddition {
        const current = self.registrySnapshot();
        if (current.get(addition.id) != null) return error.ProviderAlreadyExists;
        if (current.definitions.len >= max_live_providers) return error.LimitExceeded;
        var singleton = try parseAddition(self.alloc, addition);
        errdefer singleton.deinit(self.alloc);
        const definitions = try self.alloc.alloc(configured_provider.Definition, current.definitions.len + 1);
        errdefer mem_utils.free(self.alloc, definitions);
        @memcpy(definitions[0..current.definitions.len], current.definitions);
        definitions[current.definitions.len] = singleton.definitions[0];
        const retirement = try self.alloc.create(RetiredDefinitions);
        retirement.* = .{ .definitions = current.definitions };
        return .{
            .alloc = self.alloc,
            .owner = self,
            .singleton = singleton,
            .definitions = definitions,
            .retirement = retirement,
        };
    }

    /// No-fail publication after settings commit. The prepared candidate must
    /// belong to this runtime and its current registry. Existing pointers stay
    /// valid; selection, routes, and provider authority are unchanged.
    pub fn adoptAddition(self: *Self, candidate: *PreparedAddition) void {
        self.registry_mutex.lockUncancelable(io_mod.getIo());
        defer self.registry_mutex.unlock(io_mod.getIo());
        std.debug.assert(candidate.owner == self);
        const retired = candidate.retirement orelse unreachable;
        std.debug.assert(retired.definitions.ptr == self.definitions.definitions.ptr);
        std.debug.assert(retired.definitions.len == self.definitions.definitions.len);
        retired.next = self.retired_definitions;
        self.retired_definitions = retired;
        self.definitions.definitions = candidate.definitions;
        // Payload ownership moves to the current registry. The singleton's
        // descriptor allocation was never exposed to runtime borrowers.
        mem_utils.free(self.alloc, candidate.singleton.definitions);
        candidate.singleton = .{};
        candidate.definitions = &.{};
        candidate.retirement = null;
    }

    /// The returned model slice is borrowed until the next mutation or deinit.
    pub fn selection(self: *const Self) model_provider.ProviderSelection {
        return .{
            .provider = self.active_provider,
            .model = self.model.items,
        };
    }

    pub fn replaceModel(self: *Self, value: []const u8) !void {
        var owned = try mem_utils.dupe(self.alloc, value);
        self.adoptOwned(self.active_provider, &owned);
    }

    pub fn replaceSelection(
        self: *Self,
        target_provider: model_provider.ProviderId,
        model_value: []const u8,
    ) !void {
        const bound = try target_provider.bind(self.definitions);
        var owned = try mem_utils.dupe(self.alloc, model_value);
        self.adoptOwned(bound, &owned);
    }

    /// Transfers `owned_model` into the runtime. All fallible preparation must
    /// finish before this no-fail publication boundary.
    pub fn adoptOwned(
        self: *Self,
        target_provider: model_provider.ProviderId,
        owned_model: *[]u8,
    ) void {
        self.model.deinit(self.alloc);
        self.model = .fromOwnedSlice(owned_model.*);
        owned_model.* = &.{};
        self.active_provider = target_provider;
    }
};

pub fn supported(comptime App: type) bool {
    return @hasField(app_state.Type(App), "provider_selection");
}

pub fn model(app: anytype) []const u8 {
    return app_state.state(&app).provider_selection.selection().model;
}

pub fn provider(app: anytype) model_provider.ProviderId {
    return app_state.state(&app).provider_selection.selection().provider;
}

pub fn replaceModel(app: anytype, value: []const u8) !void {
    return app_state.state(&app).provider_selection.replaceModel(value);
}

pub fn replaceSelection(
    app: anytype,
    selected_provider: model_provider.ProviderId,
    value: []const u8,
) !void {
    return app_state.state(&app).provider_selection.replaceSelection(selected_provider, value);
}

const test_provider_json =
    \\{"local":{"protocol":"openai-responses","base_url":"https://example.com/v1","auth":{"type":"bearer"},"tool_choice_mode":"send","reviewer_model":"review","prompt_cache_key":false,"model_metadata":{"local/model":{"context_window":4096,"reasoning_efforts":["low"]}}}}
;

const test_addition: settings_store.ProviderAddition = .{
    .id = "added",
    .protocol = .@"anthropic-messages",
    .base_url = "https://added.example.com/",
    .auth = .x_api_key,
    .model = "added/model",
};

test "provider runtime additions preserve borrowed pointers sets selection and routes" {
    const provider_set = @import("../providers/provider_set.zig");
    const Fake = struct {
        fn bundle(definition: *const configured_provider.Definition) provider_set.Bundle {
            return .{ .title_model = definition.base_url };
        }
    };
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    runtime.definitions = try configured_provider.Registry.parse_json(alloc, test_provider_json);
    const route = try configured_provider.ModelRef.parse(runtime.definitions, "local/local/model");
    runtime.definitions.search_model = try route.dupe(alloc);
    runtime.definitions.vision_model = try route.dupe(alloc);
    runtime.model_requests_blocked = true;
    try runtime.replaceSelection(.named("local"), "local/model");
    const selected = runtime.selection();
    const before = runtime.registrySnapshot();
    const old_definition = before.get("local").?;
    const old_set: provider_set.Set = .{
        .definitions = before.definitions,
        .search_model = before.search_model,
        .vision_model = before.vision_model,
        .configured_fn = Fake.bundle,
    };
    const old_route = old_set.route(before.search_model).?;

    var first = try runtime.prepareAddition(test_addition);
    defer first.deinit();
    try std.testing.expect(runtime.registrySnapshot().get("added") == null);
    runtime.adoptAddition(&first);
    const middle = runtime.registrySnapshot();
    const added_definition = middle.get("added").?;
    var next = test_addition;
    next.id = "another";
    var second = try runtime.prepareAddition(next);
    defer second.deinit();
    runtime.adoptAddition(&second);

    const after = runtime.registrySnapshot();
    try std.testing.expectEqual(@as(usize, 3), after.definitions.len);
    try std.testing.expect(after.get("another") != null);
    try std.testing.expectEqual(@as(usize, 1), before.definitions.len);
    try std.testing.expectEqual(@as(usize, 2), middle.definitions.len);
    try std.testing.expect(before.get("local").? == old_definition);
    try std.testing.expect(old_route.definition == old_definition);
    try std.testing.expectEqualStrings("https://example.com/v1", old_set.select(selected.provider).title_model.?);
    try std.testing.expect(old_set.select(.named("added")).title_model == null);
    try std.testing.expect(selected.provider.same_authority(try selected.provider.bind(after)));
    try std.testing.expect(selected.provider.same_authority(runtime.selection().provider));
    try std.testing.expect(selected.model.ptr == runtime.selection().model.ptr);
    try std.testing.expectEqualStrings("local/model", runtime.selection().model);
    try std.testing.expect(runtime.model_requests_blocked);
    try std.testing.expect(after.search_model.?.model.ptr == before.search_model.?.model.ptr);
    try std.testing.expect(after.vision_model.?.provider_id.ptr == before.vision_model.?.provider_id.ptr);
    try std.testing.expect(after.get("local").?.model_metadata.ptr == old_definition.model_metadata.ptr);
    try std.testing.expectEqualStrings("https://added.example.com", added_definition.base_url);
    try std.testing.expectEqual(configured_provider.Auth.x_api_key, added_definition.auth);
    try std.testing.expect(added_definition.model("added/model") != null);
    const new_set: provider_set.Set = .{ .definitions = after.definitions, .configured_fn = Fake.bundle };
    try std.testing.expectEqualStrings("https://added.example.com", new_set.select(.named("added")).title_model.?);
}

test "provider runtime cancelled and invalid additions leave the registry unchanged" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    runtime.definitions = try configured_provider.Registry.parse_json(alloc, test_provider_json);
    const before = runtime.registrySnapshot();
    {
        var candidate = try runtime.prepareAddition(test_addition);
        defer candidate.deinit();
        try std.testing.expect(runtime.retired_definitions == null);
        try std.testing.expect(runtime.registrySnapshot().get("added") == null);
    }
    var invalid = test_addition;
    invalid.base_url = "http://example.com";
    try std.testing.expectError(error.InsecureBaseUrl, runtime.prepareAddition(invalid));
    try std.testing.expect(runtime.registrySnapshot().definitions.ptr == before.definitions.ptr);
    try std.testing.expect(runtime.registrySnapshot().get("added") == null);
    try std.testing.expect(runtime.retired_definitions == null);
}

test "provider runtime rejects duplicate live ids and caps additions at 32" {
    var runtime = Runtime.init(std.testing.allocator);
    defer runtime.deinit();
    var id_buffer: [32]u8 = undefined;
    for (0..max_live_providers) |index| {
        var addition = test_addition;
        addition.id = try std.fmt.bufPrint(&id_buffer, "provider_{d}", .{index});
        addition.auth = switch (index % 3) {
            0 => .none,
            1 => .bearer,
            else => test_addition.auth,
        };
        var candidate = try runtime.prepareAddition(addition);
        defer candidate.deinit();
        runtime.adoptAddition(&candidate);
        if (index == 0) {
            try std.testing.expectError(error.ProviderAlreadyExists, runtime.prepareAddition(addition));
        }
    }
    const current = runtime.registrySnapshot();
    try std.testing.expectEqual(@as(usize, 32), current.definitions.len);
    try std.testing.expectEqualStrings("provider_0", current.definitions[0].id);
    var duplicate = test_addition;
    duplicate.id = "provider_0";
    try std.testing.expectError(error.ProviderAlreadyExists, runtime.prepareAddition(duplicate));
    try std.testing.expectError(error.LimitExceeded, runtime.prepareAddition(test_addition));
    try std.testing.expect(runtime.registrySnapshot().definitions.ptr == current.definitions.ptr);
}

fn checkAdditionAllocationFailures(alloc: Allocator, adopt: bool) !void {
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    runtime.definitions = try configured_provider.Registry.parse_json(alloc, test_provider_json);
    const before = runtime.registrySnapshot();
    var candidate = runtime.prepareAddition(test_addition) catch |err| {
        try std.testing.expect(runtime.registrySnapshot().definitions.ptr == before.definitions.ptr);
        try std.testing.expectEqual(@as(usize, 1), runtime.registrySnapshot().definitions.len);
        try std.testing.expect(runtime.retired_definitions == null);
        try std.testing.expectEqualStrings("local", before.get("local").?.id);
        return err;
    };
    defer candidate.deinit();
    if (adopt) runtime.adoptAddition(&candidate);
    try std.testing.expectEqual(adopt, runtime.registrySnapshot().get("added") != null);
    try std.testing.expectEqual(configured_provider.Auth.bearer, before.get("local").?.auth);
}

test "provider runtime addition allocation failures release only candidate ownership" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkAdditionAllocationFailures, .{false});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkAdditionAllocationFailures, .{true});
}
