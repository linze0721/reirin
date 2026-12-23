const std = @import("std");

pub const default_max_agent_steps: usize = 0;

pub fn resolveMaxAgentSteps(configured: ?usize, default_value: usize) usize {
    return configured orelse default_value;
}

pub fn allowsStep(limit: usize, completed_steps: usize) bool {
    return limit == 0 or completed_steps < limit;
}

test "configured step limits preserve zero and fall back to the compiled limit" {
    try std.testing.expectEqual(@as(usize, 0), resolveMaxAgentSteps(null, default_max_agent_steps));
    try std.testing.expectEqual(@as(usize, 0), resolveMaxAgentSteps(0, 24));
    try std.testing.expectEqual(@as(usize, 8), resolveMaxAgentSteps(null, 8));
    try std.testing.expectEqual(@as(usize, 24), resolveMaxAgentSteps(24, 8));
}
