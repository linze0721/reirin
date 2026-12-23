//! Zig 0.16 moved std.crypto.random to std.Io.random; IDs use that same
//! cryptographically secure OS-backed source through the process Io instance.
const std = @import("std");
const builtin = @import("builtin");
const otlp = @import("otlp.zig");
const io_mod = @import("../shared/io.zig");
pub const TraceId = otlp.TraceId;
pub const SpanId = otlp.SpanId;
pub const Context = struct {
    trace_id: TraceId = @splat(0),
    span_id: SpanId = @splat(0),
    turn_id: u64 = 0,
    step_id: u64 = 0,
    subagent_id: u64 = 0,
    /// Borrowed session identity. Its owner must outlive all derived contexts,
    /// spans and asynchronous work. Null means process-scoped telemetry.
    session_id: ?[]const u8 = null,
};
var next_turn_id: std.atomic.Value(u64) = .init(1);
var next_step_id: std.atomic.Value(u64) = .init(1);
var next_subagent_id: std.atomic.Value(u64) = .init(1);
pub fn nextTurnId() u64 {
    if (comptime builtin.os.tag == .wasi) return 1;
    return next_turn_id.fetchAdd(1, .seq_cst);
}
pub fn nextStepId() u64 {
    if (comptime builtin.os.tag == .wasi) return 1;
    return next_step_id.fetchAdd(1, .seq_cst);
}
pub fn nextSubagentId() u64 {
    if (comptime builtin.os.tag == .wasi) return 1;
    return next_subagent_id.fetchAdd(1, .seq_cst);
}
pub fn randomId(comptime N: usize) [N]u8 {
    var bytes: [N]u8 = undefined;
    // Zig 0.16 moved std.crypto.random to the Io CSPRNG.
    io_mod.getIo().random(&bytes);
    if (std.mem.allEqual(u8, &bytes, 0)) bytes[N - 1] = 1;
    return bytes;
}
pub fn rootContext(turn_id: u64) Context {
    return .{ .trace_id = randomId(16), .turn_id = turn_id };
}
pub fn traceparent(ctx: Context, buf: *[55]u8) ?[]const u8 {
    if (std.mem.allEqual(u8, &ctx.trace_id, 0) or std.mem.allEqual(u8, &ctx.span_id, 0)) return null;
    const trace = otlp.hexId(16, ctx.trace_id);
    const span = otlp.hexId(8, ctx.span_id);
    @memcpy(buf[0..3], "00-");
    @memcpy(buf[3..35], &trace);
    buf[35] = '-';
    @memcpy(buf[36..52], &span);
    @memcpy(buf[52..55], "-01");
    return buf;
}
pub fn parseTraceparent(text: []const u8) ?Context {
    const parsed = otlp.parseTraceparent(text) orelse return null;
    return .{ .trace_id = parsed.trace_id, .span_id = parsed.span_id };
}
test "telemetry traceparent roundtrip and invalid ids" {
    const ctx: Context = .{ .trace_id = @splat(0x12), .span_id = @splat(0x34), .turn_id = 42 };
    var buf: [55]u8 = undefined;
    const value = traceparent(ctx, &buf).?;
    const parsed = parseTraceparent(value).?;
    try std.testing.expectEqualSlices(u8, &ctx.trace_id, &parsed.trace_id);
    try std.testing.expectEqualSlices(u8, &ctx.span_id, &parsed.span_id);
    try std.testing.expectEqual(@as(?[]const u8, null), traceparent(.{}, &buf));
    try std.testing.expect(parseTraceparent("00-00000000000000000000000000000000-0000000000000001-01") == null);
    try std.testing.expect(parseTraceparent("ff-12345678901234567890123456789012-1234567890123456-01") == null);
}
