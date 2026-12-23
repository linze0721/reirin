const std = @import("std");
const hooks = @import("../../core/hooks/hooks.zig");
const notification_contract = @import("../../core/notifications/notification_contract.zig");
const notification_sound = @import("../../core/notifications/sound.zig");

const Preferences = notification_contract.Preferences;
const Kind = notification_contract.Kind;
const Cue = notification_contract.Cue;
const Notification = notification_contract.Notification;

fn turnEndNotification(state: *const State, input: hooks.PostTurnEndInput) ?Notification {
    if (!state.enabledForScope(.turn_end, input.invocation.scope.kind)) return null;
    return .{
        .kind = .turn_end,
        .cue = switch (input.outcome) {
            .completed => .success,
            .failed => .@"error",
            // Cancellation already plays the press cue; stay silent here.
            .interrupted, .paused => return null,
        },
    };
}

const ReadyNotifications = struct {
    turn_end_success: usize = 0,
    turn_end_error: usize = 0,
    attention_required: usize = 0,
};

pub const State = struct {
    player: ?notification_sound.Player = null,
    turn_end_enabled: std.atomic.Value(bool) = .init(false),
    attention_required_enabled: std.atomic.Value(bool) = .init(false),
    max_enabled: std.atomic.Value(bool) = .init(false),
    pending_turn_end_success: usize = 0,
    pending_turn_end_error: usize = 0,
    pending_attention_required: usize = 0,

    fn configure(self: *State, bell: notification_sound.BellSink) void {
        std.debug.assert(self.player == null);
        self.player = notification_sound.Player.init(bell);
    }

    fn setPreferences(self: *State, next: Preferences) void {
        self.turn_end_enabled.store(next.turn_end, .release);
        self.attention_required_enabled.store(next.attention_required, .release);
        self.max_enabled.store(next.max, .release);
    }

    fn preferences(self: *const State) Preferences {
        return .{
            .turn_end = self.turn_end_enabled.load(.acquire),
            .attention_required = self.attention_required_enabled.load(.acquire),
            .max = self.max_enabled.load(.acquire),
        };
    }

    // Gate for max-only sound points. Requires sound on and max selected.
    fn maxEnabled(self: *const State) bool {
        return self.soundEnabled() and self.max_enabled.load(.acquire);
    }

    fn enabled(self: *const State, kind: Kind) bool {
        return switch (kind) {
            .turn_end => self.turn_end_enabled.load(.acquire),
            .attention_required => self.attention_required_enabled.load(.acquire),
        };
    }

    // The /sound master switch moves both flags together, so turn_end stands
    // in for "sound on" when playing cues without a turn/attention hook.
    fn soundEnabled(self: *const State) bool {
        return self.turn_end_enabled.load(.acquire);
    }

    fn enabledForScope(
        self: *const State,
        kind: Kind,
        scope: hooks.ScopeKind,
    ) bool {
        return scope == .interactive and self.enabled(kind);
    }

    fn queue(
        self: *State,
        notification: Notification,
        presentation_pending: bool,
    ) bool {
        return switch (notification.kind) {
            .turn_end => blk: {
                // Turn notifications only ever carry success or error; bloom and
                // press play directly via playCue, never through this queue.
                if (notification.cue == .@"error") {
                    self.pending_turn_end_error +|= 1;
                } else {
                    self.pending_turn_end_success +|= 1;
                }
                break :blk !presentation_pending;
            },
            .attention_required => blk: {
                self.pending_attention_required +|= 1;
                break :blk true;
            },
        };
    }

    fn presentationFinished(self: *const State) bool {
        return self.pending_turn_end_success != 0 or self.pending_turn_end_error != 0;
    }

    fn takeReady(
        self: *State,
        presentation_pending: bool,
    ) ReadyNotifications {
        const ready = ReadyNotifications{
            .turn_end_success = if (presentation_pending) 0 else self.pending_turn_end_success,
            .turn_end_error = if (presentation_pending) 0 else self.pending_turn_end_error,
            .attention_required = self.pending_attention_required,
        };
        if (!presentation_pending) {
            self.pending_turn_end_success = 0;
            self.pending_turn_end_error = 0;
        }
        self.pending_attention_required = 0;
        return ready;
    }
};

test "notification policy delays turn cues until presentation and keeps attention immediate" {
    var state: State = .{};
    state.setPreferences(.{ .turn_end = true, .attention_required = true });
    try std.testing.expect(!state.queue(.{ .kind = .turn_end, .cue = .success }, true));
    try std.testing.expect(!state.queue(.{ .kind = .turn_end, .cue = .@"error" }, true));
    try std.testing.expect(state.queue(.{ .kind = .attention_required }, true));
    const pending = state.takeReady(true);
    try std.testing.expectEqual(@as(usize, 1), pending.attention_required);
    try std.testing.expectEqual(@as(usize, 0), pending.turn_end_success);
    try std.testing.expectEqual(@as(usize, 0), pending.turn_end_error);
    try std.testing.expect(state.presentationFinished());
    const settled = state.takeReady(false);
    try std.testing.expectEqual(@as(usize, 0), settled.attention_required);
    try std.testing.expectEqual(@as(usize, 1), settled.turn_end_success);
    try std.testing.expectEqual(@as(usize, 1), settled.turn_end_error);
    try std.testing.expect(!state.presentationFinished());
    try std.testing.expectEqual(ReadyNotifications{}, state.takeReady(false));
}

test "notification policy follows shared preferences and excludes noninteractive cancelled and paused endings" {
    var state: State = .{};
    state.setPreferences(.{ .turn_end = true, .attention_required = true, .max = true });
    try std.testing.expect(state.maxEnabled());
    const invocation: hooks.Invocation = .{ .scope = .{ .kind = .interactive, .workspace_root = "/workspace" }, .turn_id = 7 };
    try std.testing.expectEqual(Cue.success, turnEndNotification(&state, .{ .invocation = invocation, .outcome = .completed }).?.cue);
    try std.testing.expectEqual(Cue.@"error", turnEndNotification(&state, .{ .invocation = invocation, .outcome = .failed }).?.cue);
    try std.testing.expect(turnEndNotification(&state, .{ .invocation = invocation, .outcome = .interrupted }) == null);
    try std.testing.expect(turnEndNotification(&state, .{ .invocation = invocation, .outcome = .paused }) == null);
    var child = invocation;
    child.scope.kind = .subagent;
    try std.testing.expect(turnEndNotification(&state, .{ .invocation = child, .outcome = .completed }) == null);
    try std.testing.expect(!state.enabledForScope(.attention_required, .subagent));
    state.setPreferences(.{});
    try std.testing.expectEqual(Preferences{}, state.preferences());
    try std.testing.expect(!state.maxEnabled());
    try std.testing.expect(turnEndNotification(&state, .{ .invocation = invocation, .outcome = .completed }) == null);
}
