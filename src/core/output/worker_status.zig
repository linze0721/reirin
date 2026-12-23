const std = @import("std");
const activity_runtime = @import("activity_runtime.zig");
const types = @import("../shared/types.zig");
const test_env = @import("../shared/test_env.zig");
const i18n = @import("../i18n/i18n.zig");

const recovered_status_visible_ms: i64 = 1_500;

const RouteRecoveryStatus = struct {
    locale: i18n.Locale = .en,
    status: types.RouteRecoveryStatus,
    label: [types.RouteRecoveryStatus.label_max_bytes + 128]u8 = undefined,
    label_len: usize = 0,
    expires_at_ms: i64 = 0,

    fn init(status: types.RouteRecoveryStatus, now_ms: i64, locale: i18n.Locale) RouteRecoveryStatus {
        var result = RouteRecoveryStatus{
            .status = status,
            .locale = locale,
            .expires_at_ms = if (status.isRecovered())
                now_ms + recovered_status_visible_ms
            else
                0,
        };
        const label = format_status_label(&result.label, status, locale);
        store_label(result.label[0..], &result.label_len, label);
        return result;
    }

    fn refresh_retry_label(
        self: *RouteRecoveryStatus,
        now: std.Io.Clock.Timestamp,
    ) bool {
        if (self.status.kind != .auto_retry or self.status.retry_deadline == null) {
            return false;
        }

        var next_buffer: [types.RouteRecoveryStatus.label_max_bytes + 128]u8 = undefined;
        const next_label = format_retry_label(&next_buffer, self.status, now, self.locale);
        if (std.mem.eql(u8, self.label[0..self.label_len], next_label)) return false;
        store_label(self.label[0..], &self.label_len, next_label);
        return true;
    }

    fn projection(self: *const RouteRecoveryStatus) activity_runtime.ActivityProjection {
        return .{ .turn_thinking = .{
            .label = self.label[0..self.label_len],
            .tone = switch (self.status.tone()) {
                .warning => .warning,
                .success => .success,
                .danger => .danger,
            },
        } };
    }

    fn is_expired(self: RouteRecoveryStatus, now_ms: i64) bool {
        return self.expires_at_ms != 0 and now_ms >= self.expires_at_ms;
    }
};

const ApiStatus = struct {
    label: [512]u8 = undefined,
    label_len: usize = 0,
    tone: activity_runtime.ActivityProjection.Tone = .danger,

    fn init(label: []const u8, tone: activity_runtime.ActivityProjection.Tone) ApiStatus {
        var result = ApiStatus{ .tone = tone };
        store_label(result.label[0..], &result.label_len, label);
        return result;
    }

    fn projection(self: *const ApiStatus) activity_runtime.ActivityProjection {
        return .{ .turn_thinking = .{
            .label = self.label[0..self.label_len],
            .tone = self.tone,
        } };
    }
};

pub const State = union(enum) {
    none,
    route_recovery: RouteRecoveryStatus,
    api: ApiStatus,

    pub fn projection(self: *const State) ?activity_runtime.ActivityProjection {
        return switch (self.*) {
            .none => null,
            .route_recovery => |*status| status.projection(),
            .api => |*status| status.projection(),
        };
    }

    pub fn set_route_recovery(
        self: *State,
        status: types.RouteRecoveryStatus,
        now_ms: i64,
        locale: i18n.Locale,
    ) void {
        self.* = .{ .route_recovery = RouteRecoveryStatus.init(status, now_ms, locale) };
    }

    /// Refreshes human recovery text without restarting expiry or retry deadlines.
    pub fn set_locale(self: *State, locale: i18n.Locale, now: std.Io.Clock.Timestamp) void {
        switch (self.*) {
            .route_recovery => |*status| {
                if (status.locale == locale) return;
                status.locale = locale;
                const label = format_retry_label(&status.label, status.status, now, locale);
                store_label(&status.label, &status.label_len, label);
            },
            .none, .api => {},
        }
    }

    pub fn set_api(
        self: *State,
        label: []const u8,
        tone: activity_runtime.ActivityProjection.Tone,
    ) void {
        self.* = .{ .api = ApiStatus.init(label, tone) };
    }

    pub fn clear_route_recovery(self: *State) bool {
        return switch (self.*) {
            .route_recovery => blk: {
                self.* = .none;
                break :blk true;
            },
            .none, .api => false,
        };
    }

    pub fn clear_recovered_route(self: *State) bool {
        return switch (self.*) {
            .route_recovery => |status| if (status.status.isRecovered()) blk: {
                self.* = .none;
                break :blk true;
            } else false,
            .none, .api => false,
        };
    }

    pub fn clear(self: *State) bool {
        return switch (self.*) {
            .none => false,
            .route_recovery, .api => blk: {
                self.* = .none;
                break :blk true;
            },
        };
    }

    pub fn reset(self: *State) void {
        self.* = .none;
    }

    pub fn expire_transient(self: *State, now_ms: i64) bool {
        return switch (self.*) {
            .route_recovery => |status| if (status.is_expired(now_ms)) blk: {
                self.* = .none;
                break :blk true;
            } else false,
            .none, .api => false,
        };
    }

    pub fn refresh_route_recovery(
        self: *State,
        now: std.Io.Clock.Timestamp,
    ) bool {
        return switch (self.*) {
            .route_recovery => |*status| status.refresh_retry_label(now),
            .none, .api => false,
        };
    }

    /// Milliseconds until `expire_transient` or `refresh_route_recovery`
    /// next changes state; null when nothing is scheduled. `now_ms` is the
    /// clock `expire_transient` uses, `now` the retry-deadline awake clock.
    pub fn next_change_delay_ms(
        self: *const State,
        now_ms: i64,
        now: std.Io.Clock.Timestamp,
    ) ?i64 {
        const status = switch (self.*) {
            .route_recovery => |*status| status,
            .none, .api => return null,
        };
        var delay: ?i64 = if (status.expires_at_ms != 0)
            @max(status.expires_at_ms - now_ms, 0)
        else
            null;
        if (status.status.kind == .auto_retry) {
            if (status.status.retry_deadline) |deadline| {
                if (std.Io.Clock.Timestamp.compare(now, .lt, deadline)) {
                    // The label shows ceil(remaining / 1s); it changes when
                    // remaining drops to the next lower whole second.
                    const remaining_ns = now.raw.durationTo(deadline.raw).toNanoseconds();
                    const until_change_ns = remaining_ns - @divFloor(remaining_ns - 1, std.time.ns_per_s) * std.time.ns_per_s;
                    const retry_delay: i64 = @intCast(std.math.divCeil(i96, until_change_ns, std.time.ns_per_ms) catch unreachable);
                    delay = if (delay) |current| @min(current, retry_delay) else retry_delay;
                }
            }
        }
        return delay;
    }
};

/// The footer label main shows, with its action hint (`esc to pause`, …).
/// `buf` holds at least `label_max_bytes + 128` bytes.
pub fn format_status_label(
    buf: []u8,
    status: types.RouteRecoveryStatus,
    locale: i18n.Locale,
) []const u8 {
    if (status.isRecovered()) return format_recovered_label(buf, status, locale);
    const hint: ?[]const u8 = if (status.action == .waiting_for_connectivity)
        i18n.output.text(locale, .activity_recovery_pause_hint)
    else if (status.action == .paused)
        switch (status.required_action) {
            .continue_later => i18n.output.text(locale, .activity_recovery_continue_hint),
            .inspect_uncertain_tool => i18n.output.text(locale, .activity_recovery_reopen_hint),
            .change_request => i18n.output.text(locale, .activity_recovery_change_hint),
            .surface_stall => i18n.output.text(locale, .activity_recovery_stall_hint),
            .none => null,
        }
    else
        null;
    const suffix = hint orelse return status.displayLabel(buf, locale);
    var base_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}  {s}", .{ status.displayLabel(&base_buf, locale), suffix }) catch status.displayLabel(buf, locale);
}

fn format_retry_label(
    buf: []u8,
    status: types.RouteRecoveryStatus,
    now: std.Io.Clock.Timestamp,
    locale: i18n.Locale,
) []const u8 {
    var projected = status;
    const deadline = status.retry_deadline orelse return format_status_label(buf, status, locale);
    std.debug.assert(now.clock == .awake);
    std.debug.assert(deadline.clock == .awake);
    if (std.Io.Clock.Timestamp.compare(now, .lt, deadline)) {
        const remaining_ns = now.raw.durationTo(deadline.raw).toNanoseconds();
        const remaining_seconds = @divTrunc(remaining_ns - 1, std.time.ns_per_s) + 1;
        projected.delay_seconds = std.math.cast(u64, remaining_seconds) orelse
            std.math.maxInt(u64);
    } else {
        projected.delay_seconds = 0;
    }
    return format_status_label(buf, projected, locale);
}

fn format_recovered_label(buf: []u8, status: types.RouteRecoveryStatus, locale: i18n.Locale) []const u8 {
    return switch (status.kind) {
        .auto_recovered => if (status.succeeded_attempt > 0)
            i18n.output.bufPrint(buf, locale, .activity_recovery_short_attempt, .{status.succeeded_attempt}) catch i18n.output.text(locale, .activity_recovery_recovered)
        else
            i18n.output.text(locale, .activity_recovery_recovered),
        .manual_recovered_without_fast => i18n.output.text(locale, .activity_recovery_recovered_fast),
        else => status.displayLabel(buf, locale),
    };
}

fn store_label(buffer: []u8, len: *usize, label: []const u8) void {
    if (label.ptr != buffer.ptr) {
        const copied_len = @min(label.len, buffer.len);
        @memcpy(buffer[0..copied_len], label[0..copied_len]);
        len.* = copied_len;
        return;
    }
    len.* = label.len;
}

fn expectThinkingLabel(state: *const State, expected: []const u8) !void {
    switch (state.projection().?) {
        .turn_thinking => |projection| try std.testing.expectEqualStrings(expected, projection.label),
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "worker status projects route recovery and expires recovered state" {
    var state: State = .none;
    state.set_route_recovery(.{
        .kind = .auto_retry,
        .failed_attempt = 1,
        .attempt_limit = 3,
    }, 1_000, .en);

    try expectThinkingLabel(&state, "⚠ Provider unavailable  retrying request");
    try std.testing.expectEqual(activity_runtime.ActivityProjection.Tone.warning, state.projection().?.turn_thinking.tone);

    state.set_route_recovery(.{
        .kind = .auto_recovered,
        .succeeded_attempt = 3,
        .attempt_limit = 3,
    }, 1_000, .en);
    try std.testing.expect(!state.expire_transient(2_499));
    try std.testing.expect(state.expire_transient(2_500));
    try std.testing.expect(state.projection() == null);
}

test "worker status refreshes retry countdown from awake deadline" {
    var state: State = .none;
    state.set_route_recovery(.{
        .kind = .auto_retry,
        .failed_attempt = 1,
        .attempt_limit = 3,
        .delay_seconds = 4,
        .retry_deadline = test_env.awakeTimestamp(4_000),
    }, 0, .en);

    try std.testing.expect(!state.refresh_route_recovery(test_env.awakeTimestamp(0)));
    const steps = [_]struct { at_ms: i64, label: []const u8 }{
        .{ .at_ms = 1_000, .label = "⚠ Provider unavailable  retrying request in 3s" },
        .{ .at_ms = 2_001, .label = "⚠ Provider unavailable  retrying request in 2s" },
        .{ .at_ms = 3_750, .label = "⚠ Provider unavailable  retrying request in 1s" },
        .{ .at_ms = 4_000, .label = "⚠ Provider unavailable  retrying request" },
    };
    for (steps) |step| {
        try std.testing.expect(state.refresh_route_recovery(test_env.awakeTimestamp(step.at_ms)));
        try expectThinkingLabel(&state, step.label);
    }
    try std.testing.expect(!state.refresh_route_recovery(test_env.awakeTimestamp(4_250)));

    // Without a deadline there is nothing to refresh.
    state.set_route_recovery(.{
        .kind = .auto_retry,
        .failed_attempt = 2,
        .attempt_limit = 3,
    }, 0, .en);
    try std.testing.expect(!state.refresh_route_recovery(test_env.awakeTimestamp(5_000)));
}

test "worker status reports the next countdown or expiry change" {
    var state: State = .none;
    try std.testing.expectEqual(@as(?i64, null), state.next_change_delay_ms(0, test_env.awakeTimestamp(0)));

    state.set_route_recovery(.{
        .kind = .auto_retry,
        .failed_attempt = 1,
        .attempt_limit = 3,
        .delay_seconds = 4,
        .retry_deadline = test_env.awakeTimestamp(4_000),
    }, 0, .en);
    // The label shows ceil(remaining); it next changes when a whole second
    // boundary passes, and last when the deadline itself passes.
    try std.testing.expectEqual(@as(?i64, 1_000), state.next_change_delay_ms(0, test_env.awakeTimestamp(0)));
    try std.testing.expectEqual(@as(?i64, 750), state.next_change_delay_ms(0, test_env.awakeTimestamp(1_250)));
    try std.testing.expectEqual(@as(?i64, 1), state.next_change_delay_ms(0, test_env.awakeTimestamp(3_999)));
    try std.testing.expectEqual(@as(?i64, null), state.next_change_delay_ms(0, test_env.awakeTimestamp(4_000)));

    state.set_route_recovery(.{
        .kind = .auto_recovered,
        .succeeded_attempt = 2,
        .attempt_limit = 3,
    }, 1_000, .en);
    try std.testing.expectEqual(@as(?i64, 1_200), state.next_change_delay_ms(1_300, test_env.awakeTimestamp(0)));
    try std.testing.expectEqual(@as(?i64, 0), state.next_change_delay_ms(9_000, test_env.awakeTimestamp(0)));
}

test "i18n worker status live locale preserves recovery expiry and retry deadline" {
    var state: State = .none;
    state.set_locale(.ja, test_env.awakeTimestamp(0));
    try std.testing.expect(state.projection() == null);
    state.set_route_recovery(.{
        .kind = .auto_retry,
        .failed_attempt = 1,
        .attempt_limit = 3,
        .delay_seconds = 4,
        .retry_deadline = test_env.awakeTimestamp(4_000),
    }, 0, .en);
    state.set_locale(.zh, test_env.awakeTimestamp(2_001));
    var expected_buffer: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    const projected: types.RouteRecoveryStatus = .{ .kind = .auto_retry, .failed_attempt = 1, .attempt_limit = 3, .delay_seconds = 2 };
    try std.testing.expectEqualStrings(projected.displayLabel(&expected_buffer, .zh), state.projection().?.turn_thinking.label);
    try std.testing.expectEqual(@as(?i64, 999), state.next_change_delay_ms(2_001, test_env.awakeTimestamp(2_001)));
    try std.testing.expect(state.refresh_route_recovery(test_env.awakeTimestamp(4_000)));
    try std.testing.expectEqualStrings((types.RouteRecoveryStatus{ .kind = .auto_retry }).displayLabel(&expected_buffer, .zh), state.projection().?.turn_thinking.label);

    state.set_route_recovery(.{ .kind = .auto_recovered, .succeeded_attempt = 2 }, 1_000, .en);
    state.set_locale(.ja, test_env.awakeTimestamp(1_500));
    try std.testing.expect(std.mem.find(u8, state.projection().?.turn_thinking.label, i18n.output.text(.ja, .activity_recovery_recovered)) != null);
    try std.testing.expect(!state.expire_transient(2_499));
    try std.testing.expect(state.expire_transient(2_500));

    state.set_api("raw provider diagnostic", .danger);
    state.set_locale(.zh, test_env.awakeTimestamp(3_000));
    try std.testing.expectEqualStrings("raw provider diagnostic", state.projection().?.turn_thinking.label);
}
