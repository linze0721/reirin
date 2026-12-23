//! Runtime test policy shared by test roots and the custom runner.
//! The default Zig runner also initializes std.testing.environ, so requireSlow
//! observes REIRIN_TEST_TIER even when invoked through plain `zig test`.
const std = @import("std");
const builtin = @import("builtin");

pub const SkipReason = enum {
    platform_unsupported,
    missing_tool,
    missing_display,
    missing_fixture,
    slow_tier,
};

/// The detail is borrowed and must be a short static string. The runner clears
/// this slot before each test; thread-local storage keeps worker skips isolated.
pub threadlocal var last_skip: ?struct {
    reason: SkipReason,
    detail: []const u8,
} = null;

/// Skips unless running the full tier. This is the first statement of a slow test.
pub fn requireSlow() error{SkipZigTest}!void {
    if (isFast()) {
        last_skip = .{ .reason = .slow_tier, .detail = "requires the full test tier" };
        return error.SkipZigTest;
    }
}

/// The only sanctioned way to skip. `detail` is a short static string;
/// `slow_tier` is reserved for requireSlow().
pub fn skip(reason: SkipReason, detail: []const u8) error{SkipZigTest} {
    std.debug.assert(reason != .slow_tier);
    last_skip = .{ .reason = reason, .detail = detail };
    return error.SkipZigTest;
}

/// An absent tier defaults to full. No build options or project imports are used.
pub fn isFast() bool {
    if (!builtin.is_test) return false;
    if (builtin.os.tag == .windows) {
        const key = std.unicode.wtf8ToWtf16LeStringLiteral("REIRIN_TEST_TIER");
        const value = std.testing.environ.getWindows(key) orelse return false;
        return std.mem.eql(u16, value, std.unicode.wtf8ToWtf16LeStringLiteral("fast"));
    }
    if (comptime @hasDecl(std.process.Environ.Block, "view")) {
        const value = std.testing.environ.getPosix("REIRIN_TEST_TIER") orelse return false;
        return std.mem.eql(u8, value, "fast");
    }
    var buffer: [8192]u8 = undefined;
    var allocator: std.heap.FixedBufferAllocator = .init(&buffer);
    const value = std.testing.environ.getAlloc(allocator.allocator(), "REIRIN_TEST_TIER") catch return false;
    return std.mem.eql(u8, value, "fast");
}

test "skip preserves its reason and static detail" {
    const previous = last_skip;
    defer last_skip = previous;
    last_skip = null;
    try std.testing.expectEqual(error.SkipZigTest, skip(.missing_tool, "git is unavailable"));
    try std.testing.expectEqual(SkipReason.missing_tool, last_skip.?.reason);
    try std.testing.expectEqualStrings("git is unavailable", last_skip.?.detail);
    try std.testing.expectEqual(error.SkipZigTest, skip(.missing_display, "no desktop session"));
    try std.testing.expectEqual(SkipReason.missing_display, last_skip.?.reason);
    try std.testing.expectEqualStrings("no desktop session", last_skip.?.detail);
}

test "requireSlow defaults to full when the environment has no tier" {
    const previous_environ = std.testing.environ;
    const previous_skip = last_skip;
    defer std.testing.environ = previous_environ;
    defer last_skip = previous_skip;
    std.testing.environ = .empty;
    last_skip = null;
    try requireSlow();
    try std.testing.expectEqual(null, last_skip);
}

test "requireSlow reads the tier installed by the test runner" {
    const previous = last_skip;
    defer last_skip = previous;
    last_skip = null;
    if (isFast()) {
        try std.testing.expectError(error.SkipZigTest, requireSlow());
        try std.testing.expectEqual(SkipReason.slow_tier, last_skip.?.reason);
    } else {
        try requireSlow();
        try std.testing.expectEqual(null, last_skip);
    }
}
