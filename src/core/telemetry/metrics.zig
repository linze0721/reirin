//! Cumulative series own their recording session, including an absent session.
//! Each export snapshot keeps those sessions in distinct OTLP resource envelopes.
const std = @import("std");
const otlp = @import("otlp.zig");
const span = @import("span.zig");
const consent = @import("consent.zig");
const io_mod = @import("../shared/io.zig");
const Signal = enum { metrics };
const Context = @import("context.zig").Context;
const bounds = [_]f64{ 0, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000, 100000, 1000000 };
const max_series: usize = 512;
const metrics_alloc = std.heap.smp_allocator;
const Series = struct {
    name: []const u8,
    unit: []const u8,
    attributes: []otlp.Attribute,
    session: ?[]u8,
    start: u64,
    last_touched: u64,
    flushed: bool = false,
    histogram: bool,
    total: u64 = 0,
    sum: f64 = 0,
    buckets: [bounds.len + 1]u64 = @splat(0),

    fn deinit(self: *Series, alloc: std.mem.Allocator) void {
        for (self.attributes) |attr| {
            alloc.free(attr.key);
            if (attr.value == .string) alloc.free(attr.value.string);
        }
        alloc.free(self.attributes);
        if (self.session) |id| alloc.free(id);
        self.* = undefined;
    }
};
var mutex: std.Io.Mutex = .init;
var series: std.ArrayList(Series) = .empty;
var touch_seq: u64 = 0;

// Metrics have no local sink. Do not accumulate data during an opt-out that a
// later opt-in could send as part of a cumulative snapshot.
pub fn count(comptime name: []const u8, ctx: Context, delta: u64, attrs: anytype) void {
    if (!consent.uploadEnabled()) return;
    update(name, ctx.session_id, delta, 0, "", false, attrs);
}
pub fn observe(comptime name: []const u8, ctx: Context, value: f64, comptime unit: []const u8, attrs: anytype) void {
    if (!consent.uploadEnabled()) return;
    if (!std.math.isFinite(value)) return;
    update(name, ctx.session_id, 1, value, unit, true, attrs);
}
fn update(comptime name: []const u8, session: ?[]const u8, delta: u64, value: f64, comptime unit: []const u8, histogram: bool, values: anytype) void {
    var attrs: span.Attributes = .{};
    defer attrs.deinit();
    attrs.fields(values);
    {
        const io = io_mod.getIo();
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        const item = getSeries(name, unit, histogram, session, attrs.slice()) orelse return;
        item.total +|= delta;
        if (histogram) {
            item.sum += value;
            var index: usize = 0;
            while (index < bounds.len and value > bounds[index]) : (index += 1) {}
            item.buckets[index] +|= 1;
        }
    }
}
fn getSeries(name: []const u8, unit: []const u8, histogram: bool, session: ?[]const u8, attrs: []const otlp.Attribute) ?*Series {
    for (series.items) |*item| {
        if (item.histogram == histogram and sameSession(item.session, session) and std.mem.eql(u8, item.name, name) and std.mem.eql(u8, item.unit, unit) and sameAttrs(item.attributes, attrs)) {
            touch_seq += 1;
            item.last_touched = touch_seq;
            item.flushed = false;
            return item;
        }
    }
    const copied = metrics_alloc.alloc(otlp.Attribute, attrs.len) catch return null;
    var copied_count: usize = 0;
    errdefer {
        for (copied[0..copied_count]) |attr| {
            metrics_alloc.free(attr.key);
            if (attr.value == .string) metrics_alloc.free(attr.value.string);
        }
        metrics_alloc.free(copied);
    }
    for (attrs, copied) |source, *dest| {
        const key = metrics_alloc.dupe(u8, source.key) catch return null;
        errdefer metrics_alloc.free(key);
        const value: otlp.Value = switch (source.value) {
            .string => |text| .{ .string = metrics_alloc.dupe(u8, text) catch return null },
            else => source.value,
        };
        dest.* = .{ .key = key, .value = value };
        copied_count += 1;
    }
    const copied_session: ?[]u8 = if (session) |id| (metrics_alloc.dupe(u8, id) catch return null) else null;
    errdefer if (copied_session) |id| metrics_alloc.free(id);
    touch_seq += 1;
    const next_series: Series = .{
        .name = name,
        .unit = unit,
        .histogram = histogram,
        .session = copied_session,
        .attributes = copied,
        .start = span.now(),
        .last_touched = touch_seq,
    };
    if (series.items.len >= max_series) {
        const evict_index = selectEvictionIndex();
        series.items[evict_index].deinit(metrics_alloc);
        _ = series.orderedRemove(evict_index);
        series.appendAssumeCapacity(next_series);
    } else {
        series.append(metrics_alloc, next_series) catch return null;
    }
    return &series.items[series.items.len - 1];
}

fn selectEvictionIndex() usize {
    var flushed_index: ?usize = null;
    var oldest_index: usize = 0;
    for (series.items, 0..) |item, index| {
        if (item.last_touched < series.items[oldest_index].last_touched) oldest_index = index;
        if (item.flushed) {
            if (flushed_index == null or item.last_touched < series.items[flushed_index.?].last_touched) {
                flushed_index = index;
            }
        }
    }
    return flushed_index orelse oldest_index;
}
fn sameSession(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |id| return b != null and std.mem.eql(u8, id, b.?);
    return b == null;
}
fn sameAttrs(a: []const otlp.Attribute, b: []const otlp.Attribute) bool {
    if (a.len != b.len) return false;
    for (a) |left| {
        const right = for (b) |candidate| {
            if (std.mem.eql(u8, left.key, candidate.key)) break candidate;
        } else return false;
        if (std.meta.activeTag(left.value) != std.meta.activeTag(right.value)) return false;
        const equal = switch (left.value) {
            .string => |value| std.mem.eql(u8, value, right.value.string),
            .int => |value| value == right.value.int,
            .double => |value| value == right.value.double,
            .bool => |value| value == right.value.bool,
        };
        if (!equal) return false;
    }
    return true;
}
pub fn flush() void {}

pub fn flushPending() void {}

fn flushWith(comptime enqueue: anytype) void {
    if (!consent.uploadEnabled()) return;
    var arena = std.heap.ArenaAllocator.init(metrics_alloc);
    defer arena.deinit();
    const envelopes = encode(&arena) catch return;
    for (envelopes) |envelope| _ = enqueue(.metrics, envelope);
}

const SessionContext = struct {
    pub fn hash(_: @This(), session: ?[]const u8) u32 {
        return if (session) |id| @truncate(std.hash.Wyhash.hash(0, id)) else 0;
    }

    pub fn eql(_: @This(), a: ?[]const u8, b: ?[]const u8, _: usize) bool {
        return sameSession(a, b);
    }
};

// The arena owns the envelopes and temporary grouping/resource storage. Encoding
// holds the metrics mutex so borrowed attributes and histogram buckets stay valid;
// enqueueing happens only after this function releases it.
fn encode(arena: *std.heap.ArenaAllocator) ![][]u8 {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    if (series.items.len == 0) return &.{};
    const allocator = arena.allocator();
    const Group = struct { first: usize, last: usize };
    var groups: std.ArrayHashMapUnmanaged(?[]const u8, Group, SessionContext, true) = .empty;
    defer groups.deinit(allocator);
    const next = try allocator.alloc(usize, series.items.len);
    for (series.items, 0..) |item, index| {
        next[index] = series.items.len;
        const entry = try groups.getOrPut(allocator, item.session);
        if (entry.found_existing) {
            next[entry.value_ptr.last] = index;
            entry.value_ptr.last = index;
        } else {
            entry.value_ptr.* = .{ .first = index, .last = index };
        }
    }
    const records = try allocator.alloc(otlp.MetricRecord, series.items.len);
    const envelopes = try allocator.alloc([]u8, groups.count());
    const now = span.now();
    for (groups.keys(), groups.values(), envelopes) |session, group, *envelope| {
        var count_records: usize = 0;
        var index = group.first;
        while (index < series.items.len) : (index = next[index]) {
            const item = &series.items[index];
            item.flushed = true;
            records[count_records] = .{
                .name = item.name,
                .unit = item.unit,
                .attributes = item.attributes,
                .start_time_unix_nano = item.start,
                .time_unix_nano = now,
                .data = if (item.histogram) .{ .histogram = .{ .count = item.total, .sum = item.sum, .bounds = &bounds, .bucket_counts = &item.buckets } } else .{ .counter = item.total },
            };
            count_records += 1;
        }
        const resource = try @import("telemetry.zig").resource(allocator, .{ .session_id = session });
        envelope.* = try otlp.encodeMetrics(allocator, resource, records[0..count_records]);
    }
    return envelopes;
}
pub fn deinit() void {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    for (series.items) |*item| item.deinit(metrics_alloc);
    series.deinit(metrics_alloc);
    series = .empty;
    touch_seq = 0;
}
test "telemetry cumulative metrics and explicit buckets" {
    deinit();
    const telemetry = @import("telemetry.zig");
    const consent_scope = telemetry.overrideConsentForTest(.{ .enabled = true });
    defer consent_scope.restore();
    const debug = telemetry.overrideDebugForTest(.{ .bench = true });
    defer debug.restore();
    defer deinit();
    count("test.counter", .{}, 2, .{ .kind = "test" });
    count("test.counter", .{}, 3, .{ .kind = "test" });
    observe("test.histogram", .{}, 2, "s", .{});
    observe("test.histogram", .{}, 3, "s", .{});
    try std.testing.expectEqual(@as(usize, 2), series.items.len);
    try std.testing.expectEqual(@as(u64, 5), series.items[0].total);
    try std.testing.expectEqual(@as(u64, 2), series.items[1].total);
    try std.testing.expectEqual(@as(f64, 5), series.items[1].sum);
    var total: u64 = 0;
    for (series.items[1].buckets) |n| total += n;
    try std.testing.expectEqual(@as(u64, 2), total);
}

test "telemetry cumulative metric snapshots retain recording sessions" {
    deinit();
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    const telemetry = @import("telemetry.zig");
    const consent_scope = telemetry.overrideConsentForTest(.{ .enabled = true });
    defer consent_scope.restore();
    const debug = telemetry.overrideDebugForTest(.{ .bench = true });
    defer debug.restore();
    defer deinit();

    const first: Context = .{ .session_id = "metric-session-a" };
    const second: Context = .{ .session_id = "metric-session-b" };
    count("test.session.counter", .{}, 7, .{ .kind = "first" });
    count("test.session.counter", first, 2, .{ .kind = "first" });
    count("test.session.counter", second, 11, .{ .kind = "first" });
    count("test.session.counter", first, 3, .{ .kind = "first" });
    count("test.session.counter", second, 17, .{ .kind = "second" });

    for (0..2) |snapshot| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const envelopes = try encode(&arena);
        try std.testing.expectEqual(@as(usize, 3), envelopes.len);
        const expected_counts = [_][]const []const u8{
            &.{"7"},
            &.{if (snapshot == 0) "5" else "18"},
            &.{ "11", "17" },
        };
        for (envelopes, [_]?[]const u8{ null, "metric-session-a", "metric-session-b" }, expected_counts) |envelope, expected_session, counts| {
            const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), envelope, .{});
            const resources = parsed.value.object.get("resourceMetrics").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), resources.len);
            const resource_attrs = resources[0].object.get("resource").?.object.get("attributes").?.array.items;
            var actual_session: ?[]const u8 = null;
            for (resource_attrs) |attr| {
                if (std.mem.eql(u8, attr.object.get("key").?.string, "session.id")) {
                    actual_session = attr.object.get("value").?.object.get("stringValue").?.string;
                }
            }
            if (expected_session) |session| {
                try std.testing.expectEqualStrings(session, actual_session orelse return error.MissingSessionAttribute);
            } else {
                try std.testing.expect(actual_session == null);
            }
            const scopes = resources[0].object.get("scopeMetrics").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), scopes.len);
            const metrics = scopes[0].object.get("metrics").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), metrics.len);
            try std.testing.expectEqualStrings("test.session.counter", metrics[0].object.get("name").?.string);
            const sum = metrics[0].object.get("sum").?;
            try std.testing.expectEqual(@as(i64, 2), sum.object.get("aggregationTemporality").?.integer);
            const points = sum.object.get("dataPoints").?.array.items;
            try std.testing.expectEqual(counts.len, points.len);
            for (points, counts, 0..) |point, total, index| {
                try std.testing.expectEqualStrings(total, point.object.get("asInt").?.string);
                const attrs = point.object.get("attributes").?.array.items;
                try std.testing.expectEqual(@as(usize, 1), attrs.len);
                try std.testing.expectEqualStrings("kind", attrs[0].object.get("key").?.string);
                try std.testing.expectEqualStrings(if (index == 0) "first" else "second", attrs[0].object.get("value").?.object.get("stringValue").?.string);
            }
        }
        if (snapshot == 0) {
            count("test.session.counter", first, 13, .{ .kind = "first" });
        }
    }
}

test "telemetry concurrent metric writers keep explicit sessions distinct" {
    deinit();
    defer deinit();
    const telemetry = @import("telemetry.zig");
    const consent_scope = telemetry.overrideConsentForTest(.{ .enabled = true });
    defer consent_scope.restore();
    const debug = telemetry.overrideDebugForTest(.{ .bench = true });
    defer debug.restore();
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    const Writer = struct {
        fn run(ctx: Context, delta: u64) void {
            for (0..64) |_| count("test.concurrent.counter", ctx, delta, .{});
        }
    };
    const first: Context = .{ .session_id = "metric-concurrent-a" };
    const second: Context = .{ .session_id = "metric-concurrent-b" };
    const thread = try io_mod.spawnThread(.{}, Writer.run, .{ first, @as(u64, 1) });
    Writer.run(second, 3);
    thread.join();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const envelopes = try encode(&arena);
    try std.testing.expectEqual(@as(usize, 2), envelopes.len);
    for (envelopes) |envelope| {
        const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), envelope, .{});
        const entry = parsed.value.object.get("resourceMetrics").?.array.items[0];
        const attrs = entry.object.get("resource").?.object.get("attributes").?.array.items;
        var session: ?[]const u8 = null;
        for (attrs) |attr| {
            if (std.mem.eql(u8, attr.object.get("key").?.string, "session.id"))
                session = attr.object.get("value").?.object.get("stringValue").?.string;
        }
        const expected = if (std.mem.eql(u8, session orelse return error.MissingSessionAttribute, first.session_id.?)) "64" else blk: {
            try std.testing.expectEqualStrings(second.session_id.?, session.?);
            break :blk "192";
        };
        const metric = entry.object.get("scopeMetrics").?.array.items[0].object.get("metrics").?.array.items[0];
        const points = metric.object.get("sum").?.object.get("dataPoints").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), points.len);
        try std.testing.expectEqualStrings(expected, points[0].object.get("asInt").?.string);
    }
}

test "telemetry metrics recorded while upload is disabled stay absent after consent is enabled" {
    deinit();
    defer deinit();
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    const telemetry = @import("telemetry.zig");
    const consent_scope = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer consent_scope.restore();
    const debug = telemetry.overrideDebugForTest(.{ .bench = true });
    defer debug.restore();
    count("test.disabled.counter", .{ .session_id = "disabled-session" }, 7, .{});
    observe("test.disabled.histogram", .{ .session_id = "disabled-session" }, 11, "s", .{});
    const Capture = struct {
        var envelopes: usize = 0;
        var failure: ?anyerror = null;

        fn enqueue(signal: Signal, body: []const u8) void {
            envelopes += 1;
            inspect(signal, body) catch |err| {
                failure = err;
            };
        }

        fn inspect(signal: Signal, body: []const u8) !void {
            try std.testing.expectEqual(Signal.metrics, signal);
            try std.testing.expect(std.mem.find(u8, body, "disabled-session") == null);
            try std.testing.expect(std.mem.find(u8, body, "test.disabled.") == null);
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
            defer parsed.deinit();
            const entry = parsed.value.object.get("resourceMetrics").?.array.items[0];
            const metrics = entry.object.get("scopeMetrics").?.array.items[0].object.get("metrics").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), metrics.len);
            try std.testing.expectEqualStrings("test.enabled.counter", metrics[0].object.get("name").?.string);
            const points = metrics[0].object.get("sum").?.object.get("dataPoints").?.array.items;
            try std.testing.expectEqualStrings("3", points[0].object.get("asInt").?.string);
        }
    };
    Capture.envelopes = 0;
    Capture.failure = null;
    consent.configure(.{ .enabled = true });
    count("test.enabled.counter", .{ .session_id = "enabled-session" }, 3, .{});
    flushWith(Capture.enqueue);
    if (Capture.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 1), Capture.envelopes);
}

test "telemetry metrics caps retained series and evicts flushed stale sessions first" {
    deinit();
    defer deinit();
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    const telemetry = @import("telemetry.zig");
    const consent_scope = telemetry.overrideConsentForTest(.{ .enabled = true });
    defer consent_scope.restore();
    const debug = telemetry.overrideDebugForTest(.{ .bench = true });
    defer debug.restore();

    // Seed stale sessions and flush them so they become preferred eviction targets.
    for (0..64) |index| {
        var buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "stale-{d}", .{index});
        count("test.evict.counter", .{ .session_id = id }, 1, .{ .kind = "stale" });
    }
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        _ = try encode(&arena);
    }
    // Add active unflushed sessions past max_series.
    for (0..max_series) |index| {
        var buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "active-{d}", .{index});
        count("test.evict.counter", .{ .session_id = id }, 1, .{ .kind = "active" });
    }
    try std.testing.expectEqual(max_series, series.items.len);
    for (series.items) |item| {
        try std.testing.expect(std.mem.startsWith(u8, item.session.?, "active-"));
    }
}
