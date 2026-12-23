//! Borrowed telemetry records and std-only OTLP/HTTP JSON encoding.
//! Consent, secret masking, aggregation, and record lifetime belong to callers.
//! Text fields are UTF-8. Callers provide histogram bounds/counts that already
//! satisfy OTLP's ordering, bucket-length, and population-count invariants.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const EncodeError = Allocator.Error || Writer.Error;

pub const TraceId = [16]u8;
pub const SpanId = [8]u8;

const ParsedTraceparent = struct {
    trace_id: TraceId,
    span_id: SpanId,
};

pub const Value = union(enum) {
    string: []const u8,
    int: i64,
    double: f64,
    bool: bool,
};

pub const Attribute = struct {
    key: []const u8,
    value: Value,
};

pub const Kind = enum { internal, client, server };
pub const Level = enum { debug, info, warn, err, fatal };

pub const Event = struct {
    name: []const u8,
    time_unix_nano: u64,
    attributes: []const Attribute = &.{},
};

pub const SpanRecord = struct {
    name: []const u8,
    trace_id: TraceId,
    span_id: SpanId,
    parent_span_id: ?SpanId = null,
    kind: Kind = .internal,
    start_time_unix_nano: u64,
    end_time_unix_nano: u64,
    attributes: []const Attribute = &.{},
    events: []const Event = &.{},
    status: enum { ok, @"error" } = .ok,
};

pub const LogRecord = struct {
    time_unix_nano: u64,
    level: Level,
    scope: []const u8,
    event_name: ?[]const u8 = null,
    body: []const u8,
    trace_id: TraceId = @splat(0),
    span_id: SpanId = @splat(0),
    attributes: []const Attribute = &.{},
};

const Histogram = struct {
    count: u64,
    sum: f64,
    bounds: []const f64,
    bucket_counts: []const u64,
};

pub const MetricRecord = struct {
    name: []const u8,
    unit: []const u8 = "",
    attributes: []const Attribute = &.{},
    start_time_unix_nano: u64,
    time_unix_nano: u64,
    data: union(enum) {
        counter: u64,
        histogram: Histogram,
    },
};

pub const Resource = struct {
    attributes: []const Attribute = &.{},
};

/// Encodes an OTLP identifier without allocation, retaining leading zeros.
pub fn hexId(comptime N: usize, id: [N]u8) [N * 2]u8 {
    const digits = "0123456789abcdef";
    var result: [N * 2]u8 = undefined;
    for (id, 0..) |byte, index| {
        result[index * 2] = digits[byte >> 4];
        result[index * 2 + 1] = digits[byte & 0x0f];
    }
    return result;
}

/// Parses the fixed version-00 W3C traceparent format without allocation.
/// IDs and flags must be lowercase hexadecimal; zero trace/span IDs are invalid.
pub fn parseTraceparent(text: []const u8) ?ParsedTraceparent {
    if (text.len != 55 or !std.mem.eql(u8, text[0..3], "00-") or text[35] != '-' or text[52] != '-') return null;
    for (text[3..35]) |c| if (!isLowerHex(c)) return null;
    for (text[36..52]) |c| if (!isLowerHex(c)) return null;
    for (text[53..55]) |c| if (!isLowerHex(c)) return null;
    var parsed: ParsedTraceparent = undefined;
    _ = std.fmt.hexToBytes(&parsed.trace_id, text[3..35]) catch return null;
    _ = std.fmt.hexToBytes(&parsed.span_id, text[36..52]) catch return null;
    if (std.mem.allEqual(u8, &parsed.trace_id, 0) or std.mem.allEqual(u8, &parsed.span_id, 0)) return null;
    return parsed;
}

fn isLowerHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
}

/// Returns an OTLP ExportTraceServiceRequest. The caller frees it with allocator.
pub fn encodeTraces(allocator: Allocator, resource: Resource, records: []const SpanRecord) EncodeError![]u8 {
    if (records.len == 0) return allocator.dupe(u8, "{\"resourceSpans\":[]}");
    var out: Writer.Allocating = .init(allocator);
    defer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"resourceSpans\":[{\"resource\":");
    try writeResource(writer, resource);
    try writer.writeAll(",\"scopeSpans\":[{\"scope\":{\"name\":\"reirin.telemetry\"},\"spans\":[");
    for (records, 0..) |record, index| {
        if (index != 0) try writer.writeByte(',');
        try writeSpan(writer, record);
    }
    try writer.writeAll("]}]}]}");
    return out.toOwnedSlice();
}

/// Returns an OTLP ExportLogsServiceRequest. The caller frees it with allocator.
/// Adjacent records sharing a scope are grouped without reordering the logs.
pub fn encodeLogs(allocator: Allocator, resource: Resource, records: []const LogRecord) EncodeError![]u8 {
    if (records.len == 0) return allocator.dupe(u8, "{\"resourceLogs\":[]}");
    var out: Writer.Allocating = .init(allocator);
    defer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"resourceLogs\":[{\"resource\":");
    try writeResource(writer, resource);
    try writer.writeAll(",\"scopeLogs\":[");
    var start: usize = 0;
    while (start < records.len) {
        if (start != 0) try writer.writeByte(',');
        const scope = records[start].scope;
        var end = start + 1;
        while (end < records.len and std.mem.eql(u8, records[end].scope, scope)) : (end += 1) {}
        try writer.writeAll("{\"scope\":{\"name\":");
        try std.json.Stringify.value(scope, .{}, writer);
        try writer.writeAll("},\"logRecords\":[");
        for (records[start..end], 0..) |record, index| {
            if (index != 0) try writer.writeByte(',');
            try writeLog(writer, record);
        }
        try writer.writeAll("]}");
        start = end;
    }
    try writer.writeAll("]}]}");
    return out.toOwnedSlice();
}

/// Returns an OTLP ExportMetricsServiceRequest. The caller frees it with allocator.
/// Series with the same name, unit, and data type share one cumulative metric.
/// Counters above maxInt(i64) use asDouble because OTLP has no unsigned scalar;
/// those values are rounded to f64 precision instead of emitting invalid asInt.
pub fn encodeMetrics(allocator: Allocator, resource: Resource, records: []const MetricRecord) EncodeError![]u8 {
    if (records.len == 0) return allocator.dupe(u8, "{\"resourceMetrics\":[]}");
    var groups: std.ArrayHashMapUnmanaged(MetricKey, MetricGroup, MetricKeyContext, true) = .empty;
    defer groups.deinit(allocator);
    const next = try allocator.alloc(usize, records.len);
    defer allocator.free(next);
    for (records, 0..) |record, index| {
        next[index] = records.len;
        const entry = try groups.getOrPut(allocator, .{
            .name = record.name,
            .unit = record.unit,
            .data_tag = std.meta.activeTag(record.data),
        });
        if (entry.found_existing) {
            next[entry.value_ptr.last] = index;
            entry.value_ptr.last = index;
        } else {
            entry.value_ptr.* = .{ .first = index, .last = index };
        }
    }
    var out: Writer.Allocating = .init(allocator);
    defer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"resourceMetrics\":[{\"resource\":");
    try writeResource(writer, resource);
    try writer.writeAll(",\"scopeMetrics\":[{\"scope\":{\"name\":\"reirin.telemetry\"},\"metrics\":[");
    for (groups.values(), 0..) |group, index| {
        if (index != 0) try writer.writeByte(',');
        const record = records[group.first];
        try writer.writeAll("{\"name\":");
        try std.json.Stringify.value(record.name, .{}, writer);
        try writer.writeAll(",\"unit\":");
        try std.json.Stringify.value(record.unit, .{}, writer);
        try writer.writeAll(switch (record.data) {
            .counter => ",\"sum\":{\"aggregationTemporality\":2,\"isMonotonic\":true,\"dataPoints\":[",
            .histogram => ",\"histogram\":{\"aggregationTemporality\":2,\"dataPoints\":[",
        });
        var point = group.first;
        while (point < records.len) : (point = next[point]) {
            if (point != group.first) try writer.writeByte(',');
            try writeMetricPoint(writer, records[point]);
        }
        try writer.writeAll("]}}");
    }
    try writer.writeAll("]}]}]}");
    return out.toOwnedSlice();
}

const MetricKey = struct {
    name: []const u8,
    unit: []const u8,
    data_tag: std.meta.Tag(@FieldType(MetricRecord, "data")),
};

const MetricGroup = struct { first: usize, last: usize };

const MetricKeyContext = struct {
    pub fn hash(_: @This(), key: MetricKey) u32 {
        const name_hash = std.hash.Wyhash.hash(@intFromEnum(key.data_tag), key.name);
        return @truncate(std.hash.Wyhash.hash(name_hash, key.unit));
    }

    pub fn eql(_: @This(), a: MetricKey, b: MetricKey, _: usize) bool {
        return a.data_tag == b.data_tag and std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.unit, b.unit);
    }
};

fn writeId(writer: *Writer, comptime N: usize, id: [N]u8) Writer.Error!void {
    const hex = hexId(N, id);
    try writer.writeByte('"');
    try writer.writeAll(&hex);
    try writer.writeByte('"');
}

fn writeDouble(writer: *Writer, value: f64) Writer.Error!void {
    if (std.math.isNan(value)) return writer.writeAll("\"NaN\"");
    if (std.math.isInf(value)) return writer.writeAll(if (value < 0) "\"-Infinity\"" else "\"Infinity\"");
    try std.json.Stringify.value(value, .{}, writer);
}

fn writeValue(writer: *Writer, value: Value) Writer.Error!void {
    switch (value) {
        .string => |text| {
            try writer.writeAll("{\"stringValue\":");
            try std.json.Stringify.value(text, .{}, writer);
        },
        .int => |number| try writer.print("{{\"intValue\":\"{d}\"", .{number}),
        .double => |number| {
            try writer.writeAll("{\"doubleValue\":");
            try writeDouble(writer, number);
        },
        .bool => |boolean| {
            try writer.writeAll("{\"boolValue\":");
            try std.json.Stringify.value(boolean, .{}, writer);
        },
    }
    try writer.writeByte('}');
}

fn writeAttribute(writer: *Writer, attribute: Attribute) Writer.Error!void {
    try writer.writeAll("{\"key\":");
    try std.json.Stringify.value(attribute.key, .{}, writer);
    try writer.writeAll(",\"value\":");
    try writeValue(writer, attribute.value);
    try writer.writeByte('}');
}

fn writeAttributes(writer: *Writer, attributes: []const Attribute, extra: ?Attribute) Writer.Error!void {
    try writer.writeByte('[');
    var first = true;
    for (attributes) |attribute| {
        if (extra) |injected| {
            if (std.mem.eql(u8, attribute.key, injected.key)) continue;
        }
        if (!first) try writer.writeByte(',');
        try writeAttribute(writer, attribute);
        first = false;
    }
    if (extra) |injected| {
        if (!first) try writer.writeByte(',');
        try writeAttribute(writer, injected);
    }
    try writer.writeByte(']');
}

fn writeResource(writer: *Writer, resource: Resource) Writer.Error!void {
    try writer.writeAll("{\"attributes\":");
    try writeAttributes(writer, resource.attributes, null);
    try writer.writeByte('}');
}

fn writeSpan(writer: *Writer, record: SpanRecord) Writer.Error!void {
    try writer.writeAll("{\"name\":");
    try std.json.Stringify.value(record.name, .{}, writer);
    try writer.writeAll(",\"traceId\":");
    try writeId(writer, 16, record.trace_id);
    try writer.writeAll(",\"spanId\":");
    try writeId(writer, 8, record.span_id);
    if (record.parent_span_id) |parent| {
        try writer.writeAll(",\"parentSpanId\":");
        try writeId(writer, 8, parent);
    }
    const kind: u8 = switch (record.kind) {
        .internal => 1,
        .server => 2,
        .client => 3,
    };
    try writer.print(",\"kind\":{d},\"startTimeUnixNano\":\"{d}\",\"endTimeUnixNano\":\"{d}\",\"attributes\":", .{
        kind, record.start_time_unix_nano, record.end_time_unix_nano,
    });
    try writeAttributes(writer, record.attributes, null);
    try writer.writeAll(",\"events\":[");
    for (record.events, 0..) |event, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        try std.json.Stringify.value(event.name, .{}, writer);
        try writer.print(",\"timeUnixNano\":\"{d}\",\"attributes\":", .{event.time_unix_nano});
        try writeAttributes(writer, event.attributes, null);
        try writer.writeByte('}');
    }
    try writer.writeAll("],\"status\":{\"code\":");
    try writer.writeByte(if (record.status == .ok) '1' else '2');
    try writer.writeAll("}}");
}

fn writeLog(writer: *Writer, record: LogRecord) Writer.Error!void {
    const severity: u8 = switch (record.level) {
        .debug => 5,
        .info => 9,
        .warn => 13,
        .err => 17,
        .fatal => 21,
    };
    const severity_text: []const u8 = switch (record.level) {
        .debug => "DEBUG",
        .info => "INFO",
        .warn => "WARN",
        .err => "ERROR",
        .fatal => "FATAL",
    };
    try writer.print("{{\"timeUnixNano\":\"{d}\",\"severityNumber\":{d},\"severityText\":", .{ record.time_unix_nano, severity });
    try std.json.Stringify.value(severity_text, .{}, writer);
    try writer.writeAll(",\"body\":");
    try writeValue(writer, .{ .string = record.body });
    if (!std.mem.allEqual(u8, &record.trace_id, 0)) {
        try writer.writeAll(",\"traceId\":");
        try writeId(writer, 16, record.trace_id);
        if (!std.mem.allEqual(u8, &record.span_id, 0)) {
            try writer.writeAll(",\"spanId\":");
            try writeId(writer, 8, record.span_id);
        }
    }
    try writer.writeAll(",\"attributes\":");
    try writeAttributes(writer, record.attributes, if (record.event_name) |name|
        .{ .key = "event.name", .value = .{ .string = name } }
    else
        null);
    try writer.writeByte('}');
}

fn writeMetricPoint(writer: *Writer, record: MetricRecord) Writer.Error!void {
    try writer.print("{{\"startTimeUnixNano\":\"{d}\",\"timeUnixNano\":\"{d}\",\"attributes\":", .{
        record.start_time_unix_nano, record.time_unix_nano,
    });
    try writeAttributes(writer, record.attributes, null);
    switch (record.data) {
        .counter => |count| {
            if (count <= std.math.maxInt(i64)) {
                try writer.print(",\"asInt\":\"{d}\"", .{count});
            } else {
                try writer.writeAll(",\"asDouble\":");
                try writeDouble(writer, @floatFromInt(count));
            }
        },
        .histogram => |histogram| {
            try writer.print(",\"count\":\"{d}\",\"sum\":", .{histogram.count});
            try writeDouble(writer, histogram.sum);
            try writer.writeAll(",\"explicitBounds\":[");
            for (histogram.bounds, 0..) |bound, index| {
                if (index != 0) try writer.writeByte(',');
                try writeDouble(writer, bound);
            }
            try writer.writeAll("],\"bucketCounts\":[");
            for (histogram.bucket_counts, 0..) |count, index| {
                if (index != 0) try writer.writeByte(',');
                try writer.print("\"{d}\"", .{count});
            }
            try writer.writeByte(']');
        },
    }
    try writer.writeByte('}');
}

fn testField(value: std.json.Value, key: []const u8) !std.json.Value {
    try std.testing.expect(value == .object);
    return value.object.get(key) orelse error.MissingJsonField;
}

fn testItems(value: std.json.Value) ![]const std.json.Value {
    try std.testing.expect(value == .array);
    return value.array.items;
}

fn testString(value: std.json.Value) ![]const u8 {
    try std.testing.expect(value == .string);
    return value.string;
}

fn testAttribute(attributes: std.json.Value, key: []const u8) !std.json.Value {
    for (try testItems(attributes)) |attribute| {
        if (std.mem.eql(u8, key, try testString(try testField(attribute, "key")))) {
            return testField(attribute, "value");
        }
    }
    return error.MissingJsonAttribute;
}

test "hex ids preserve leading zeros and use lowercase hexadecimal" {
    const id = hexId(8, .{ 0x00, 0x01, 0x12, 0x34, 0x56, 0xab, 0xcd, 0xef });
    try std.testing.expectEqualStrings("0001123456abcdef", &id);
    const trace_id = hexId(16, @splat(0xff));
    try std.testing.expectEqualStrings("ffffffffffffffffffffffffffffffff", &trace_id);
}

test "trace JSON preserves resource span event attributes, nanosecond precision, numeric kinds and root spans" {
    const attributes = [_]Attribute{
        .{ .key = "text", .value = .{ .string = "quoted \"text\"\\line\n雪" } },
        .{ .key = "integer", .value = .{ .int = std.math.minInt(i64) } },
        .{ .key = "double", .value = .{ .double = 1.25 } },
        .{ .key = "bool", .value = .{ .bool = true } },
    };
    const records = [_]SpanRecord{
        .{
            .name = "chat \"model\"\n",
            .trace_id = @splat(0xab),
            .span_id = @splat(0xcd),
            .parent_span_id = @as(SpanId, @splat(0xef)),
            .kind = .client,
            .start_time_unix_nano = 18_446_744_073_709_551_600,
            .end_time_unix_nano = 18_446_744_073_709_551_610,
            .attributes = &attributes,
            .events = &.{.{
                .name = "exception\n",
                .time_unix_nano = 18_446_744_073_709_551_605,
                .attributes = &.{.{ .key = "error.type", .value = .{ .string = "Timeout" } }},
            }},
            .status = .@"error",
        },
        .{ .name = "root", .trace_id = @splat(1), .span_id = @splat(2), .start_time_unix_nano = 1, .end_time_unix_nano = 2 },
        .{ .name = "server", .trace_id = @splat(1), .span_id = @splat(3), .kind = .server, .start_time_unix_nano = 2, .end_time_unix_nano = 3 },
    };
    const encoded = try encodeTraces(std.testing.allocator, .{
        .attributes = &.{.{ .key = "service.name", .value = .{ .string = "reirin" } }},
    }, &records);
    defer std.testing.allocator.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded, .{});
    defer parsed.deinit();

    const resources = try testItems(try testField(parsed.value, "resourceSpans"));
    try std.testing.expectEqual(@as(usize, 1), resources.len);
    const resource = try testField(resources[0], "resource");
    const service_name = try testAttribute(try testField(resource, "attributes"), "service.name");
    try std.testing.expectEqualStrings("reirin", try testString(try testField(service_name, "stringValue")));
    const scopes = try testItems(try testField(resources[0], "scopeSpans"));
    const spans = try testItems(try testField(scopes[0], "spans"));
    try std.testing.expectEqual(@as(usize, 3), spans.len);
    const span = spans[0];
    try std.testing.expectEqualStrings(records[0].name, try testString(try testField(span, "name")));
    try std.testing.expectEqualStrings("abababababababababababababababab", try testString(try testField(span, "traceId")));
    try std.testing.expectEqualStrings("cdcdcdcdcdcdcdcd", try testString(try testField(span, "spanId")));
    try std.testing.expectEqualStrings("efefefefefefefef", try testString(try testField(span, "parentSpanId")));
    try std.testing.expectEqual(@as(i64, 3), (try testField(span, "kind")).integer);
    try std.testing.expectEqualStrings("18446744073709551600", try testString(try testField(span, "startTimeUnixNano")));
    try std.testing.expectEqualStrings("18446744073709551610", try testString(try testField(span, "endTimeUnixNano")));
    try std.testing.expectEqual(@as(i64, 2), (try testField(try testField(span, "status"), "code")).integer);

    const attrs = try testField(span, "attributes");
    try std.testing.expectEqual(@as(usize, 4), (try testItems(attrs)).len);
    try std.testing.expectEqualStrings(attributes[0].value.string, try testString(try testField(try testAttribute(attrs, "text"), "stringValue")));
    try std.testing.expectEqualStrings("-9223372036854775808", try testString(try testField(try testAttribute(attrs, "integer"), "intValue")));
    try std.testing.expectEqual(@as(f64, 1.25), (try testField(try testAttribute(attrs, "double"), "doubleValue")).float);
    try std.testing.expect((try testField(try testAttribute(attrs, "bool"), "boolValue")).bool);
    const events = try testItems(try testField(span, "events"));
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("exception\n", try testString(try testField(events[0], "name")));
    try std.testing.expectEqualStrings("18446744073709551605", try testString(try testField(events[0], "timeUnixNano")));
    const error_type = try testAttribute(try testField(events[0], "attributes"), "error.type");
    try std.testing.expectEqualStrings("Timeout", try testString(try testField(error_type, "stringValue")));

    try std.testing.expect(spans[1].object.get("parentSpanId") == null);
    try std.testing.expectEqual(@as(i64, 1), (try testField(spans[1], "kind")).integer);
    try std.testing.expectEqual(@as(i64, 2), (try testField(spans[2], "kind")).integer);
    try std.testing.expectEqual(@as(i64, 1), (try testField(try testField(spans[1], "status"), "code")).integer);
    try std.testing.expectEqual(@as(usize, 0), (try testItems(try testField(spans[1], "events"))).len);
}

test "log JSON carries scopes severities named events and optional trace correlation" {
    const records = [_]LogRecord{
        .{ .time_unix_nano = 9_007_199_254_740_993, .level = .debug, .scope = "provider", .body = "metadata\n\"only\"", .trace_id = @splat(0x12), .span_id = @splat(0x34), .event_name = "request.started", .attributes = &.{
            .{ .key = "event.name", .value = .{ .string = "stale" } },
            .{ .key = "attempt", .value = .{ .int = 2 } },
        } },
        .{ .time_unix_nano = 2, .level = .info, .scope = "provider", .body = "ready" },
        .{ .time_unix_nano = 3, .level = .warn, .scope = "gateway", .body = "degraded" },
        .{ .time_unix_nano = 4, .level = .err, .scope = "gateway", .body = "failed" },
        .{ .time_unix_nano = 5, .level = .fatal, .scope = "provider", .body = "crashed", .trace_id = @splat(0x56) },
    };
    const encoded = try encodeLogs(std.testing.allocator, .{
        .attributes = &.{.{ .key = "service.name", .value = .{ .string = "reirin-gateway" } }},
    }, &records);
    defer std.testing.allocator.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded, .{});
    defer parsed.deinit();
    const resources = try testItems(try testField(parsed.value, "resourceLogs"));
    const resource = try testField(resources[0], "resource");
    const service = try testAttribute(try testField(resource, "attributes"), "service.name");
    try std.testing.expectEqualStrings("reirin-gateway", try testString(try testField(service, "stringValue")));
    const scopes = try testItems(try testField(resources[0], "scopeLogs"));
    try std.testing.expectEqual(@as(usize, 3), scopes.len);
    try std.testing.expectEqualStrings("provider", try testString(try testField(try testField(scopes[0], "scope"), "name")));
    try std.testing.expectEqualStrings("gateway", try testString(try testField(try testField(scopes[1], "scope"), "name")));
    const first = try testItems(try testField(scopes[0], "logRecords"));
    const second = try testItems(try testField(scopes[1], "logRecords"));
    const third = try testItems(try testField(scopes[2], "logRecords"));
    const logs = [_]std.json.Value{ first[0], first[1], second[0], second[1], third[0] };
    const severities = [_]i64{ 5, 9, 13, 17, 21 };
    const severity_text = [_][]const u8{ "DEBUG", "INFO", "WARN", "ERROR", "FATAL" };
    for (logs, records, severities, severity_text) |record, input, severity, text| {
        try std.testing.expectEqual(severity, (try testField(record, "severityNumber")).integer);
        try std.testing.expectEqualStrings(text, try testString(try testField(record, "severityText")));
        try std.testing.expectEqualStrings(input.body, try testString(try testField(try testField(record, "body"), "stringValue")));
    }
    try std.testing.expectEqualStrings("9007199254740993", try testString(try testField(logs[0], "timeUnixNano")));
    try std.testing.expectEqualStrings("12121212121212121212121212121212", try testString(try testField(logs[0], "traceId")));
    try std.testing.expectEqualStrings("3434343434343434", try testString(try testField(logs[0], "spanId")));
    try std.testing.expect(logs[1].object.get("traceId") == null);
    try std.testing.expect(logs[1].object.get("spanId") == null);
    try std.testing.expectEqualStrings("56565656565656565656565656565656", try testString(try testField(logs[4], "traceId")));
    try std.testing.expect(logs[4].object.get("spanId") == null);
    const attrs = try testField(logs[0], "attributes");
    try std.testing.expectEqual(@as(usize, 2), (try testItems(attrs)).len);
    try std.testing.expectEqualStrings("request.started", try testString(try testField(try testAttribute(attrs, "event.name"), "stringValue")));
    try std.testing.expectEqualStrings("2", try testString(try testField(try testAttribute(attrs, "attempt"), "intValue")));
}

test "metrics JSON groups counter series and carries cumulative explicit histograms" {
    const records = [_]MetricRecord{
        .{ .name = "reirin.turns", .start_time_unix_nano = 1, .time_unix_nano = 9_007_199_254_740_993, .attributes = &.{.{ .key = "outcome", .value = .{ .string = "ok" } }}, .data = .{ .counter = 9_007_199_254_740_993 } },
        .{ .name = "gen_ai.client.operation.duration", .unit = "s", .start_time_unix_nano = 1, .time_unix_nano = 10, .attributes = &.{.{ .key = "model", .value = .{ .string = "model-a" } }}, .data = .{ .histogram = .{ .count = 6, .sum = 4.5, .bounds = &.{ 0.5, 1.0 }, .bucket_counts = &.{ 2, 3, 1 } } } },
        .{ .name = "reirin.turns", .start_time_unix_nano = 2, .time_unix_nano = 10, .attributes = &.{.{ .key = "outcome", .value = .{ .string = "error" } }}, .data = .{ .counter = 3 } },
        .{ .name = "gen_ai.client.operation.duration", .unit = "s", .start_time_unix_nano = 2, .time_unix_nano = 10, .data = .{ .histogram = .{ .count = std.math.maxInt(u64), .sum = 0, .bounds = &.{}, .bucket_counts = &.{std.math.maxInt(u64)} } } },
    };
    const encoded = try encodeMetrics(std.testing.allocator, .{
        .attributes = &.{.{ .key = "service.name", .value = .{ .string = "reirin" } }},
    }, &records);
    defer std.testing.allocator.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded, .{});
    defer parsed.deinit();
    const resources = try testItems(try testField(parsed.value, "resourceMetrics"));
    const resource = try testField(resources[0], "resource");
    const service = try testAttribute(try testField(resource, "attributes"), "service.name");
    try std.testing.expectEqualStrings("reirin", try testString(try testField(service, "stringValue")));
    const scopes = try testItems(try testField(resources[0], "scopeMetrics"));
    const metrics = try testItems(try testField(scopes[0], "metrics"));
    try std.testing.expectEqual(@as(usize, 2), metrics.len);
    try std.testing.expectEqualStrings("reirin.turns", try testString(try testField(metrics[0], "name")));
    try std.testing.expectEqualStrings("", try testString(try testField(metrics[0], "unit")));
    const sum = try testField(metrics[0], "sum");
    try std.testing.expectEqual(@as(i64, 2), (try testField(sum, "aggregationTemporality")).integer);
    try std.testing.expect((try testField(sum, "isMonotonic")).bool);
    const counters = try testItems(try testField(sum, "dataPoints"));
    try std.testing.expectEqual(@as(usize, 2), counters.len);
    try std.testing.expectEqualStrings("9007199254740993", try testString(try testField(counters[0], "asInt")));
    try std.testing.expectEqualStrings("9007199254740993", try testString(try testField(counters[0], "timeUnixNano")));
    try std.testing.expectEqualStrings("1", try testString(try testField(counters[0], "startTimeUnixNano")));
    try std.testing.expectEqualStrings("3", try testString(try testField(counters[1], "asInt")));
    const outcome = try testAttribute(try testField(counters[1], "attributes"), "outcome");
    try std.testing.expectEqualStrings("error", try testString(try testField(outcome, "stringValue")));
    try std.testing.expectEqualStrings("s", try testString(try testField(metrics[1], "unit")));
    const histogram = try testField(metrics[1], "histogram");
    try std.testing.expectEqual(@as(i64, 2), (try testField(histogram, "aggregationTemporality")).integer);
    const histograms = try testItems(try testField(histogram, "dataPoints"));
    try std.testing.expectEqual(@as(usize, 2), histograms.len);
    const point = histograms[0];
    try std.testing.expectEqualStrings("6", try testString(try testField(point, "count")));
    try std.testing.expectEqual(@as(f64, 4.5), (try testField(point, "sum")).float);
    const bounds = try testItems(try testField(point, "explicitBounds"));
    try std.testing.expectEqual(@as(usize, 2), bounds.len);
    try std.testing.expectEqual(@as(f64, 0.5), bounds[0].float);
    const buckets = try testItems(try testField(point, "bucketCounts"));
    try std.testing.expectEqual(@as(usize, 3), buckets.len);
    for (buckets, [_][]const u8{ "2", "3", "1" }) |bucket, expected| {
        try std.testing.expectEqualStrings(expected, try testString(bucket));
    }
    const model = try testAttribute(try testField(point, "attributes"), "model");
    try std.testing.expectEqualStrings("model-a", try testString(try testField(model, "stringValue")));
    const unbounded = histograms[1];
    try std.testing.expectEqualStrings("18446744073709551615", try testString(try testField(unbounded, "count")));
    try std.testing.expectEqual(@as(usize, 0), (try testItems(try testField(unbounded, "explicitBounds"))).len);
    const unbounded_buckets = try testItems(try testField(unbounded, "bucketCounts"));
    try std.testing.expectEqual(@as(usize, 1), unbounded_buckets.len);
    try std.testing.expectEqualStrings("18446744073709551615", try testString(unbounded_buckets[0]));
}

test "full unsigned counters avoid invalid signed OTLP integers" {
    const encoded = try encodeMetrics(std.testing.allocator, .{}, &.{.{
        .name = "large",
        .start_time_unix_nano = 1,
        .time_unix_nano = 2,
        .data = .{ .counter = std.math.maxInt(u64) },
    }});
    defer std.testing.allocator.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded, .{});
    defer parsed.deinit();
    const resources = try testItems(try testField(parsed.value, "resourceMetrics"));
    const scopes = try testItems(try testField(resources[0], "scopeMetrics"));
    const metrics = try testItems(try testField(scopes[0], "metrics"));
    const points = try testItems(try testField(try testField(metrics[0], "sum"), "dataPoints"));
    try std.testing.expect(points[0].object.get("asInt") == null);
    const number = try testField(points[0], "asDouble");
    const actual = switch (number) {
        .float => |value| value,
        .number_string => |text| try std.fmt.parseFloat(f64, text),
        else => return error.UnexpectedJsonNumber,
    };
    try std.testing.expectEqual(@as(f64, @floatFromInt(std.math.maxInt(u64))), actual);
}

test "nonfinite attribute doubles use protobuf JSON spellings" {
    const encoded = try encodeLogs(std.testing.allocator, .{}, &.{.{
        .time_unix_nano = 1,
        .level = .info,
        .scope = "numbers",
        .body = "values",
        .attributes = &.{
            .{ .key = "nan", .value = .{ .double = std.math.nan(f64) } },
            .{ .key = "positive", .value = .{ .double = std.math.inf(f64) } },
            .{ .key = "negative", .value = .{ .double = -std.math.inf(f64) } },
        },
    }});
    defer std.testing.allocator.free(encoded);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded, .{});
    defer parsed.deinit();
    const resources = try testItems(try testField(parsed.value, "resourceLogs"));
    const scopes = try testItems(try testField(resources[0], "scopeLogs"));
    const logs = try testItems(try testField(scopes[0], "logRecords"));
    const attrs = try testField(logs[0], "attributes");
    for ([_][]const u8{ "nan", "positive", "negative" }, [_][]const u8{ "NaN", "Infinity", "-Infinity" }) |key, expected| {
        try std.testing.expectEqualStrings(expected, try testString(try testField(try testAttribute(attrs, key), "doubleValue")));
    }
}

test "empty signal batches have empty OTLP resource arrays" {
    const traces = try encodeTraces(std.testing.allocator, .{}, &.{});
    defer std.testing.allocator.free(traces);
    const logs = try encodeLogs(std.testing.allocator, .{}, &.{});
    defer std.testing.allocator.free(logs);
    const metrics = try encodeMetrics(std.testing.allocator, .{}, &.{});
    defer std.testing.allocator.free(metrics);
    for ([_][]const u8{ traces, logs, metrics }, [_][]const u8{ "resourceSpans", "resourceLogs", "resourceMetrics" }) |encoded, key| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 0), (try testItems(try testField(parsed.value, key))).len);
    }
}

test "traceparent parsing accepts version zero and rejects invalid wire forms" {
    const parsed = parseTraceparent("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01").?;
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x4b, 0xf9, 0x2f, 0x35, 0x77, 0xb3, 0x4d, 0xa6, 0xa3, 0xce, 0x92, 0x9d, 0x0e, 0x0e, 0x47, 0x36 }, &parsed.trace_id);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0xf0, 0x67, 0xaa, 0x0b, 0xa9, 0x02, 0xb7 }, &parsed.span_id);
    try std.testing.expect(parseTraceparent("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-00") != null);
    try std.testing.expect(parseTraceparent("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-ff") != null);
    for ([_][]const u8{
        "",
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-0",
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01-extra",
        "01-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
        "ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
        "00_4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
        "00-4bf92f3577b34da6a3ce929d0e0e4736_00f067aa0ba902b7-01",
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7_01",
        "00-4Bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00F067aa0ba902b7-01",
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-0F",
        "00-4bf92f3577b34da6a3ce929d0e0e473g-00f067aa0ba902b7-01",
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902bg-01",
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-0g",
        "00-00000000000000000000000000000000-00f067aa0ba902b7-01",
        "00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01",
    }) |text| {
        try std.testing.expect(parseTraceparent(text) == null);
    }
}
