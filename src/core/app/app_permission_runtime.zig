const app_state = @import("app_state.zig");
const std = @import("std");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const permissions = @import("../permissions/permissions.zig");
const render_request = @import("../../ui/render_request.zig");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const full_access_warning = @import("full_access_warning.zig");

pub const State = struct {
    authority_mutex: std.Io.Mutex = .init,
    yolo_acknowledged: bool = false,
    yolo_acknowledgment_attempted: bool = false,
    yolo_warning: full_access_warning.Warning = .{},
};

/// Value-only hosts have no shared authority lock. Native roots and their UI
/// share this mutex; callers must not retain engine slices after unlocking.
pub fn authorityMutex(app: anytype) ?*std.Io.Mutex {
    if (comptime @hasField(app_state.Type(@TypeOf(app.*)), "permission_state")) {
        if (comptime @hasField(@TypeOf(app_state.state(&app).permission_state), "authority_mutex")) {
            return @constCast(&app_state.state(&app).permission_state.authority_mutex);
        }
    }
    return null;
}

pub fn Runtime(comptime App: type) type {
    return struct {
        /// Session-scoped mode change: applies the mode and syncs queued
        /// prompts without touching the persisted preference.
        pub fn setMode(app: *App, mode: types.PermissionMode) void {
            if (comptime @hasField(@TypeOf(app_state.state(&app).permission_state), "authority_mutex")) {
                app_state.state(&app).permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            }
            app_state.state(&app).permission_engine.mode = mode;
            if (comptime @hasField(@TypeOf(app_state.state(&app).permission_state), "authority_mutex")) {
                app_state.state(&app).permission_state.authority_mutex.unlock(io_mod.getIo());
            }
            updateYoloWarningForMode(app, mode);
            syncQueuedPermissionSnapshot(app);
        }

        pub fn initializeYoloWarning(app: *App) void {
            updateYoloWarningForMode(app, livePermissionSnapshot(app).mode);
        }

        pub fn yoloWarningActive(app: *const App) bool {
            return app_state.state(&app).permission_state.yolo_warning.active;
        }

        pub fn tick(app: *App, now_ms: i64) void {
            if (app_state.state(&app).permission_state.yolo_warning.tick(now_ms)) {
                app.shell.render_requests.request(.footer);
            }
        }

        /// Monotonic (`monotonicMillis`) deadline of the next `tick` change.
        pub fn nextTickDeadlineMs(app: *const App) ?i64 {
            return app_state.state(&app).permission_state.yolo_warning.expiryDeadlineMs();
        }

        pub fn noteFrameCommitted(app: *App, now_ms: i64, warning_included: bool) void {
            if (comptime !@hasField(app_state.Type(App), "permission_state")) return;
            const was_active = app_state.state(&app).permission_state.yolo_warning.active;
            app_state.state(&app).permission_state.yolo_warning.frameCommitted(now_ms, warning_included);
            if (!was_active or !warning_included) return;
            if (app_state.state(&app).permission_state.yolo_acknowledged or
                app_state.state(&app).permission_state.yolo_acknowledgment_attempted)
            {
                return;
            }
            app_state.state(&app).permission_state.yolo_acknowledgment_attempted = true;
            persistYoloAcknowledgment(app);
        }

        /// Snapshots the live permission state owned by this runtime.
        pub fn livePermissionSnapshot(app: *const App) worker_runtime.PermissionSnapshot {
            const mutex = authorityMutex(app);
            if (mutex) |lock| lock.lockUncancelable(io_mod.getIo());
            defer if (mutex) |lock| lock.unlock(io_mod.getIo());
            return .{
                .mode = app_state.state(&app).permission_engine.mode,
            };
        }

        pub fn selectMode(app: *App, mode: types.PermissionMode) !void {
            setMode(app, mode);
            if (comptime @hasDecl(App, "persistAcceptedPermissionMode")) {
                try app.persistAcceptedPermissionMode(mode);
            }
            try finalizeModePreference(app);
        }

        pub fn toggleMode(app: *App) !void {
            if (comptime !@hasField(app_state.Type(App), "permission_engine")) return;
            try selectMode(app, switch (livePermissionSnapshot(app).mode) {
                .ask => .auto,
                .auto => .full_access,
                .full_access => .ask,
            });
        }

        pub fn reset(app: *App) !void {
            if (comptime @hasField(@TypeOf(app_state.state(&app).permission_state), "authority_mutex")) {
                app_state.state(&app).permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            }
            app_state.state(&app).permission_engine.mode = .ask;
            updateYoloWarningForMode(app, .ask);
            app_state.state(&app).permission_engine.clear(app.alloc);
            if (comptime @hasField(@TypeOf(app_state.state(&app).permission_state), "authority_mutex")) {
                app_state.state(&app).permission_state.authority_mutex.unlock(io_mod.getIo());
            }
            try syncQueuedPermissionState(app);
            try finalizeModePreference(app);
        }

        fn syncQueuedPermissionSnapshot(app: *App) void {
            app_state.state(&app).worker.syncQueuedPromptPermissionSnapshot(livePermissionSnapshot(app));
        }

        fn syncQueuedPermissionState(app: *App) !void {
            const alloc = std.heap.c_allocator;
            const owned = blk: {
                const mutex = authorityMutex(app);
                if (mutex) |lock| lock.lockUncancelable(io_mod.getIo());
                defer if (mutex) |lock| lock.unlock(io_mod.getIo());
                break :blk .{
                    .grants = try types.dupePermissionGrantSlice(alloc, app_state.state(&app).permission_engine.grants.items),
                    .snapshot = worker_runtime.PermissionSnapshot{ .mode = app_state.state(&app).permission_engine.mode },
                };
            };
            defer types.freePermissionGrantSlice(alloc, owned.grants);
            try app_state.state(&app).worker.syncQueuedPromptPermissionState(alloc, owned.grants, owned.snapshot);
        }

        fn updateYoloWarningForMode(app: *App, mode: types.PermissionMode) void {
            if (mode == .full_access and
                !app_state.state(&app).permission_state.yolo_acknowledged)
            {
                app_state.state(&app).permission_state.yolo_warning.arm();
            } else {
                app_state.state(&app).permission_state.yolo_warning.clear();
            }
        }

        fn persistYoloAcknowledgment(app: *App) void {
            if (app.persistYoloAcknowledgment()) {
                app_state.state(&app).permission_state.yolo_acknowledged = true;
            }
        }

        fn finalizeModePreference(app: *App) !void {
            try persistModePreference(app);
            telemetry.log(.info, "permission", .{}, "interactive_permission_mode_selected mode={s}", .{permissions.permissionModeLabel(livePermissionSnapshot(app).mode)});
            app.shell.render_requests.request(.footer);
        }

        fn persistModePreference(app: *App) !void {
            try app.persistPermissionModePreference(livePermissionSnapshot(app).mode);
        }
    };
}

const TestWorker = struct {
    synced_mode: ?types.PermissionMode = null,
    mode_sync_count: usize = 0,
    synced_state_mode: ?types.PermissionMode = null,
    synced_state_grant_count: usize = 0,
    state_sync_count: usize = 0,

    pub fn syncQueuedPromptPermissionSnapshot(self: *TestWorker, snapshot: worker_runtime.PermissionSnapshot) void {
        self.synced_mode = snapshot.mode;
        self.mode_sync_count += 1;
    }

    pub fn syncQueuedPromptPermissionState(
        self: *TestWorker,
        _: std.mem.Allocator,
        grants: []const types.PermissionGrant,
        snapshot: worker_runtime.PermissionSnapshot,
    ) !void {
        self.synced_state_mode = snapshot.mode;
        self.synced_state_grant_count = grants.len;
        self.state_sync_count += 1;
    }
};

const PermissionCommitSnapshot = struct {
    engine_mode: types.PermissionMode,
    engine_grant_count: usize,
    synced_mode: ?types.PermissionMode,
    mode_sync_count: usize,
    synced_state_mode: ?types.PermissionMode,
    synced_state_grant_count: usize,
    state_sync_count: usize,
};

const TestApp = struct {
    alloc: std.mem.Allocator,
    permission_engine: permissions.PermissionEngine = .{},
    permission_state: State = .{},
    worker: TestWorker = .{},
    shell: struct {
        render_requests: render_request.RenderRequestState = .{},
    } = .{},
    permission_mode_preference_commit_count: usize = 0,
    last_preference_permission_mode: ?types.PermissionMode = null,
    permission_commit_snapshot: ?PermissionCommitSnapshot = null,
    yolo_acknowledgment_commit_count: usize = 0,
    yolo_acknowledgment_commit_succeeds: bool = true,

    fn deinit(self: *TestApp) void {
        self.permission_engine.deinit(self.alloc);
    }

    pub fn persistPermissionModePreference(self: *TestApp, mode: types.PermissionMode) !void {
        self.permission_mode_preference_commit_count += 1;
        self.last_preference_permission_mode = mode;
        self.permission_commit_snapshot = .{
            .engine_mode = self.permission_engine.mode,
            .engine_grant_count = self.permission_engine.grants.items.len,
            .synced_mode = self.worker.synced_mode,
            .mode_sync_count = self.worker.mode_sync_count,
            .synced_state_mode = self.worker.synced_state_mode,
            .synced_state_grant_count = self.worker.synced_state_grant_count,
            .state_sync_count = self.worker.state_sync_count,
        };
    }

    pub fn persistYoloAcknowledgment(self: *TestApp) bool {
        self.yolo_acknowledgment_commit_count += 1;
        return self.yolo_acknowledgment_commit_succeeds;
    }
};

test "full access acknowledgment follows the first committed warning frame" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();

    try Runtime(TestApp).selectMode(&app, .full_access);
    try std.testing.expect(app_state.state(&app).permission_state.yolo_warning.active);
    try std.testing.expect(!app_state.state(&app).permission_state.yolo_acknowledged);

    Runtime(TestApp).noteFrameCommitted(&app, 100, false);
    try std.testing.expectEqual(@as(usize, 0), app.yolo_acknowledgment_commit_count);
    try std.testing.expect(!app_state.state(&app).permission_state.yolo_acknowledgment_attempted);

    Runtime(TestApp).noteFrameCommitted(&app, 200, true);
    try std.testing.expectEqual(@as(usize, 1), app.yolo_acknowledgment_commit_count);
    try std.testing.expect(app_state.state(&app).permission_state.yolo_acknowledgment_attempted);
    try std.testing.expect(app_state.state(&app).permission_state.yolo_acknowledged);
    try std.testing.expectEqual(@as(?i64, 200), app_state.state(&app).permission_state.yolo_warning.visible_since_ms);

    Runtime(TestApp).noteFrameCommitted(&app, 300, true);
    try std.testing.expectEqual(@as(usize, 1), app.yolo_acknowledgment_commit_count);
    Runtime(TestApp).tick(&app, 4199);
    try std.testing.expect(app_state.state(&app).permission_state.yolo_warning.active);
    Runtime(TestApp).tick(&app, 4200);
    try std.testing.expect(!app_state.state(&app).permission_state.yolo_warning.active);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "failed full access acknowledgment is attempted at most once per process" {
    var app = TestApp{
        .alloc = std.testing.allocator,
        .yolo_acknowledgment_commit_succeeds = false,
    };
    defer app.deinit();

    Runtime(TestApp).setMode(&app, .full_access);
    Runtime(TestApp).noteFrameCommitted(&app, 100, true);
    Runtime(TestApp).noteFrameCommitted(&app, 200, true);

    try std.testing.expectEqual(@as(usize, 1), app.yolo_acknowledgment_commit_count);
    try std.testing.expect(!app_state.state(&app).permission_state.yolo_acknowledged);
    try std.testing.expect(app_state.state(&app).permission_state.yolo_warning.active);
}

test "permission mode cycling syncs queued authority before persisting every selection" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();

    for ([_]types.PermissionMode{ .auto, .full_access, .ask }, 1..) |mode, count| {
        app.shell.render_requests.clearReason(.footer);
        try Runtime(TestApp).toggleMode(&app);
        try std.testing.expectEqual(mode, app_state.state(&app).permission_engine.mode);
        try std.testing.expectEqual(@as(?types.PermissionMode, mode), app_state.state(&app).worker.synced_mode);
        try std.testing.expectEqual(count, app_state.state(&app).worker.mode_sync_count);
        try std.testing.expectEqual(count, app.permission_mode_preference_commit_count);
        try std.testing.expectEqual(@as(?types.PermissionMode, mode), app.last_preference_permission_mode);
        try std.testing.expect(app.shell.render_requests.hasReason(.footer));

        const snapshot = app.permission_commit_snapshot.?;
        try std.testing.expectEqual(mode, snapshot.engine_mode);
        try std.testing.expectEqual(@as(usize, 0), snapshot.engine_grant_count);
        try std.testing.expectEqual(@as(?types.PermissionMode, mode), snapshot.synced_mode);
        try std.testing.expectEqual(count, snapshot.mode_sync_count);
        try std.testing.expectEqual(@as(?types.PermissionMode, null), snapshot.synced_state_mode);
        try std.testing.expectEqual(@as(usize, 0), snapshot.state_sync_count);
    }
}

test "app_permission_runtime reset clears grants before syncing permission state" {
    var app = TestApp{ .alloc = std.testing.allocator };
    defer app.deinit();
    app_state.state(&app).permission_engine.mode = .auto;
    try app_state.state(&app).permission_engine.allow(std.testing.allocator, "run_command", "/tmp/workspace::git status");

    try Runtime(TestApp).reset(&app);

    try std.testing.expectEqual(types.PermissionMode.ask, app_state.state(&app).permission_engine.mode);
    try std.testing.expectEqual(@as(usize, 0), app_state.state(&app).permission_engine.grants.items.len);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app_state.state(&app).worker.synced_state_mode);
    try std.testing.expectEqual(@as(usize, 0), app_state.state(&app).worker.synced_state_grant_count);
    try std.testing.expectEqual(@as(usize, 0), app_state.state(&app).worker.mode_sync_count);
    try std.testing.expectEqual(@as(usize, 1), app_state.state(&app).worker.state_sync_count);
    try std.testing.expectEqual(@as(usize, 1), app.permission_mode_preference_commit_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), app.last_preference_permission_mode);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    const snapshot = app.permission_commit_snapshot.?;
    try std.testing.expectEqual(types.PermissionMode.ask, snapshot.engine_mode);
    try std.testing.expectEqual(@as(usize, 0), snapshot.engine_grant_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, null), snapshot.synced_mode);
    try std.testing.expectEqual(@as(usize, 0), snapshot.mode_sync_count);
    try std.testing.expectEqual(@as(?types.PermissionMode, .ask), snapshot.synced_state_mode);
    try std.testing.expectEqual(@as(usize, 0), snapshot.synced_state_grant_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.state_sync_count);
}
