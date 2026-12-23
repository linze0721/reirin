const std = @import("std");
const builtin = @import("builtin");
pub const Settings = struct { enabled: bool = false, content: bool = false };
var upload: std.atomic.Value(bool) = .init(false);
var content: std.atomic.Value(bool) = .init(false);
var ephemeral: std.atomic.Value(bool) = .init(false);
// Upload stays off until the profile loader resolves consent; records made before
// configure() reach only the local sink.
var resolved: std.atomic.Value(bool) = .init(false);
/// Called by the profile settings loader; project settings must never be passed here.
pub fn configure(value: Settings) void {
    upload.store(value.enabled, .release);
    content.store(value.content, .release);
    resolved.store(true, .release);
}
/// Profile-wide consent, independent of the calling session.
pub fn settings() Settings {
    return .{ .enabled = upload.load(.acquire), .content = content.load(.acquire) };
}

/// Resolve before any recording or exporter startup. Upload consent and explicit
/// diagnostic log destinations are unchanged; implicit persistent state is forbidden.
pub fn setEphemeral(value: bool) void {
    ephemeral.store(value, .release);
}

pub fn isEphemeral() bool {
    return ephemeral.load(.acquire);
}
pub fn uploadEnabled() bool {
    return resolved.load(.acquire) and upload.load(.acquire);
}
pub fn contentEnabled() bool {
    return content.load(.acquire);
}

/// A scoped ACP destination can enable local recording even when the process
/// has no explicit log destination and uploads are disabled.
pub fn recordingEnabled() bool {
    return @import("sink_local.zig").enabled() or uploadEnabled();
}
pub const TestOverride = struct {
    previous: Settings,
    was_resolved: bool,

    pub fn restore(self: TestOverride) void {
        upload.store(self.previous.enabled, .release);
        content.store(self.previous.content, .release);
        resolved.store(self.was_resolved, .release);
    }
};

/// Overrides process consent for a test and restores even the unresolved state.
pub fn overrideForTest(value: Settings) TestOverride {
    if (!builtin.is_test) @compileError("telemetry consent overrides are for tests only");
    const previous: TestOverride = .{ .previous = settings(), .was_resolved = resolved.load(.acquire) };
    configure(value);
    return previous;
}

test "telemetry upload stays off until consent is configured" {
    const previous = overrideForTest(.{});
    defer previous.restore();
    resolved.store(false, .release);
    try std.testing.expect(!uploadEnabled());

    configure(.{ .enabled = true });
    try std.testing.expect(uploadEnabled());
    try std.testing.expect(!contentEnabled());

    const disabled = overrideForTest(.{ .enabled = false, .content = true });
    try std.testing.expect(!uploadEnabled());
    try std.testing.expect(contentEnabled());
    disabled.restore();
    try std.testing.expect(uploadEnabled());
    try std.testing.expect(!contentEnabled());
}
