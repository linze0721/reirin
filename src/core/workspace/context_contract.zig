const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const owned_strings = @import("../shared/owned_strings.zig");
const types = @import("../shared/types.zig");
const context_limits = @import("../config/context_limits.zig");
const workspace_access = @import("workspace_access.zig");
const child_state = @import("../subagent/child_state.zig");

const Allocator = std.mem.Allocator;

pub const Limits = struct {
    pub const scoped_rules: usize = 32;
    pub const project_omission_records: usize = 32;
    pub const git_read_budget_ns: i128 = 50 * std.time.ns_per_ms;
    pub const git_metadata_file_bytes: usize = 4096;
    pub const git_config_file_bytes: usize = 16 * 1024;
    pub const git_index_file_bytes: u64 = 16 * 1024;
    pub const git_index_entries: u32 = 32;
};

pub const ProviderError = Allocator.Error || error{
    NoSpaceLeft,
    WriteFailed,
};

const GatheredContribution = struct {
    provider_id: []u8,
    content: []u8,
};

pub const TargetKind = enum {
    file,
    directory,
};

pub const ApplicableTarget = struct {
    path: []const u8,
    kind: TargetKind,
};

/// Returns owned target storage whose paths remain owned by `images`.
pub fn applicableTargetsForImages(
    alloc: Allocator,
    images: []const types.ImageAttachment,
) Allocator.Error![]ApplicableTarget {
    if (images.len == 0) return &.{};
    const targets = try alloc.alloc(ApplicableTarget, images.len);
    for (images, targets) |image, *target| {
        target.* = .{ .path = image.path, .kind = .file };
    }
    return targets;
}

pub const OmissionReason = enum {
    home_unavailable,
    home_outside_workspace,
    unsafe_target,
    unreadable,
    oversized,
    non_regular,
    symlink,
    selection_cap,

    pub fn label(self: OmissionReason) []const u8 {
        return switch (self) {
            .home_unavailable => "home unavailable",
            .home_outside_workspace => "workspace is not below home",
            .unsafe_target => "unsafe target",
            .unreadable => "unreadable rule file",
            .oversized => "oversized rule file",
            .non_regular => "non-regular rule file",
            .symlink => "symlinked rule file",
            .selection_cap => "selection cap",
        };
    }
};

pub const ContextOmissionInput = struct {
    source: []const u8,
    reason: OmissionReason,
};

pub const ContextOmissionSummary = struct {
    omitted_count: usize,
    reason_counts: [std.meta.fields(OmissionReason).len]usize,
    digest: [std.crypto.hash.sha2.Sha256.digest_length]u8,
};

pub const ContextOmissionSummaryBuilder = struct {
    omitted_count: usize = 0,
    reason_counts: [std.meta.fields(OmissionReason).len]usize = @splat(0),
    hasher: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),

    pub fn add(self: *ContextOmissionSummaryBuilder, source: []const u8, reason: OmissionReason) void {
        self.omitted_count += 1;
        self.reason_counts[@intFromEnum(reason)] += 1;
        self.hasher.update("reirin.context.omission-record\x00");
        self.hasher.update(&.{@intFromEnum(reason)});
        hashUsize(&self.hasher, source.len);
        self.hasher.update(source);
    }

    pub fn merge(self: *ContextOmissionSummaryBuilder, summary: ContextOmissionSummary) void {
        if (summary.omitted_count == 0) return;
        self.omitted_count += summary.omitted_count;
        for (&self.reason_counts, summary.reason_counts) |*count, additional| count.* += additional;
        self.hasher.update("reirin.context.omission-summary\x00");
        hashUsize(&self.hasher, summary.omitted_count);
        for (summary.reason_counts) |count| hashUsize(&self.hasher, count);
        self.hasher.update(&summary.digest);
    }

    pub fn finish(self: *const ContextOmissionSummaryBuilder) ?ContextOmissionSummary {
        if (self.omitted_count == 0) return null;
        var hasher = self.hasher;
        return .{
            .omitted_count = self.omitted_count,
            .reason_counts = self.reason_counts,
            .digest = hasher.finalResult(),
        };
    }
};

fn hashUsize(hasher: *std.crypto.hash.sha2.Sha256, value: usize) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, @intCast(value), .big);
    hasher.update(&bytes);
}

pub const InitialContextInput = struct {
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    targets: []const ApplicableTarget = &.{},
    omissions: []const ContextOmissionInput = &.{},
    omission_summary: ?ContextOmissionSummary = null,
    /// Internal request reconstruction only; ordinary gathers retain their work limits.
    bounded_reconstruction: bool = false,
    context_limits: context_limits.Values = .{},
};

pub const LaterContextInput = struct {
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    targets: []const ApplicableTarget,
    delivered_sources: []const []const u8,
    evaluated_endpoints: []const []const u8,
    context_limits: context_limits.Values = .{},
};

/// Owns provider-produced context bytes and delivery-state additions. The
/// caller must call deinit with the allocator passed to the provider.
pub const ProviderContext = struct {
    content: ?[]u8 = null,
    delivered_sources: [][]u8 = &.{},
    evaluated_endpoints: [][]u8 = &.{},
    notices: [][]u8 = &.{},

    pub fn deinit(self: *ProviderContext, alloc: Allocator) void {
        if (self.content) |content| mem_utils.free(alloc, content);
        owned_strings.freeStringSlice(alloc, self.delivered_sources);
        owned_strings.freeStringSlice(alloc, self.evaluated_endpoints);
        owned_strings.freeStringSlice(alloc, self.notices);
        self.* = .{};
    }

    pub fn modelVisibleBytes(self: ProviderContext) []const u8 {
        return self.content orelse "";
    }

    pub fn dupe(self: ProviderContext, alloc: Allocator) Allocator.Error!ProviderContext {
        var copy: ProviderContext = .{};
        errdefer copy.deinit(alloc);
        if (self.content) |content| copy.content = try mem_utils.dupe(alloc, content);
        copy.delivered_sources = try dupeOwnedStrings(alloc, self.delivered_sources);
        copy.evaluated_endpoints = try dupeOwnedStrings(alloc, self.evaluated_endpoints);
        copy.notices = try dupeOwnedStrings(alloc, self.notices);
        return copy;
    }
};

/// Owns gathered contribution bytes and provenance. The caller must call
/// deinit with the allocator passed to gatherDefaultSnapshot or dupe.
pub const GatheredContextSnapshot = struct {
    contribution: ?GatheredContribution = null,
    delivered_sources: [][]u8 = &.{},
    evaluated_endpoints: [][]u8 = &.{},
    notices: [][]u8 = &.{},

    pub fn deinit(self: *GatheredContextSnapshot, alloc: Allocator) void {
        if (self.contribution) |contribution| {
            mem_utils.free(alloc, contribution.provider_id);
            mem_utils.free(alloc, contribution.content);
        }
        owned_strings.freeStringSlice(alloc, self.delivered_sources);
        owned_strings.freeStringSlice(alloc, self.evaluated_endpoints);
        owned_strings.freeStringSlice(alloc, self.notices);
        self.* = .{};
    }

    pub fn dupe(self: GatheredContextSnapshot, alloc: Allocator) Allocator.Error!GatheredContextSnapshot {
        var result: GatheredContextSnapshot = .{};
        errdefer result.deinit(alloc);
        if (self.contribution) |contribution| {
            result.contribution = try dupeContribution(alloc, contribution);
        }
        result.delivered_sources = try dupeOwnedStrings(alloc, self.delivered_sources);
        result.evaluated_endpoints = try dupeOwnedStrings(alloc, self.evaluated_endpoints);
        result.notices = try dupeOwnedStrings(alloc, self.notices);
        return result;
    }

    pub fn modelVisibleBytes(self: GatheredContextSnapshot) []const u8 {
        return if (self.contribution) |contribution| contribution.content else "";
    }
};

pub const DeliveryState = struct {
    delivered_sources: std.ArrayList([]u8) = .empty,
    evaluated_endpoints: std.ArrayList([]u8) = .empty,

    pub fn initFromSnapshot(alloc: Allocator, snapshot: GatheredContextSnapshot) Allocator.Error!DeliveryState {
        var state: DeliveryState = .{};
        errdefer state.deinit(alloc);
        try appendDupedStrings(alloc, &state.delivered_sources, snapshot.delivered_sources);
        try appendDupedStrings(alloc, &state.evaluated_endpoints, snapshot.evaluated_endpoints);
        return state;
    }

    pub fn deinit(self: *DeliveryState, alloc: Allocator) void {
        for (self.delivered_sources.items) |source| mem_utils.free(alloc, source);
        self.delivered_sources.deinit(alloc);
        for (self.evaluated_endpoints.items) |endpoint| mem_utils.free(alloc, endpoint);
        self.evaluated_endpoints.deinit(alloc);
        self.* = .{};
    }

    pub fn commit(self: *DeliveryState, alloc: Allocator, selected: *ProviderContext) Allocator.Error!void {
        try self.delivered_sources.ensureUnusedCapacity(alloc, selected.delivered_sources.len);
        try self.evaluated_endpoints.ensureUnusedCapacity(alloc, selected.evaluated_endpoints.len);
        for (selected.delivered_sources) |source| self.delivered_sources.appendAssumeCapacity(source);
        for (selected.evaluated_endpoints) |endpoint| self.evaluated_endpoints.appendAssumeCapacity(endpoint);
        mem_utils.free(alloc, selected.delivered_sources);
        mem_utils.free(alloc, selected.evaluated_endpoints);
        selected.delivered_sources = &.{};
        selected.evaluated_endpoints = &.{};
    }
};

pub const StaticContextInput = struct {
    project_context: []const u8,
};

pub const HostWorkspaceContext = struct {
    root: []const u8,
    cwd: []const u8,
    home: []const u8,
};

pub const TransientContextInput = struct {
    workspace_root: []const u8,
    host_workspace: ?HostWorkspaceContext = null,
    access_scope: ?workspace_access.AccessScope = null,
    interactive: bool,
    permission_mode: types.PermissionMode,
    /// True when the resumed session history references shell execution handles
    /// the current process does not own; the model must not reuse them.
    stale_shell_handles: bool = false,
    /// Borrowed parent registry store, reloaded for each provider request.
    /// Runtime overlay deltas deliver changed snapshots without repinning history.
    subagent_registry: ?child_state.Store = null,
};

pub const Provider = struct {
    id: []const u8,
    gather_project_context_fn: *const fn (Allocator, InitialContextInput) ProviderError!ProviderContext,
    select_applicable_project_context_fn: *const fn (Allocator, LaterContextInput) ProviderError!ProviderContext,
    append_static_fn: *const fn (StaticContextInput, Allocator, *std.ArrayList(types.ChatMessage)) ProviderError!void,
    append_transient_fn: *const fn (TransientContextInput, Allocator, *std.ArrayList(types.ChatMessage)) ProviderError!void,
    /// Volatile per-turn runtime context (date, git branch/worktree, cwd,
    /// stale-shell note). Stamped onto the durable user turn when it changes
    /// instead of riding in provider instructions, so prompt prefixes stay
    /// byte-stable. Null means the provider has no turn context.
    turn_context_fn: *const fn (TransientContextInput, Allocator) ProviderError!?[]const u8 = no_turn_context,

    pub fn appendTransient(self: Provider, input: TransientContextInput, alloc: Allocator, messages: *std.ArrayList(types.ChatMessage)) ProviderError!void {
        return self.append_transient_fn(input, alloc, messages);
    }
};

fn gather_empty_context(_: Allocator, _: InitialContextInput) ProviderError!ProviderContext {
    return .{};
}

fn append_no_context(_: StaticContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}

fn append_no_transient_context(_: TransientContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}

fn no_turn_context(_: TransientContextInput, _: Allocator) ProviderError!?[]const u8 {
    return null;
}

pub const empty_provider = Provider{
    .id = "core.empty_context",
    .gather_project_context_fn = gather_empty_context,
    .select_applicable_project_context_fn = selectNoApplicableProjectContext,
    .append_static_fn = append_no_context,
    .append_transient_fn = append_no_transient_context,
};

pub fn selectNoApplicableProjectContext(_: Allocator, _: LaterContextInput) ProviderError!ProviderContext {
    return .{};
}

pub const Registry = struct {
    default_provider: Provider,

    pub fn gatherDefaultSnapshot(self: Registry, alloc: Allocator, input: InitialContextInput) ProviderError!GatheredContextSnapshot {
        const provider = self.default_provider;
        var gathered = try provider.gather_project_context_fn(alloc, input);
        errdefer gathered.deinit(alloc);

        var snapshot: GatheredContextSnapshot = .{
            .delivered_sources = gathered.delivered_sources,
            .evaluated_endpoints = gathered.evaluated_endpoints,
            .notices = gathered.notices,
        };
        gathered.delivered_sources = &.{};
        gathered.evaluated_endpoints = &.{};
        gathered.notices = &.{};
        errdefer snapshot.deinit(alloc);

        if (gathered.content) |content| {
            if (content.len > 0) {
                const provider_id = try mem_utils.dupe(alloc, provider.id);
                snapshot.contribution = .{
                    .provider_id = provider_id,
                    .content = content,
                };
                gathered.content = null;
            } else {
                mem_utils.free(alloc, content);
                gathered.content = null;
            }
        }
        return snapshot;
    }

    pub fn selectDefaultApplicableContext(self: Registry, alloc: Allocator, input: LaterContextInput) ProviderError!ProviderContext {
        return self.default_provider.select_applicable_project_context_fn(alloc, input);
    }

    pub fn appendDefaultStatic(self: Registry, input: StaticContextInput, alloc: Allocator, messages: *std.ArrayList(types.ChatMessage)) ProviderError!void {
        return self.default_provider.append_static_fn(input, alloc, messages);
    }

    pub fn appendDefaultTransient(self: Registry, input: TransientContextInput, alloc: Allocator, messages: *std.ArrayList(types.ChatMessage)) ProviderError!void {
        return self.default_provider.append_transient_fn(input, alloc, messages);
    }

    pub fn defaultTurnContext(self: Registry, input: TransientContextInput, alloc: Allocator) ProviderError!?[]const u8 {
        return self.default_provider.turn_context_fn(input, alloc);
    }
};

fn dupeContribution(alloc: Allocator, contribution: GatheredContribution) Allocator.Error!GatheredContribution {
    const provider_id = try mem_utils.dupe(alloc, contribution.provider_id);
    errdefer mem_utils.free(alloc, provider_id);
    const content = try mem_utils.dupe(alloc, contribution.content);
    return .{ .provider_id = provider_id, .content = content };
}

fn dupeOwnedStrings(alloc: Allocator, strings: []const []const u8) Allocator.Error![][]u8 {
    if (strings.len == 0) return &.{};
    const result = try alloc.alloc([]u8, strings.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |string| mem_utils.free(alloc, string);
        mem_utils.free(alloc, result);
    }
    for (strings, 0..) |string, index| {
        result[index] = try mem_utils.dupe(alloc, string);
        initialized += 1;
    }
    return result;
}

fn appendDupedStrings(alloc: Allocator, destination: *std.ArrayList([]u8), strings: []const []const u8) Allocator.Error!void {
    try destination.ensureUnusedCapacity(alloc, strings.len);
    for (strings) |string| {
        destination.appendAssumeCapacity(try mem_utils.dupe(alloc, string));
    }
}

test "gathered context snapshot duplicates provenance and content ownership" {
    const Fixture = struct {
        fn gather(alloc: Allocator, _: InitialContextInput) ProviderError!ProviderContext {
            var context: ProviderContext = .{};
            errdefer context.deinit(alloc);
            context.content = try alloc.dupe(u8, "queued context");
            context.delivered_sources = try dupeOwnedStrings(alloc, &.{"/workspace/AGENTS.md"});
            context.evaluated_endpoints = try dupeOwnedStrings(alloc, &.{"/workspace/src"});
            return context;
        }

        fn appendStatic(_: StaticContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}

        fn appendTransient(_: TransientContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}
    };

    const registry = Registry{ .default_provider = .{
        .id = "test.queue_context",
        .gather_project_context_fn = Fixture.gather,
        .select_applicable_project_context_fn = selectNoApplicableProjectContext,
        .append_static_fn = Fixture.appendStatic,
        .append_transient_fn = Fixture.appendTransient,
    } };
    const alloc = std.testing.allocator;
    var live = try registry.gatherDefaultSnapshot(alloc, .{ .workspace_root = "/workspace" });
    var queued = try live.dupe(alloc);
    defer queued.deinit(alloc);
    live.deinit(alloc);

    const contribution = queued.contribution orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("test.queue_context", contribution.provider_id);
    try std.testing.expectEqualStrings("queued context", contribution.content);
    try std.testing.expectEqualStrings("queued context", queued.modelVisibleBytes());
    try std.testing.expectEqualStrings("/workspace/AGENTS.md", queued.delivered_sources[0]);
    try std.testing.expectEqualStrings("/workspace/src", queued.evaluated_endpoints[0]);
}

test "delivery state copies snapshot seeds and atomically takes selection identities" {
    const alloc = std.testing.allocator;
    var snapshot: GatheredContextSnapshot = .{
        .delivered_sources = try dupeOwnedStrings(alloc, &.{"/workspace/AGENTS.md"}),
        .evaluated_endpoints = try dupeOwnedStrings(alloc, &.{"/workspace/src"}),
    };
    var state = try DeliveryState.initFromSnapshot(alloc, snapshot);
    defer state.deinit(alloc);
    snapshot.deinit(alloc);

    try std.testing.expectEqualStrings("/workspace/AGENTS.md", state.delivered_sources.items[0]);
    try std.testing.expectEqualStrings("/workspace/src", state.evaluated_endpoints.items[0]);

    var selected: ProviderContext = .{
        .content = try alloc.dupe(u8, "later context"),
        .delivered_sources = try dupeOwnedStrings(alloc, &.{"/workspace/src/AGENTS.md"}),
        .evaluated_endpoints = try dupeOwnedStrings(alloc, &.{"/workspace/src/nested"}),
    };
    defer selected.deinit(alloc);
    try state.commit(alloc, &selected);

    try std.testing.expectEqual(@as(usize, 0), selected.delivered_sources.len);
    try std.testing.expectEqual(@as(usize, 0), selected.evaluated_endpoints.len);
    try std.testing.expectEqual(@as(usize, 2), state.delivered_sources.items.len);
    try std.testing.expectEqual(@as(usize, 2), state.evaluated_endpoints.items.len);
    try std.testing.expectEqualStrings("/workspace/src/AGENTS.md", state.delivered_sources.items[1]);
    try std.testing.expectEqualStrings("/workspace/src/nested", state.evaluated_endpoints.items[1]);
}

test "delivery state commit leaves selection identities owned on reserve failure" {
    const alloc = std.testing.allocator;
    var selected: ProviderContext = .{
        .delivered_sources = try dupeOwnedStrings(alloc, &.{"/workspace/src/AGENTS.md"}),
        .evaluated_endpoints = try dupeOwnedStrings(alloc, &.{"/workspace/src/nested"}),
    };
    defer selected.deinit(alloc);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    var state: DeliveryState = .{};
    defer state.deinit(failing.allocator());
    try std.testing.expectError(error.OutOfMemory, state.commit(failing.allocator(), &selected));

    try std.testing.expectEqual(@as(usize, 0), state.delivered_sources.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.evaluated_endpoints.items.len);
    try std.testing.expectEqual(@as(usize, 1), selected.delivered_sources.len);
    try std.testing.expectEqual(@as(usize, 1), selected.evaluated_endpoints.len);
}

test "gathered context snapshot cleans partial allocation failures" {
    const Fixture = struct {
        fn gather(alloc: Allocator, _: InitialContextInput) ProviderError!ProviderContext {
            var context: ProviderContext = .{};
            errdefer context.deinit(alloc);
            context.content = try alloc.dupe(u8, "project context");
            context.delivered_sources = try dupeOwnedStrings(alloc, &.{"/workspace/AGENTS.md"});
            context.evaluated_endpoints = try dupeOwnedStrings(alloc, &.{"/workspace/src"});
            return context;
        }

        fn appendStatic(_: StaticContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}

        fn appendTransient(_: TransientContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}
    };

    const registry = Registry{ .default_provider = .{
        .id = "test.failure_context",
        .gather_project_context_fn = Fixture.gather,
        .select_applicable_project_context_fn = selectNoApplicableProjectContext,
        .append_static_fn = Fixture.appendStatic,
        .append_transient_fn = Fixture.appendTransient,
    } };
    const backing = std.testing.allocator;

    var gather_probe = std.testing.FailingAllocator.init(backing, .{});
    var gathered = try registry.gatherDefaultSnapshot(gather_probe.allocator(), .{ .workspace_root = "/workspace" });
    gathered.deinit(gather_probe.allocator());
    try std.testing.expectEqual(gather_probe.allocated_bytes, gather_probe.freed_bytes);

    for (0..gather_probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (registry.gatherDefaultSnapshot(failing.allocator(), .{ .workspace_root = "/workspace" })) |snapshot| {
            var owned = snapshot;
            owned.deinit(failing.allocator());
        } else |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }

    var live = try registry.gatherDefaultSnapshot(backing, .{ .workspace_root = "/workspace" });
    defer live.deinit(backing);
    var dupe_probe = std.testing.FailingAllocator.init(backing, .{});
    var duplicated = try live.dupe(dupe_probe.allocator());
    duplicated.deinit(dupe_probe.allocator());
    try std.testing.expectEqual(dupe_probe.allocated_bytes, dupe_probe.freed_bytes);

    for (0..dupe_probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (live.dupe(failing.allocator())) |snapshot| {
            var owned = snapshot;
            owned.deinit(failing.allocator());
        } else |err| switch (err) {
            error.OutOfMemory => {},
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}
