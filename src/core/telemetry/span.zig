const std = @import("std");
const otlp = @import("otlp.zig");
const ctx_mod = @import("context.zig");
const consent = @import("consent.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const sink = @import("sink_local.zig");
const Kind = otlp.Kind;

/// Public API has no allocator parameter: overflow storage is explicitly page-allocated
/// and freed at end. Ordinary spans use only inline attributes and text at start.
pub const Attributes = struct {
    inline_attrs: [32]otlp.Attribute = undefined,
    len: usize = 0,
    bytes: [2048]u8 = undefined,
    used: usize = 0,
    arena: ?std.heap.ArenaAllocator = null,
    overflow: std.ArrayList(otlp.Attribute) = .empty,
    pub fn allocator(self: *Attributes) std.mem.Allocator {
        if (self.arena == null) self.arena = .init(std.heap.page_allocator);
        return self.arena.?.allocator();
    }
    pub fn text(self: *Attributes, value: []const u8) ?[]const u8 {
        if (value.len <= self.bytes.len - self.used) {
            const start = self.used;
            @memcpy(self.bytes[start..][0..value.len], value);
            self.used += value.len;
            return self.bytes[start..self.used];
        }
        return self.allocator().dupe(u8, value) catch null;
    }
    pub fn put(self: *Attributes, key: []const u8, value: otlp.Value) void {
        const attr: otlp.Attribute = .{ .key = key, .value = value };
        if (self.len < self.inline_attrs.len) {
            self.inline_attrs[self.len] = attr;
        } else {
            if (self.overflow.items.len == 0) self.overflow.appendSlice(self.allocator(), &self.inline_attrs) catch return;
            self.overflow.append(self.allocator(), attr) catch return;
        }
        self.len += 1;
    }
    pub fn add(self: *Attributes, key: []const u8, value: anytype) void {
        switch (@typeInfo(@TypeOf(value))) {
            .optional => if (value) |v| self.add(key, v),
            .bool => self.put(key, .{ .bool = value }),
            .int, .comptime_int => if (std.math.cast(i64, value)) |number|
                self.put(key, .{ .int = number })
            else
                self.put(key, .{ .double = @floatFromInt(value) }),
            .float, .comptime_float => self.put(key, .{ .double = @floatCast(value) }),
            .@"enum" => self.put(key, .{ .string = @tagName(value) }),
            .enum_literal => self.put(key, .{ .string = @tagName(value) }),
            .pointer, .array => {
                const copy = self.text(value) orelse return;
                self.put(key, .{ .string = copy });
            },
            .null => {},
            else => @compileError("telemetry attributes accept strings, numbers, bools, enums and optionals"),
        }
    }
    pub fn fields(self: *Attributes, values: anytype) void {
        inline for (std.meta.fields(@TypeOf(values))) |field| self.add(field.name, @field(values, field.name));
    }
    pub fn slice(self: *const Attributes) []const otlp.Attribute {
        return if (self.len > self.inline_attrs.len) self.overflow.items else self.inline_attrs[0..self.len];
    }
    pub fn product(self: *Attributes, ctx: ctx_mod.Context) void {
        // Attribution comes exclusively from the caller's context, never a
        // process-selected session or the thread that happens to end the span.
        if (ctx.turn_id != 0) self.add("reirin.turn_id", ctx.turn_id);
        if (ctx.step_id != 0) self.add("reirin.step_id", ctx.step_id);
        if (ctx.subagent_id != 0) self.add("reirin.subagent_id", ctx.subagent_id);
        if (ctx.session_id) |session| self.add("session.id", session);
    }
    pub fn deinit(self: *Attributes) void {
        if (self.arena) |*arena| arena.deinit();
    }
};

pub const Span = struct {
    ctx: ctx_mod.Context = .{},
    parent_span_id: ?otlp.SpanId = null,
    name: []const u8 = "",
    kind: Kind = .internal,
    start_ns: u64 = 0,
    attrs: Attributes = .{},
    events: std.ArrayList(otlp.Event) = .empty,
    content_keys: std.ArrayList([]const u8) = .empty,
    ended: bool = false,
    active: bool = false,
    failed: bool = false,
    pub fn context(self: *const Span) ctx_mod.Context {
        return self.ctx;
    }
    pub fn attr(self: *Span, comptime key: []const u8, value: anytype) void {
        if (!consent.recordingEnabled()) return;
        if (!self.active or self.ended) return;
        self.attrs.add(key, value);
    }
    pub fn content(self: *Span, comptime key: []const u8, value: []const u8) void {
        if (!consent.recordingEnabled()) return;
        if (!self.active or self.ended or !consent.contentEnabled()) return;
        const masked = text_utils.maskSecrets(self.attrs.allocator(), value) catch return;
        self.content_keys.append(self.attrs.allocator(), key) catch return;
        self.attrs.add(key, masked);
    }
    pub fn event(self: *Span, comptime name: []const u8, values: anytype) void {
        if (!consent.recordingEnabled()) return;
        if (!self.active or self.ended) return;
        const allocator = self.attrs.allocator();
        var attrs: Attributes = .{};
        defer attrs.deinit();
        attrs.fields(values);
        const copied = allocator.alloc(otlp.Attribute, attrs.slice().len) catch return;
        for (attrs.slice(), copied) |source, *target| {
            target.* = source;
            if (source.value == .string) target.value = .{ .string = allocator.dupe(u8, source.value.string) catch return };
        }
        self.events.append(allocator, .{ .name = name, .time_unix_nano = now(), .attributes = copied }) catch {};
    }
    pub fn fail(self: *Span, error_type: []const u8) void {
        if (!consent.recordingEnabled()) return;
        if (!self.active or self.ended) return;
        self.failed = true;
        self.attrs.add("error.type", error_type);
    }
    fn recordAttributes(self: *Span) ?[]const otlp.Attribute {
        const source = self.attrs.slice();
        if (self.content_keys.items.len == 0 or consent.contentEnabled()) return source;
        const filtered = self.attrs.allocator().alloc(otlp.Attribute, source.len) catch return null;
        var len: usize = 0;
        for (source) |item| {
            const is_content = for (self.content_keys.items) |key| {
                if (std.mem.eql(u8, key, item.key)) break true;
            } else false;
            if (!is_content) {
                filtered[len] = item;
                len += 1;
            }
        }
        return filtered[0..len];
    }
    pub fn end(self: *Span) void {
        if (!consent.recordingEnabled()) {
            if (!self.ended) self.attrs.deinit();
            self.ended = true;
            return;
        }
        if (!self.active or self.ended) return;
        self.ended = true;
        defer self.attrs.deinit();
        self.attrs.product(self.ctx);
        const record: otlp.SpanRecord = .{
            .name = self.name,
            .trace_id = self.ctx.trace_id,
            .span_id = self.ctx.span_id,
            .parent_span_id = self.parent_span_id,
            .kind = self.kind,
            .start_time_unix_nano = self.start_ns,
            .end_time_unix_nano = now(),
            .attributes = self.recordAttributes() orelse return,
            .events = self.events.items,
            .status = if (self.failed) .@"error" else .ok,
        };
        sink.writeSpan(self.ctx, record);
    }
};
pub fn startSpan(name: []const u8, parent: ctx_mod.Context, kind: Kind) Span {
    if (!consent.recordingEnabled()) return .{ .ctx = parent };
    var ctx = parent;
    if (std.mem.allEqual(u8, &ctx.trace_id, 0)) ctx.trace_id = ctx_mod.randomId(16);
    ctx.span_id = ctx_mod.randomId(8);
    return .{
        .ctx = ctx,
        .parent_span_id = if (std.mem.allEqual(u8, &parent.span_id, 0)) null else parent.span_id,
        .name = name,
        .kind = kind,
        .start_ns = now(),
        .active = true,
    };
}
pub fn now() u64 {
    return @intCast(@max(0, io_mod.nanoTimestamp()));
}
test "telemetry parent child context and content consent" {
    const previous = consent.uploadEnabled();
    defer consent.configure(.{ .enabled = previous });
    consent.configure(.{ .enabled = false });
    var parent = startSpan("parent", ctx_mod.rootContext(3), .internal);
    defer parent.attrs.deinit();
    var child = startSpan("child", parent.context(), .client);
    defer child.attrs.deinit();
    try std.testing.expectEqual(parent.ctx.trace_id, child.ctx.trace_id);
    try std.testing.expectEqual(parent.ctx.span_id, child.parent_span_id.?);
    try std.testing.expect(!std.mem.eql(u8, &parent.ctx.span_id, &child.ctx.span_id));
    child.content("gen_ai.input.messages", "token=secret");
    try std.testing.expectEqual(@as(usize, 0), child.attrs.slice().len);
    consent.configure(.{ .enabled = false, .content = true });
    child.content("gen_ai.input.messages", "api_key=sk-123456789012345678901234567890");
    try std.testing.expectEqual(@as(usize, 1), child.attrs.slice().len);
    try std.testing.expect(std.mem.find(u8, child.attrs.slice()[0].value.string, "[redacted]") != null);
}

test "telemetry attributes preserve typed values and overflow storage" {
    var attrs: Attributes = .{};
    defer attrs.deinit();
    attrs.add("missing", @as(?u32, null));
    attrs.add("integer", @as(?u32, 42));
    attrs.add("double", @as(f32, 1.5));
    attrs.add("enum", Kind.client);
    attrs.add("literal", .ready);
    try std.testing.expectEqual(@as(usize, 4), attrs.slice().len);
    try std.testing.expectEqual(@as(i64, 42), attrs.slice()[0].value.int);
    try std.testing.expectEqual(@as(f64, 1.5), attrs.slice()[1].value.double);
    try std.testing.expectEqualStrings("client", attrs.slice()[2].value.string);
    const large = [_]u8{'x'} ** 4096;
    attrs.add("large", &large);
    try std.testing.expectEqualStrings(&large, attrs.slice()[4].value.string);
    for (0..40) |i| attrs.add("overflow", i);
    try std.testing.expectEqual(@as(usize, 45), attrs.slice().len);
}

test "telemetry span content is dropped when consent is revoked before end" {
    consent.configure(.{ .enabled = false, .content = true });
    defer consent.configure(.{});
    var s = startSpan("revocation", .{}, .internal);
    defer s.attrs.deinit();
    s.attr("metadata", true);
    s.content("private", "sensitive text");
    try std.testing.expectEqual(@as(usize, 2), s.recordAttributes().?.len);
    consent.configure(.{ .enabled = false, .content = false });
    const attrs = s.recordAttributes().?;
    try std.testing.expectEqual(@as(usize, 1), attrs.len);
    try std.testing.expectEqualStrings("metadata", attrs[0].key);
}

test "telemetry interleaved spans inherit only their explicit parent session" {
    consent.configure(.{ .enabled = false });
    defer consent.configure(.{});
    var first = startSpan("first", .{ .session_id = "span-session-a" }, .internal);
    defer first.attrs.deinit();
    var second = startSpan("second", .{ .session_id = "span-session-b" }, .internal);
    defer second.attrs.deinit();
    var child = startSpan("child", first.context(), .internal);
    defer child.attrs.deinit();
    child.attrs.product(child.context());
    second.attrs.product(second.context());
    try std.testing.expectEqualStrings("span-session-a", child.context().session_id.?);
    try std.testing.expectEqualStrings("span-session-a", child.attrs.slice()[0].value.string);
    try std.testing.expectEqualStrings("span-session-b", second.attrs.slice()[0].value.string);
}
