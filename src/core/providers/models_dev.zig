//! models.dev catalog: fetch, compact decode, 24 h cache file, and a
//! process-wide loaded snapshot that capability and pricing lookups read
//! without blocking. Port of the Go `internal/models/catalog.go`.
const std = @import("std");
const test_tier = @import("test_tier");
const http_proxy = @import("http_proxy");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const test_config = @import("../config/test_config.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const Protocol = @import("../config/configured_provider.zig").Protocol;

const Allocator = std.mem.Allocator;

const default_url = "https://models.dev/api.json";
const cache_dir_name = "cache";
const cache_file_name = "models-dev.json";
const cache_ttl_seconds: i64 = 24 * 60 * 60;
const fetch_timeout_ms: i64 = 30_000;
const max_catalog_bytes = 64 * 1024 * 1024;

/// Effort labels in display order; unknown labels follow, sorted.
const known_efforts = [_][]const u8{ "none", "minimal", "low", "medium", "high", "xhigh", "max" };

const NativeVendor = enum { anthropic, openai };
const native_attribution_cache_version: u8 = 2;

/// Merged models.dev facts for one model id. Zero, empty, and false mean
/// unknown. Costs are USD per 1M tokens.
pub const Meta = struct {
    name: []const u8 = "",
    family: []const u8 = "",
    context: u32 = 0,
    max_output: u32 = 0,
    input_cost: f64 = 0,
    output_cost: f64 = 0,
    cache_read_cost: f64 = 0,
    cache_write_cost: f64 = 0,
    tool_call: bool = false,
    reasoning: bool = false,
    vision: bool = false,
    release_date: []const u8 = "",
    efforts: []const []const u8 = &.{},
    // The native record's release date, including "" for a tool-capable
    // model with no date. Null means that vendor did not claim tool use.
    native_tool_dates: std.enums.EnumArray(NativeVendor, ?[]const u8) = .initFill(null),
};

/// Owns every map key and Meta slice in one arena.
pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    models: std.StringArrayHashMapUnmanaged(Meta) = .empty,
    /// Unix seconds when models.dev answered.
    fetched: i64 = 0,
    has_native_attribution: bool = true,

    fn create(backing: Allocator) Allocator.Error!*Catalog {
        const catalog = try backing.create(Catalog);
        catalog.* = .{ .arena = .init(backing) };
        return catalog;
    }

    pub fn destroy(self: *Catalog) void {
        const backing = self.arena.child_allocator;
        self.arena.deinit();
        backing.destroy(self);
    }

    /// Exact id, then the id after the last '/' (`openai/gpt-5.5` → `gpt-5.5`).
    pub fn lookup(self: *const Catalog, id: []const u8) ?Meta {
        if (self.models.get(id)) |meta| return meta;
        const slash = std.mem.lastIndexOfScalar(u8, id, '/') orelse return null;
        return self.models.get(id[slash + 1 ..]);
    }
};

var published: std.atomic.Value(?*Catalog) = .init(null);
var retired_stale: ?*Catalog = null;
var load_mutex: std.Io.Mutex = .init;
var load_attempted = false;
var async_started: std.atomic.Value(bool) = .init(false);
var settled: std.atomic.Value(bool) = .init(false);

/// Non-blocking, allocation-free read of the loaded catalog. Null until a
/// load finishes (or when models.dev and the cache are both unavailable).
/// Returned slices live for the rest of the process.
pub fn lookup(model_id: []const u8) ?Meta {
    const catalog = published.load(.acquire) orelse return null;
    return catalog.lookup(model_id);
}

/// Chooses among usable listed IDs: newest tool-capable model attributed to
/// the protocol's native vendor, first unknown native-family name, newest
/// known model with tools across vendors, then first usable ID. A missing
/// date sorts last and ties preserve listing order. The returned ID borrows
/// `ids`; the selection reads exactly one catalog snapshot.
pub fn preferredModel(protocol: Protocol, ids: []const []const u8) ?[]const u8 {
    const native: NativeVendor = switch (protocol) {
        .@"anthropic-messages" => .anthropic,
        .@"openai-responses", .@"openai-chat-completions" => .openai,
    };
    const catalog = published.load(.acquire);
    var first: ?[]const u8 = null;
    var named_native: ?[]const u8 = null;
    var preferred_native: Candidate = .{};
    var preferred_any: Candidate = .{};
    for (ids) |id| {
        if (std.ascii.findIgnoreCase(id, "-disabled") != null or std.ascii.findIgnoreCase(id, "deprecated") != null) continue;
        if (first == null) first = id;
        const bare = if (std.mem.lastIndexOfScalar(u8, id, '/')) |slash| id[slash + 1 ..] else id;
        const native_name = switch (native) {
            .anthropic => std.ascii.startsWithIgnoreCase(bare, "claude-"),
            .openai => std.ascii.startsWithIgnoreCase(bare, "gpt-") or
                (bare.len >= 2 and std.ascii.toLower(bare[0]) == 'o' and std.ascii.isDigit(bare[1])),
        };
        const snapshot = catalog orelse {
            if (native_name) return id;
            continue;
        };
        const bare_meta = if (bare.len < id.len) snapshot.models.getPtr(bare) else null;
        const meta = (snapshot.models.getPtr(id) orelse bare_meta) orelse {
            if (native_name and named_native == null) named_native = id;
            continue;
        };
        const native_date = meta.native_tool_dates.get(native) orelse
            (if (bare_meta) |value| value.native_tool_dates.get(native) else null) orelse
            (if (!snapshot.has_native_attribution and native_name and meta.tool_call) @as(?[]const u8, meta.release_date) else null);
        if (native_date) |date| preferred_native.consider(id, date);
        if (meta.tool_call) preferred_any.consider(id, meta.release_date);
    }
    return preferred_native.id orelse named_native orelse preferred_any.id orelse first;
}

const Candidate = struct {
    id: ?[]const u8 = null,
    date: []const u8 = "",

    fn consider(self: *Candidate, id: []const u8, date: []const u8) void {
        if (self.id == null or std.mem.order(u8, date, self.date) == .gt) self.* = .{ .id = id, .date = date };
    }
};

test "provider default prefers the newest listed model with tools and keeps listing order for ties or fallback" {
    const catalog = try decodeForTesting(std.testing.allocator,
        \\{"provider":{"models":{
        \\"undated":{"tool_call":true},
        \\"old":{"tool_call":true,"release_date":"2025-01-01"},
        \\"recent":{"tool_call":true,"release_date":"2026-06-01"},
        \\"recent-twin":{"tool_call":true,"release_date":"2026-06-01"},
        \\"not-listed":{"tool_call":true,"release_date":"2026-08-01"},
        \\"no-tools":{"tool_call":false,"release_date":"2026-07-01"}}}}
    );
    const previous = swapForTesting(catalog);
    defer swapForTesting(previous).?.destroy();
    const protocol: Protocol = .@"anthropic-messages";
    try std.testing.expectEqualStrings("recent", preferredModel(protocol, &.{ "unknown", "no-tools", "undated", "old", "recent", "recent-twin" }).?);
    try std.testing.expectEqualStrings("recent-twin", preferredModel(protocol, &.{ "recent-twin", "recent" }).?);
    try std.testing.expectEqualStrings("proxy/custom", preferredModel(protocol, &.{ "proxy/custom", "no-tools", "another" }).?);
    try std.testing.expect(preferredModel(protocol, &.{}) == null);
}

test "provider default prefers native tool support and never selects disabled or deprecated IDs" {
    const alloc = std.testing.allocator;
    const live = try decodeForTesting(alloc,
        \\{"proxy":{"models":{"claude-older":{"tool_call":true,"release_date":"2026-11-10"},"any-model":{"tool_call":true,"release_date":"2026-11-09"}}},
        \\"anthropic":{"models":{
        \\"claude-older":{"tool_call":true,"release_date":"2026-11-04"},
        \\"opaque-native":{"tool_call":true,"release_date":"2026-11-06"},
        \\"claude-no-tools":{"tool_call":false,"release_date":"2026-11-07"},
        \\"claude-deprecated":{"tool_call":true,"release_date":"2026-11-08"},
        \\"claude-new-disabled":{"tool_call":true,"release_date":"2026-11-08"}}},
        \\"openai":{"models":{"o3":{"tool_call":true}}}}
    );
    defer live.destroy();
    const bytes = try renderCache(alloc, live);
    defer alloc.free(bytes);
    const cached = (try parseCache(alloc, bytes)).?;
    const previous = swapForTesting(cached);
    defer swapForTesting(previous).?.destroy();

    const anthropic: Protocol = .@"anthropic-messages";
    try std.testing.expectEqualStrings("proxy/opaque-native", preferredModel(anthropic, &.{ "any-model", "claude-older", "claude-deprecated", "claude-new-disabled", "proxy/opaque-native" }).?);
    try std.testing.expectEqualStrings("proxy/claude-unknown", preferredModel(anthropic, &.{ "any-model", "claude-no-tools", "proxy/claude-unknown" }).?);
    try std.testing.expectEqualStrings("any-model", preferredModel(anthropic, &.{ "claude-no-tools", "any-model" }).?);
    try std.testing.expectEqualStrings("first", preferredModel(anthropic, &.{ "first-DEPRECATED", "first", "second" }).?);
    try std.testing.expect(preferredModel(anthropic, &.{ "claude-deprecated", "claude-new-disabled" }) == null);
    for ([_]Protocol{ .@"openai-responses", .@"openai-chat-completions" }) |protocol| {
        try std.testing.expectEqualStrings("o3", preferredModel(protocol, &.{ "any-model", "claude-older", "o3" }).?);
        try std.testing.expectEqualStrings("gpt-unknown", preferredModel(protocol, &.{ "any-model", "other", "gpt-unknown" }).?);
        try std.testing.expectEqualStrings("o9", preferredModel(protocol, &.{ "any-model", "other", "o9" }).?);
    }
}

/// Starts the one-per-process load on a detached thread; never blocks.
pub fn ensureLoadedAsync() void {
    // Unit tests never reach the network or the real profile; they install
    // fixtures through `swapForTesting`.
    if (comptime builtin.is_test) return;
    if (settled.load(.acquire) or async_started.swap(true, .acq_rel)) return;
    const thread = std.Thread.spawn(.{}, ensureLoaded, .{}) catch |err| {
        telemetry.log(.err, "catalog", .{}, "model catalog worker failed err={s}", .{@errorName(err)});
        async_started.store(false, .release);
        return;
    };
    thread.detach();
}

/// Starts the load if needed and waits up to `timeout_ms` for it to settle.
/// A fresh cache settles in milliseconds; a slow network is abandoned to
/// the background thread and later lookups see the result.
pub fn awaitLoaded(timeout_ms: u32) std.Io.Cancelable!void {
    return awaitLoadedCancelable(timeout_ms, null);
}

/// Same as `awaitLoaded`, exiting promptly if `cancel_flag` is set.
pub fn awaitLoadedCancelable(timeout_ms: u32, cancel_flag: ?*std.atomic.Value(bool)) std.Io.Cancelable!void {
    if (comptime builtin.is_test) return;
    if (cancel_flag) |flag| if (flag.load(.seq_cst)) return;
    ensureLoadedAsync();
    const deadline = io_mod.awakeMillis() + timeout_ms;
    while (!settled.load(.acquire) and io_mod.awakeMillis() < deadline) {
        if (cancel_flag) |flag| if (flag.load(.seq_cst)) return;
        try io_mod.sleep(5 * std.time.ns_per_ms);
    }
}

/// Loads the catalog once per process, waiting for an in-flight load.
/// Failures leave lookups returning null and emit metadata-only diagnostics.
pub fn ensureLoaded() void {
    if (comptime builtin.is_test) return;
    if (published.load(.acquire) != null) return;
    const zio = io_mod.getIo();
    load_mutex.lockUncancelable(zio);
    defer load_mutex.unlock(zio);
    if (load_attempted) return;
    load_attempted = true;
    defer settled.store(true, .release);
    // The published catalog lives for the rest of the process, so it must not
    // borrow a caller's (possibly scoped) allocator.
    const alloc = std.heap.smp_allocator;
    const catalog = loadWithStalePublish(alloc, io_mod.getenv("HOME"), test_config.get().models_dev_url orelse default_url, nowSeconds(), true) catch |err| {
        telemetry.log(.warn, "catalog", .{}, "model catalog load failed err={s}", .{@errorName(err)});
        return;
    };
    if (catalog) |value| published.store(value, .release);
}

/// Test-only: publishes `catalog` (or clears with null) and returns the
/// previous snapshot for the caller to restore and destroy.
pub fn swapForTesting(catalog: ?*Catalog) ?*Catalog {
    if (comptime !builtin.is_test) @compileError("swapForTesting is test-only");
    return published.swap(catalog, .acq_rel);
}

/// Test-only: decodes a models.dev-shaped document into an owned catalog.
pub fn decodeForTesting(alloc: Allocator, bytes: []const u8) !*Catalog {
    if (comptime !builtin.is_test) @compileError("decodeForTesting is test-only");
    return decode(alloc, bytes);
}

fn nowSeconds() i64 {
    return @divFloor(io_mod.milliTimestamp(), 1000);
}

/// Fresh cache → no network. Otherwise fetch; on failure fall back to the
/// stale cache. Null when neither source is usable. Caller owns the result.
fn load(alloc: Allocator, home: ?[]const u8, url: []const u8, now: i64) Allocator.Error!?*Catalog {
    return loadWithStalePublish(alloc, home, url, now, false);
}

fn loadWithStalePublish(alloc: Allocator, home: ?[]const u8, url: []const u8, now: i64, publish_stale: bool) Allocator.Error!?*Catalog {
    const cache_path: ?[]u8 = if (home) |value| cachePath(alloc, value) catch |err| switch (err) {
        error.InvalidPath => null,
        error.OutOfMemory => return error.OutOfMemory,
    } else null;
    defer if (cache_path) |path| mem_utils.free(alloc, path);

    var stale: ?*Catalog = null;
    if (cache_path) |path| if (try readCache(alloc, path)) |cached| {
        const age = now - cached.fetched;
        if (cached.has_native_attribution and age >= 0 and age < cache_ttl_seconds) return cached;
        stale = cached;
        if (publish_stale) {
            // Expose stale metadata immediately so lookups and awaitLoaded
            // never stall on a slow network refresh.
            published.store(cached, .release);
            settled.store(true, .release);
        }
    };
    const fetched = fetchCatalog(alloc, url, now) catch |err| {
        if (err == error.OutOfMemory) {
            if (stale) |value| {
                if (publish_stale) retired_stale = value else value.destroy();
            }
            return error.OutOfMemory;
        }
        telemetry.log(.warn, "catalog", .{}, "model catalog fetch failed err={s} stale={}", .{ @errorName(err), stale != null });
        return stale;
    };
    if (stale) |value| {
        if (publish_stale) retired_stale = value else value.destroy();
    }
    if (cache_path) |path| writeCache(alloc, home.?, path, fetched) catch |err| {
        telemetry.log(.warn, "catalog", .{}, "model catalog cache write failed err={s}", .{@errorName(err)});
    };
    return fetched;
}

fn cachePath(alloc: Allocator, home: []const u8) ![]u8 {
    if (!std.fs.path.isAbsolute(home)) return error.InvalidPath;
    return std.fs.path.join(alloc, &.{ home, profile_paths.root_dir_name, cache_dir_name, cache_file_name });
}

fn fetchCatalog(alloc: Allocator, url: []const u8, now: i64) !*Catalog {
    var never = std.atomic.Value(bool).init(false);
    const response = try getBounded(alloc, url, null, &.{}, &never, fetch_timeout_ms, max_catalog_bytes, false);
    defer mem_utils.free(alloc, response.body);
    if (response.status.class() != .success) return error.UnexpectedHttpStatus;
    const catalog = try decode(alloc, response.body);
    catalog.fetched = now;
    return catalog;
}

// ---------------------------------------------------------------------------
// Decode

const RawOption = struct {
    type: ?[]const u8 = null,
    values: ?[]const ?[]const u8 = null,
};

const RawModel = struct {
    name: ?[]const u8 = null,
    family: ?[]const u8 = null,
    tool_call: ?bool = null,
    reasoning: ?bool = null,
    release_date: ?[]const u8 = null,
    reasoning_options: ?[]const RawOption = null,
    limit: ?struct { context: ?f64 = null, output: ?f64 = null } = null,
    cost: ?struct { input: ?f64 = null, output: ?f64 = null, cache_read: ?f64 = null, cache_write: ?f64 = null } = null,
    modalities: ?struct { input: ?[]const ?[]const u8 = null } = null,
};

const RawProvider = struct {
    models: ?std.json.ArrayHashMap(RawModel) = null,
};

/// Parses the models.dev document one provider at a time, reducing each to
/// the compact map before the next so peak memory stays near one provider.
fn decode(alloc: Allocator, bytes: []const u8) error{ OutOfMemory, InvalidCatalog }!*Catalog {
    return decodeUnmapped(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidCatalog,
    };
}

fn decodeUnmapped(alloc: Allocator, bytes: []const u8) !*Catalog {
    const catalog = try Catalog.create(alloc);
    errdefer catalog.destroy();
    const arena = catalog.arena.allocator();

    var scratch: std.heap.ArenaAllocator = .init(alloc);
    defer scratch.deinit();
    var effort_lists: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    defer {
        for (effort_lists.items) |*list| list.deinit(alloc);
        effort_lists.deinit(alloc);
    }
    var scanner = std.json.Scanner.initCompleteInput(alloc, bytes);
    defer scanner.deinit();
    const options: std.json.ParseOptions = .{
        .ignore_unknown_fields = true,
        .max_value_len = bytes.len,
        .allocate = .alloc_if_needed,
        .duplicate_field_behavior = .use_last,
    };

    if (try scanner.next() != .object_begin) return error.InvalidCatalog;
    while (true) {
        _ = scratch.reset(.retain_capacity);
        const provider_id: []const u8 = switch (try scanner.nextAlloc(scratch.allocator(), .alloc_if_needed)) {
            .object_end => break,
            .string => |name| name,
            .allocated_string => |name| name,
            else => return error.InvalidCatalog,
        };
        if (try scanner.peekNextTokenType() != .object_begin) {
            try scanner.skipValue();
            continue;
        }
        const provider = try std.json.innerParse(RawProvider, scratch.allocator(), &scanner, options);
        const models = provider.models orelse continue;
        var iterator = models.map.iterator();
        const vendor = std.meta.stringToEnum(NativeVendor, provider_id);
        while (iterator.next()) |entry| try mergeModel(arena, alloc, &catalog.models, &effort_lists, entry.key_ptr.*, entry.value_ptr.*, vendor);
    }
    if (try scanner.next() != .end_of_document) return error.InvalidCatalog;
    for (catalog.models.values(), effort_lists.items) |*meta, list| {
        if (list.items.len != 0) meta.efforts = try arena.dupe([]const u8, list.items);
    }
    return catalog;
}

/// First non-zero/non-empty wins per field, booleans OR, efforts union.
fn mergeModel(arena: Allocator, effort_alloc: Allocator, models: *std.StringArrayHashMapUnmanaged(Meta), effort_lists: *std.ArrayList(std.ArrayList([]const u8)), id: []const u8, raw: RawModel, vendor: ?NativeVendor) Allocator.Error!void {
    try effort_lists.ensureUnusedCapacity(effort_alloc, 1);
    const gop = try models.getOrPut(arena, id);
    if (!gop.found_existing) {
        gop.key_ptr.* = try mem_utils.dupe(arena, id);
        gop.value_ptr.* = .{};
        effort_lists.appendAssumeCapacity(.empty);
    }
    const meta = gop.value_ptr;
    if (meta.name.len == 0) if (raw.name) |value| {
        meta.name = try mem_utils.dupe(arena, value);
    };
    if (meta.family.len == 0) if (raw.family) |value| {
        meta.family = try mem_utils.dupe(arena, value);
    };
    if (meta.release_date.len == 0) if (raw.release_date) |value| {
        meta.release_date = try mem_utils.dupe(arena, value);
    };
    if (raw.limit) |limit| {
        if (meta.context == 0) meta.context = toU32(limit.context orelse 0);
        if (meta.max_output == 0) meta.max_output = toU32(limit.output orelse 0);
    }
    if (raw.cost) |cost| {
        if (meta.input_cost == 0) meta.input_cost = nonNegative(cost.input);
        if (meta.output_cost == 0) meta.output_cost = nonNegative(cost.output);
        if (meta.cache_read_cost == 0) meta.cache_read_cost = nonNegative(cost.cache_read);
        if (meta.cache_write_cost == 0) meta.cache_write_cost = nonNegative(cost.cache_write);
    }
    meta.tool_call = meta.tool_call or (raw.tool_call orelse false);
    if (raw.tool_call orelse false) if (vendor) |native| {
        const date = raw.release_date orelse "";
        meta.native_tool_dates.set(native, if (std.mem.eql(u8, date, meta.release_date)) meta.release_date else try mem_utils.dupe(arena, date));
    };
    meta.reasoning = meta.reasoning or (raw.reasoning orelse false);
    if (raw.modalities) |modalities| if (modalities.input) |inputs| for (inputs) |input| {
        if (input) |value| if (std.mem.eql(u8, value, "image")) {
            meta.vision = true;
        };
    };
    if (raw.reasoning_options) |options| {
        const efforts = &effort_lists.items[gop.index];
        for (options) |option| {
            const kind = option.type orelse continue;
            if (!std.mem.eql(u8, kind, "effort")) continue;
            for (option.values orelse &.{}) |value| if (value) |label| {
                try insertEffort(effort_alloc, arena, efforts, label);
            };
        }
    }
}

fn toU32(value: f64) u32 {
    if (!(value > 0)) return 0;
    if (value >= @as(f64, @floatFromInt(std.math.maxInt(u32)))) return std.math.maxInt(u32);
    return @intFromFloat(value);
}

fn nonNegative(value: ?f64) f64 {
    const v = value orelse return 0;
    return if (std.math.isFinite(v) and v > 0) v else 0;
}

fn effortRank(label: []const u8) ?usize {
    for (known_efforts, 0..) |known, index| if (std.mem.eql(u8, known, label)) return index;
    return null;
}

fn effortLess(a: []const u8, b: []const u8) bool {
    const ra = effortRank(a);
    const rb = effortRank(b);
    if (ra != null and rb != null) return ra.? < rb.?;
    if (ra != null) return true;
    if (rb != null) return false;
    return std.mem.lessThan(u8, a, b);
}

fn internEffort(arena: Allocator, label: []const u8) Allocator.Error![]const u8 {
    if (effortRank(label)) |rank| return known_efforts[rank];
    return mem_utils.dupe(arena, label);
}

/// Inserts `label` into `list` in known-then-sorted order without leaking
/// intermediate slice growth into `arena`.
fn insertEffort(list_alloc: Allocator, arena: Allocator, list: *std.ArrayList([]const u8), label: []const u8) Allocator.Error!void {
    if (label.len == 0) return;
    var insert_at: usize = list.items.len;
    for (list.items, 0..) |existing, index| {
        if (std.mem.eql(u8, existing, label)) return;
        if (insert_at == list.items.len and effortLess(label, existing)) insert_at = index;
    }
    try list.insert(list_alloc, insert_at, try internEffort(arena, label));
}

// ---------------------------------------------------------------------------
// Cache file: {"fetched":<unix>,"models":{"<id>":{compact fields}}}

const CacheMeta = struct {
    n: ?[]const u8 = null,
    f: ?[]const u8 = null,
    c: ?u32 = null,
    o: ?u32 = null,
    i: ?f64 = null,
    u: ?f64 = null,
    cr: ?f64 = null,
    cw: ?f64 = null,
    t: ?bool = null,
    r: ?bool = null,
    v: ?bool = null,
    d: ?[]const u8 = null,
    e: ?[]const []const u8 = null,
    ta: ?[]const u8 = null,
    to: ?[]const u8 = null,

    fn from(meta: Meta) CacheMeta {
        return .{
            .n = if (meta.name.len != 0) meta.name else null,
            .f = if (meta.family.len != 0) meta.family else null,
            .c = if (meta.context != 0) meta.context else null,
            .o = if (meta.max_output != 0) meta.max_output else null,
            .i = if (meta.input_cost != 0) meta.input_cost else null,
            .u = if (meta.output_cost != 0) meta.output_cost else null,
            .cr = if (meta.cache_read_cost != 0) meta.cache_read_cost else null,
            .cw = if (meta.cache_write_cost != 0) meta.cache_write_cost else null,
            .t = if (meta.tool_call) true else null,
            .r = if (meta.reasoning) true else null,
            .v = if (meta.vision) true else null,
            .d = if (meta.release_date.len != 0) meta.release_date else null,
            .e = if (meta.efforts.len != 0) meta.efforts else null,
            .ta = meta.native_tool_dates.get(.anthropic),
            .to = meta.native_tool_dates.get(.openai),
        };
    }

    fn toOwnedMeta(self: CacheMeta, arena: Allocator) Allocator.Error!Meta {
        const name = if (self.n) |v| (if (v.len != 0) try mem_utils.dupe(arena, v) else "") else "";
        const family = if (self.f) |v| (if (v.len != 0) try mem_utils.dupe(arena, v) else "") else "";
        const release_date = if (self.d) |v| (if (v.len != 0) try mem_utils.dupe(arena, v) else "") else "";
        const efforts: []const []const u8 = if (self.e) |items| blk: {
            if (items.len == 0) break :blk &.{};
            const owned = try arena.alloc([]const u8, items.len);
            for (items, owned) |label, *dest| dest.* = try internEffort(arena, label);
            break :blk owned;
        } else &.{};
        const ta: ?[]const u8 = if (self.ta) |date|
            (if (std.mem.eql(u8, date, release_date)) release_date else if (date.len == 0) "" else try mem_utils.dupe(arena, date))
        else
            null;
        const to: ?[]const u8 = if (self.to) |date|
            (if (std.mem.eql(u8, date, release_date)) release_date else if (date.len == 0) "" else try mem_utils.dupe(arena, date))
        else
            null;
        return .{
            .name = name,
            .family = family,
            .context = self.c orelse 0,
            .max_output = self.o orelse 0,
            .input_cost = nonNegative(self.i),
            .output_cost = nonNegative(self.u),
            .cache_read_cost = nonNegative(self.cr),
            .cache_write_cost = nonNegative(self.cw),
            .tool_call = self.t orelse false,
            .reasoning = self.r orelse false,
            .vision = self.v orelse false,
            .release_date = release_date,
            .efforts = efforts,
            .native_tool_dates = .init(.{ .anthropic = ta, .openai = to }),
        };
    }
};

const CacheFile = struct {
    version: ?u8 = null,
    fetched: ?i64 = null,
    models: ?std.json.ArrayHashMap(CacheMeta) = null,
};

/// Missing, unreadable, or corrupt caches all read as null.
fn readCache(alloc: Allocator, path: []const u8) Allocator.Error!?*Catalog {
    const zio = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(zio, path, .{}) catch |err| {
        if (err != error.FileNotFound) telemetry.log(.warn, "catalog", .{}, "model catalog cache open failed err={s}", .{@errorName(err)});
        return null;
    };
    defer file.close(zio);
    const bytes = io_mod.readFileToEnd(alloc, &file, max_catalog_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            telemetry.log(.warn, "catalog", .{}, "model catalog cache read failed err={s}", .{@errorName(err)});
            return null;
        },
    };
    defer mem_utils.free(alloc, bytes);
    return parseCache(alloc, bytes);
}

fn parseCache(alloc: Allocator, bytes: []const u8) Allocator.Error!?*Catalog {
    var scratch: std.heap.ArenaAllocator = .init(alloc);
    defer scratch.deinit();
    const parsed = std.json.parseFromSliceLeaky(CacheFile, scratch.allocator(), bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_if_needed,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            telemetry.log(.warn, "catalog", .{}, "model catalog cache parse failed err={s}", .{@errorName(err)});
            return null;
        },
    };
    const models = parsed.models orelse return null;
    const fetched = parsed.fetched orelse return null;
    const catalog = try Catalog.create(alloc);
    errdefer catalog.destroy();
    const arena = catalog.arena.allocator();
    catalog.fetched = fetched;
    catalog.has_native_attribution = parsed.version == native_attribution_cache_version;
    try catalog.models.ensureTotalCapacity(arena, models.map.count());
    var iterator = models.map.iterator();
    while (iterator.next()) |entry| {
        const key = try mem_utils.dupe(arena, entry.key_ptr.*);
        const meta = try entry.value_ptr.toOwnedMeta(arena);
        catalog.models.putAssumeCapacity(key, meta);
    }
    return catalog;
}

fn renderCache(alloc: Allocator, catalog: *const Catalog) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
    try json.beginObject();
    try json.objectField("version");
    try json.write(native_attribution_cache_version);
    try json.objectField("fetched");
    try json.write(catalog.fetched);
    try json.objectField("models");
    try json.beginObject();
    var iterator = catalog.models.iterator();
    while (iterator.next()) |entry| {
        try json.objectField(entry.key_ptr.*);
        try json.write(CacheMeta.from(entry.value_ptr.*));
    }
    try json.endObject();
    try json.endObject();
    return out.toOwnedSlice();
}

/// Writes the compact cache with private permissions (POSIX directories 0700,
/// files 0600; Windows uses inherited directory access), replaced by rename.
/// The cache is disposable, so e2e runs that forbid durable mutation skip it.
fn writeCache(alloc: Allocator, home: []const u8, path: []const u8, catalog: *const Catalog) !void {
    if (test_config.get().fail_on_durable_mutation orelse false) return;
    const zio = io_mod.getIo();
    const private_dir = io_mod.private_dir_permissions;
    const root = try std.fs.path.join(alloc, &.{ home, profile_paths.root_dir_name });
    defer mem_utils.free(alloc, root);
    std.Io.Dir.createDirAbsolute(zio, root, private_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const dir_path = std.fs.path.dirname(path).?;
    std.Io.Dir.createDirAbsolute(zio, dir_path, private_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var dir = try std.Io.Dir.openDirAbsolute(zio, dir_path, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(zio);
    try dir.setPermissions(zio, private_dir);

    const text = try renderCache(alloc, catalog);
    defer mem_utils.free(alloc, text);
    var random_bytes: [8]u8 = undefined;
    zio.random(&random_bytes);
    const temp_name = try std.fmt.allocPrint(alloc, ".{s}.tmp.{s}", .{ cache_file_name, std.fmt.bytesToHex(random_bytes, .lower) });
    defer mem_utils.free(alloc, temp_name);
    var renamed = false;
    defer if (!renamed) dir.deleteFile(zio, temp_name) catch {};
    {
        var file = try dir.createFile(zio, temp_name, .{ .exclusive = true, .permissions = io_mod.private_file_permissions });
        defer file.close(zio);
        try file.setPermissions(zio, io_mod.private_file_permissions);
        try file.writeStreamingAll(zio, text);
    }
    try std.Io.Dir.rename(dir, temp_name, dir, cache_file_name, zio);
    renamed = true;
}

// ---------------------------------------------------------------------------
// Bounded HTTP GET shared with configured-provider model listing.

const transport = @import("../../providers/client.zig");

pub const GetResponse = struct {
    status: std.http.Status,
    /// Owned by the caller.
    body: []u8,
};

const GetOperation = struct {
    client: *http_proxy.Client,
    uri: std.Uri,
    authorization: ?[]const u8,
    extra_headers: []const std.http.Header,

    pub fn run(self: *GetOperation) !transport.OpenedPost {
        var headers: http_proxy.Client.Request.Headers = .{
            .accept_encoding = .omit,
            .user_agent = .{ .override = transport.user_agent },
        };
        if (self.authorization) |value| headers.authorization = .{ .override = value };
        return .{ .request = try self.client.request(.GET, self.uri, .{
            .headers = headers,
            .extra_headers = self.extra_headers,
            .keep_alive = false,
            .redirect_behavior = .unhandled,
        }) };
    }
};

/// GETs `url` within `timeout_ms` total, honoring `cancel`, and reads at most
/// `max_bytes` of an identity-encoded body regardless of status.
/// When `quiet`, bounded termination diagnostics are debug-only.
pub fn getBounded(
    alloc: Allocator,
    url: []const u8,
    authorization: ?[]const u8,
    extra_headers: []const std.http.Header,
    cancel: *std.atomic.Value(bool),
    timeout_ms: i64,
    max_bytes: usize,
    comptime quiet: bool,
) !GetResponse {
    var uri = try std.Uri.parse(url);
    uri.scheme = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) "https" else if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) "http" else return error.UnsupportedUriScheme;
    const zio = io_mod.getIo();
    const deadline = std.Io.Clock.Timestamp.fromNow(zio, .{ .clock = .awake, .raw = .fromMilliseconds(timeout_ms) });
    var client: http_proxy.Client = .{ .allocator = alloc, .io = zio };
    defer client.deinit();
    var operation = GetOperation{ .client = &client, .uri = uri, .authorization = authorization, .extra_headers = extra_headers };
    var opened = try transport.runBoundedHttpOperation(transport.OpenedPost, alloc, cancel, deadline, &operation, quiet);
    defer opened.deinit(alloc);
    const http = &opened.request.?;
    var watch: transport.CancelWatch = .{};
    defer watch.stop();
    if (http.connection) |connection| try watch.start(cancel, deadline, connection.stream_writer.stream);
    try http.sendBodiless();
    var response = try http.receiveHead(&.{});
    if (response.head.content_encoding != .identity) return error.UnsupportedContentEncoding;
    var transfer: [64 * 1024]u8 = undefined;
    const reader = response.reader(&transfer);
    const body = reader.allocRemaining(alloc, .limited(max_bytes)) catch |err| {
        if (cancel.load(.seq_cst)) return error.Cancelled;
        return err;
    };
    return .{ .status = response.head.status, .body = body };
}

// ---------------------------------------------------------------------------
// Tests

const fixture =
    \\{
    \\  "alpha": {"id":"alpha","models":{
    \\    "shared/model": {"id":"shared/model","name":"","family":"fam","tool_call":false,"reasoning":true,
    \\      "reasoning_options":[{"type":"effort","values":["high","low","turbo"]},{"type":"toggle"}],
    \\      "modalities":{"input":["text"],"output":["text"]},
    \\      "limit":{"context":0,"output":64000},
    \\      "cost":{"input":1.25,"output":10,"tiers":[{"x":1}]}},
    \\    "plain": {"name":"Plain","reasoning":false,"tool_call":true,"limit":{"context":8192,"output":4096}}
    \\  }},
    \\  "beta": {"id":"beta","env":["X"],"models":{
    \\    "shared/model": {"name":"Shared","family":"other","tool_call":true,"reasoning":false,
    \\      "reasoning_options":[{"type":"effort","values":["none","max","low",null,"alpha"]}],
    \\      "modalities":{"input":["text","image"]},
    \\      "limit":{"context":400000,"output":1},
    \\      "cost":{"input":2,"output":20,"cache_read":0.125,"cache_write":1.5},"interleaved":{"field":"x"}}
    \\  }}
    \\}
;

fn expectEfforts(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try std.testing.expectEqualStrings(e, a);
}

test "decode merges providers: first non-empty wins, booleans OR, efforts union in known order" {
    const catalog = try decode(std.testing.allocator, fixture);
    defer catalog.destroy();
    try std.testing.expectEqual(@as(usize, 2), catalog.models.count());

    const shared = catalog.lookup("shared/model").?;
    try std.testing.expectEqualStrings("Shared", shared.name);
    try std.testing.expectEqualStrings("fam", shared.family);
    try std.testing.expectEqual(@as(u32, 400000), shared.context);
    try std.testing.expectEqual(@as(u32, 64000), shared.max_output);
    try std.testing.expectEqual(@as(f64, 1.25), shared.input_cost);
    try std.testing.expectEqual(@as(f64, 10), shared.output_cost);
    try std.testing.expectEqual(@as(f64, 0.125), shared.cache_read_cost);
    try std.testing.expectEqual(@as(f64, 1.5), shared.cache_write_cost);
    try std.testing.expect(shared.tool_call and shared.reasoning and shared.vision);
    try expectEfforts(&.{ "none", "low", "high", "max", "alpha", "turbo" }, shared.efforts);

    const plain = catalog.lookup("plain").?;
    try std.testing.expect(!plain.reasoning and plain.tool_call and !plain.vision);
    try std.testing.expectEqual(@as(usize, 0), plain.efforts.len);
}

test "decode rejects documents that are not a provider object" {
    try std.testing.expectError(error.InvalidCatalog, decode(std.testing.allocator, "[]"));
    try std.testing.expectError(error.InvalidCatalog, decode(std.testing.allocator, "{} {}"));
}

test "cache round-trips the compact map and rejects corrupt files" {
    const alloc = std.testing.allocator;
    const catalog = try decode(alloc, fixture);
    defer catalog.destroy();
    catalog.fetched = 1234;
    const text = try renderCache(alloc, catalog);
    defer alloc.free(text);
    const restored = (try parseCache(alloc, text)).?;
    defer restored.destroy();
    try std.testing.expectEqual(@as(i64, 1234), restored.fetched);
    try std.testing.expectEqualDeep(catalog.lookup("shared/model").?, restored.lookup("shared/model").?);
    try std.testing.expectEqualDeep(catalog.lookup("plain").?, restored.lookup("plain").?);

    try std.testing.expect(try parseCache(alloc, "{\"fetched\":1") == null);
    try std.testing.expect(try parseCache(alloc, "{\"fetched\":1}") == null);
    try std.testing.expect(try parseCache(alloc, "{\"models\":{}}") == null);
}

const TestHome = struct {
    tmp: std.testing.TmpDir,
    home: []u8,

    fn init() !TestHome {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "."), .tmp = tmp };
    }

    fn deinit(self: *TestHome) void {
        std.testing.allocator.free(self.home);
        self.tmp.cleanup();
    }

    fn writeCacheText(self: *TestHome, text: []const u8) !void {
        try self.tmp.dir.createDirPath(io_mod.getIo(), ".reirin/cache");
        var file = try self.tmp.dir.createFile(io_mod.getIo(), ".reirin/cache/models-dev.json", .{ .truncate = true });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), text);
    }
};

const CatalogServer = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server = undefined,
    reply: []const u8 = "",
    thread: ?std.Thread = null,

    fn start(self: *CatalogServer, reply: []const u8, count: usize) !void {
        self.* = .{ .reply = reply };
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try address.listen(self.io_backend.io(), .{ .reuse_address = true });
        self.thread = try std.Thread.spawn(.{}, run, .{ self, count });
    }

    fn run(self: *CatalogServer, count: usize) void {
        const zio = self.io_backend.io();
        for (0..count) |_| {
            var connection = self.server.accept(zio) catch return;
            defer connection.close(zio);
            var buffer: [4096]u8 = undefined;
            var reader = connection.reader(zio, &buffer);
            var tail: [4]u8 = .{ 0, 0, 0, 0 };
            while (!std.mem.eql(u8, &tail, "\r\n\r\n")) {
                const byte = reader.interface.takeByte() catch return;
                tail = .{ tail[1], tail[2], tail[3], byte };
            }
            transport.writeLoopbackGatewayBytes(zio, connection, self.reply) catch return;
        }
    }

    fn url(self: *CatalogServer, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "http://127.0.0.1:{d}/api.json", .{self.server.socket.address.getPort()}) catch unreachable;
    }

    fn deinit(self: *CatalogServer) void {
        if (self.thread) |thread| thread.join();
        self.server.deinit(self.io_backend.io());
    }
};

fn okReply(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) ++ body;
}

const dead_url = "http://127.0.0.1:0/api.json";

test "fresh cache is used without network; stale cache is refreshed and rewritten" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home = try TestHome.init();
    defer home.deinit();
    try home.writeCacheText("{\"version\":2,\"fetched\":1000,\"models\":{\"cached\":{\"c\":5}}}");

    const fresh = (try load(alloc, home.home, dead_url, 1000 + cache_ttl_seconds - 1)).?;
    defer fresh.destroy();
    try std.testing.expectEqual(@as(u32, 5), fresh.lookup("cached").?.context);

    var server: CatalogServer = undefined;
    try server.start(okReply("{\"p\":{\"models\":{\"live\":{\"limit\":{\"context\":7}}}}}"), 1);
    defer server.deinit();
    var url_buffer: [64]u8 = undefined;
    const refreshed = (try load(alloc, home.home, server.url(&url_buffer), 1000 + cache_ttl_seconds)).?;
    defer refreshed.destroy();
    try std.testing.expect(refreshed.lookup("cached") == null);
    try std.testing.expectEqual(@as(u32, 7), refreshed.lookup("live").?.context);

    const path = try cachePath(alloc, home.home);
    defer alloc.free(path);
    const rewritten = (try readCache(alloc, path)).?;
    defer rewritten.destroy();
    try std.testing.expectEqual(1000 + cache_ttl_seconds, rewritten.fetched);
    try std.testing.expectEqual(@as(u32, 7), rewritten.lookup("live").?.context);
    const stat = try home.tmp.dir.statFile(io_mod.getIo(), ".reirin/cache/models-dev.json", .{});
    try std.testing.expect(rewritten.has_native_attribution);
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
    const dir_stat = try home.tmp.dir.statFile(io_mod.getIo(), ".reirin/cache", .{});
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(u32, 0o700), dir_stat.permissions.toMode() & 0o777);
}

test "fetch failure falls back to a stale cache, else no catalog" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home = try TestHome.init();
    defer home.deinit();
    try std.testing.expect(try load(alloc, home.home, dead_url, 10) == null);

    try home.writeCacheText("{\"fetched\":1,\"models\":{\"old\":{\"n\":\"Old\"}}}");
    const stale = (try load(alloc, home.home, dead_url, 1 + 10 * cache_ttl_seconds)).?;
    defer stale.destroy();
    try std.testing.expectEqualStrings("Old", stale.lookup("old").?.name);

    // A cache dated in the future is not fresh; with no network it is still the fallback.
    try home.writeCacheText("{\"fetched\":999,\"models\":{\"future\":{}}}");
    const future = (try load(alloc, home.home, dead_url, 10)).?;
    defer future.destroy();
    try std.testing.expect(future.lookup("future") != null);
}

test "corrupt cache is ignored and replaced by a successful fetch" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home = try TestHome.init();
    defer home.deinit();
    try home.writeCacheText("not json");
    try std.testing.expect(try load(alloc, home.home, dead_url, 10) == null);

    var server: CatalogServer = undefined;
    try server.start(okReply("{\"p\":{\"models\":{\"m\":{\"name\":\"M\"}}}}"), 1);
    defer server.deinit();
    var url_buffer: [64]u8 = undefined;
    const fetched = (try load(alloc, home.home, server.url(&url_buffer), 10)).?;
    defer fetched.destroy();
    try std.testing.expectEqualStrings("M", fetched.lookup("m").?.name);
}

test "non-success models.dev status is a fetch failure" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var server: CatalogServer = undefined;
    try server.start("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}", 1);
    defer server.deinit();
    var url_buffer: [64]u8 = undefined;
    try std.testing.expect(try load(alloc, null, server.url(&url_buffer), 10) == null);
}
