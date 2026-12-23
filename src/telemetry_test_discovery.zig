//! Explicit telemetry test discovery for the focused telemetry artifact.
//! Keep test-bearing file ownership in sync with src/test_discovery.json.

comptime {
    _ = @import("core/telemetry/consent.zig");
    _ = @import("core/telemetry/context.zig");
    _ = @import("core/telemetry/crash.zig");
    _ = @import("core/telemetry/log.zig");
    _ = @import("core/telemetry/metrics.zig");
    _ = @import("core/telemetry/otlp.zig");
    _ = @import("core/telemetry/sink_local.zig");
    _ = @import("core/telemetry/span.zig");
    _ = @import("core/telemetry/telemetry.zig");
}
