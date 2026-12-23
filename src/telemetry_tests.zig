comptime {
    if (@import("builtin").is_test) _ = @import("telemetry_test_discovery.zig");
}
