const std = @import("std");
const otlp = @import("otlp.zig");
const context = @import("context.zig");
const consent = @import("consent.zig");
const span = @import("span.zig");
const sink = @import("sink_local.zig");
const Level = otlp.Level;
pub fn accepts(level: Level, _: []const u8) bool {
    const minimum: Level = switch (sink.minimumLogLevel()) {
        .debug => .debug,
        .info => .info,
        .warn => .warn,
        .err => .err,
    };
    return @intFromEnum(level) >= @intFromEnum(minimum);
}
pub fn log(level: Level, scope: []const u8, ctx: context.Context, comptime fmt: []const u8, args: anytype) void {
    if (!consent.recordingEnabled()) return;
    if (!accepts(level, scope)) return;
    emit(level, scope, null, ctx, fmt, args);
}
pub fn event(level: Level, scope: []const u8, event_name: []const u8, ctx: context.Context, comptime fmt: []const u8, args: anytype) void {
    if (!consent.recordingEnabled()) return;
    if (!accepts(level, scope)) return;
    emit(level, scope, event_name, ctx, fmt, args);
}
fn emit(level: Level, scope: []const u8, event_name: ?[]const u8, ctx: context.Context, comptime fmt: []const u8, args: anytype) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const body = terminalSafe(allocator, std.fmt.allocPrint(allocator, fmt, args) catch return) catch return;
    var attrs: span.Attributes = .{};
    defer attrs.deinit();
    attrs.product(ctx);
    if (event_name) |name| attrs.add("event.name", name);
    const record: otlp.LogRecord = .{
        .time_unix_nano = span.now(),
        .level = level,
        .scope = scope,
        .event_name = event_name,
        .body = body,
        .trace_id = ctx.trace_id,
        .span_id = ctx.span_id,
        .attributes = attrs.slice(),
    };
    sink.writeLog(ctx, record);
}
/// Bodies carry untrusted names (MCP servers, paths); keep every record one
/// printable-ASCII line by writing other bytes as `\xNN`.
fn terminalSafe(allocator: std.mem.Allocator, raw: []u8) ![]u8 {
    var escaped: usize = 0;
    for (raw) |byte| escaped += @intFromBool(byte < 0x20 or byte > 0x7e);
    if (escaped == 0) return raw;
    const out = try allocator.alloc(u8, raw.len + escaped * 3);
    var index: usize = 0;
    for (raw) |byte| {
        if (byte >= 0x20 and byte <= 0x7e) {
            out[index] = byte;
            index += 1;
        } else {
            _ = std.fmt.bufPrint(out[index..][0..4], "\\x{x:0>2}", .{byte}) catch unreachable;
            index += 4;
        }
    }
    return out;
}
test "telemetry log threshold defaults to info and follows debug options" {
    const telemetry = @import("telemetry.zig");
    const defaults = telemetry.overrideDebugForTest(.{});
    defer defaults.restore();
    try std.testing.expect(!telemetry.accepts(.debug, "core"));
    try std.testing.expect(telemetry.accepts(.info, "core"));
    {
        const debug = telemetry.overrideDebugForTest(.{ .log_level = .debug });
        defer debug.restore();
        try std.testing.expect(telemetry.accepts(.debug, "core"));
    }
    try std.testing.expect(!telemetry.accepts(.debug, "core"));
    const errors_only = telemetry.overrideDebugForTest(.{ .log_level = .err });
    defer errors_only.restore();
    try std.testing.expect(!telemetry.accepts(.warn, "core"));
    try std.testing.expect(telemetry.accepts(.err, "core"));
    try std.testing.expect(telemetry.accepts(.fatal, "core"));
}
test "telemetry log bodies encode bytes outside printable ASCII" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const raw = try arena.allocator().dupe(u8, "server=bad\n\x1b]0;owned\x07 \xc3\xa9");
    try std.testing.expectEqualStrings("server=bad\\x0a\\x1b]0;owned\\x07 \\xc3\\xa9", try terminalSafe(arena.allocator(), raw));
    const plain = try arena.allocator().dupe(u8, "plain body");
    try std.testing.expectEqual(plain.ptr, (try terminalSafe(arena.allocator(), plain)).ptr);
}
