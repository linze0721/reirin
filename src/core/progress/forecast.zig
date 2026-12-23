//! Paired cache accounting retained in persisted usage snapshots.
const std = @import("std");
const types = @import("../shared/types.zig");

pub const CacheRate = struct { turn_bp: ?u16 = null, session_bp: ?u16 = null };

/// Paired request coverage, deliberately separate from billed token aggregates.
pub const CacheCoverage = struct {
    requests: u64 = 0,
    input_tokens: u64 = 0,
    read_tokens: u64 = 0,

    pub fn observe(self: *CacheCoverage, usage: types.Usage) void {
        if (usage.cache_read_tokens == null and usage.cache_write_tokens == null) return;
        const input = usage.input_tokens orelse return;
        const read = usage.cache_read_tokens orelse 0;
        if (read > input) return;
        self.requests +|= 1;
        self.input_tokens +|= input;
        self.read_tokens +|= read;
    }
    pub fn merge(self: *CacheCoverage, other: CacheCoverage) void {
        self.requests +|= other.requests;
        self.input_tokens +|= other.input_tokens;
        self.read_tokens +|= other.read_tokens;
    }
    pub fn rate(self: CacheCoverage) ?u16 {
        if (self.requests == 0) return null;
        if (self.input_tokens == 0) return 0;
        return @intCast((@as(u128, self.read_tokens) * 10000 + self.input_tokens / 2) / self.input_tokens);
    }
};

test "forecast cache coverage excludes unreported requests and creation is not a hit" {
    var coverage: CacheCoverage = .{};
    try std.testing.expectEqual(@as(?u16, null), coverage.rate());
    coverage.observe(.{ .input_tokens = 9000 });
    coverage.observe(.{ .input_tokens = 100, .cache_read_tokens = 80 });
    coverage.observe(.{ .input_tokens = 100, .cache_write_tokens = 100 });
    coverage.observe(.{ .cache_read_tokens = 50 });
    // A read larger than the whole input is an inconsistent report, not coverage.
    coverage.observe(.{ .input_tokens = 10, .cache_read_tokens = 50 });
    try std.testing.expectEqual(@as(?u16, 4000), coverage.rate());
    try std.testing.expectEqual(@as(u64, 2), coverage.requests);
    try std.testing.expectEqual(@as(u64, 200), coverage.input_tokens);
    // Normalized provider usage: input already includes cache reads and writes.
    coverage.observe(.{ .input_tokens = 130, .cache_read_tokens = 100, .cache_write_tokens = 20 });
    try std.testing.expectEqual(@as(u64, 3), coverage.requests);
    try std.testing.expectEqual(@as(u64, 180), coverage.read_tokens);
    var reported_zero: CacheCoverage = .{};
    reported_zero.observe(.{ .input_tokens = 10, .cache_read_tokens = 0 });
    try std.testing.expectEqual(@as(?u16, 0), reported_zero.rate());
}
