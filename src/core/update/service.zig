//! Interactive nightly self-update: the automatic startup check, the
//! install/later/skip offer, manual `/update`, and background installation.
//! Only native interactive session hosts start jobs here; core `update` owns
//! the network, verification, skip persistence, and replacement contracts.
//! The offer is a host `.choice` interaction; every entry point runs on the
//! session owner's serialized command path.

const std = @import("std");
const update = @import("update.zig");
const io_mod = @import("../shared/io.zig");
const host_target = @import("../hosts/target.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const types = @import("../shared/types.zig");
const interactions = @import("../host/interactions.zig");
const localized_text = @import("../i18n/localized_text.zig");
const LocalizedText = localized_text.LocalizedText;
const Allocator = std.mem.Allocator;

const topic = "update";

pub const Origin = enum { automatic, manual };
pub const Choice = enum { install, later, skip };
pub const Status = struct {
    current_version: []const u8 = update.currentVersion(),
    available_version: ?[12]u8 = null,
    state: enum { idle, checking, available, installing, installed, failed } = .idle,
};
const FailureKind = enum { check, install };

/// Core entry points; tests substitute deterministic fakes.
const Ops = struct {
    check: *const fn (Allocator, *std.atomic.Value(bool)) anyerror!update.Release,
    install: *const fn (Allocator, *const update.Release, *std.atomic.Value(bool), ?update.Progress) anyerror!void,
    is_skipped: *const fn (Allocator, [12]u8) bool,
    skip_version: *const fn (Allocator, [12]u8) anyerror!void,
};

/// Referenced only from native paths so other hosts never analyze core update.
fn productionOps() Ops {
    return .{
        .check = coreCheck,
        .install = coreInstall,
        .is_skipped = update.isSkipped,
        .skip_version = coreSkipVersion,
    };
}

// Wrappers widen the inferred error sets to the `anyerror` the `Ops` table uses.
fn coreCheck(alloc: Allocator, cancel: *std.atomic.Value(bool)) anyerror!update.Release {
    return update.check(alloc, cancel);
}

fn coreInstall(alloc: Allocator, release: *const update.Release, cancel: *std.atomic.Value(bool), progress: ?update.Progress) anyerror!void {
    return update.install(alloc, release, cancel, progress);
}

fn coreSkipVersion(alloc: Allocator, version: [12]u8) anyerror!void {
    return update.skipVersion(alloc, version);
}

const all_stages = [_]update.Stage{ .downloading, .verifying, .extracting, .replacing };

fn stageBit(stage: update.Stage) u8 {
    return @as(u8, 1) << @intFromEnum(stage);
}

/// One background check or install. The worker writes `release`, `skipped`,
/// and `failure` before publishing `done`; the owner reads them after.
const Job = struct {
    const Kind = enum { check, install };

    alloc: Allocator,
    kind: Kind,
    ops: Ops,
    wake: ?*const fn () void,
    /// Owner only: a manual `/update` upgrades a running automatic check.
    origin: Origin,
    release: ?update.Release = null,
    skipped: bool = false,
    failure: ?anyerror = null,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    stages: std.atomic.Value(u8) = .init(0),
    /// Owner only.
    reported_stages: u8 = 0,
    thread: ?std.Thread = null,

    fn run(self: *Job) void {
        defer if (self.wake) |notify| notify();
        switch (self.kind) {
            .check => self.performCheck(),
            .install => self.performInstall(),
        }
        self.done.store(true, .release);
    }

    fn performCheck(self: *Job) void {
        const release = self.ops.check(self.alloc, &self.cancel) catch |err| {
            self.failure = err;
            return;
        };
        if (release.available) self.skipped = self.ops.is_skipped(self.alloc, release.version);
        self.release = release;
    }

    fn performInstall(self: *Job) void {
        self.ops.install(self.alloc, &self.release.?, &self.cancel, .{
            .context = self,
            .emit = emitStage,
        }) catch |err| {
            self.failure = err;
        };
    }

    fn emitStage(context: *anyopaque, stage: update.Stage) void {
        const self: *Job = @ptrCast(@alignCast(context));
        _ = self.stages.fetchOr(stageBit(stage), .acq_rel);
        if (self.wake) |notify| notify();
    }

    /// Owner only. Joins the worker, which has finished or was cancelled.
    fn destroy(self: *Job) void {
        if (self.thread) |thread| thread.join();
        if (self.release) |*release| release.deinit();
        self.alloc.destroy(self);
    }
};

/// One owner's update state. A hosted TUI borrows the daemon's state under
/// its mutex; a standalone terminal owns its own state.
pub const State = struct {
    /// Terminal adapters wake their event loop; hosted owners poll instead.
    wake: ?*const fn () void = null,
    /// Null resolves to the core module; tests inject fakes.
    ops: ?Ops = null,
    job: ?*Job = null,
    /// Release offered by the choice; owned until a choice resolves it.
    offer: ?update.Release = null,
    /// Open while the offer is presented.
    interaction: interactions.PendingInteraction = .{},
    stopping: bool = false,
    terminal_phase: @FieldType(Status, "state") = .idle,

    pub fn status(self: *const State) Status {
        if (self.job) |job| return if (job.kind == .install)
            .{ .state = .installing, .available_version = job.release.?.version }
        else
            .{ .state = .checking };
        if (self.offer) |offer| return .{ .state = .available, .available_version = offer.version };
        return .{ .state = self.terminal_phase };
    }
};

fn clearOffer(state: *State) void {
    state.interaction.cancel();
    if (state.offer) |*offer| offer.deinit();
    state.offer = null;
}

/// Formatted reasons are owned by `arena`.
fn failureText(arena: Allocator, kind: FailureKind, err: anyerror) !LocalizedText {
    return switch (err) {
        error.UpdateInProgress => localized_text.text(.app_commands, "update_busy"),
        error.RecoveryRequired => localized_text.text(.app_commands, "update_recovery_required"),
        error.RollbackFailed => localized_text.text(.cli, "update_error_rollback"),
        error.PermissionDenied, error.AccessDenied, error.ReadOnlyFileSystem => localized_text.text(.cli, "update_error_permission"),
        error.ChecksumMismatch => localized_text.text(.cli, "update_error_checksum"),
        error.UnsupportedPlatform => localized_text.text(.cli, "update_error_platform"),
        else => switch (kind) {
            .check => localized_text.formatTuple(arena, .app_commands, "update_check_failed", .{@errorName(err)}),
            .install => localized_text.formatTuple(arena, .app_commands, "update_install_failed", .{@errorName(err)}),
        },
    };
}

pub fn Runtime(comptime App: type) type {
    return struct {
        /// Called once after native interactive admission. Obeys the profile
        /// `update_check` setting, unknown builds, and test-only suppression.
        pub fn startAutomatic(app: *App) void {
            if (comptime host_target.is_wasm) return;
            if (!update.automaticAllowed(app.update_check)) return;
            if (app.updateState().offer != null) return;
            startCheck(app, .automatic) catch |err| {
                telemetry.log(.debug, "update", .{}, "automatic check start failed err={s}", .{@errorName(err)});
            };
        }

        /// `/update`: always checks, regardless of the setting or a skipped version.
        pub fn command(app: *App) !void {
            if (comptime host_target.is_wasm) {
                return notice(app, .warning, localized_text.text(.cli, "update_error_platform"));
            }
            const state = app.updateState();
            if (state.stopping) return;
            if (state.job) |job| {
                if (job.kind == .install) return notice(app, .information, localized_text.text(.app_commands, "update_busy"));
                // A manual request adopts the running automatic check.
                job.origin = .manual;
                return notice(app, .information, localized_text.text(.app_commands, "update_checking"));
            }
            clearOffer(state);
            startCheck(app, .manual) catch |err| return failureNotice(app, .check, err);
            try notice(app, .information, localized_text.text(.app_commands, "update_checking"));
        }

        /// Publishes job progress and results, applies an answered offer, then
        /// presents a pending offer once no other interaction is open.
        pub fn tick(app: *App) !void {
            try tickJob(app);
            try tickPrompt(app);
        }

        pub fn tickJob(app: *App) !void {
            if (comptime host_target.is_wasm) return;
            const state = app.updateState();
            if (state.stopping) return;
            if (state.job) |job| {
                // Observe completion first so every stage published before it is reported.
                const done = job.done.load(.acquire);
                try reportStages(app, job);
                if (done) {
                    state.job = null;
                    defer job.destroy();
                    try finish(app, job);
                }
            }
        }

        pub fn tickPrompt(app: *App) !void {
            if (comptime host_target.is_wasm) return;
            const state = app.updateState();
            if (state.stopping) return;
            const owner = broker(app) orelse return;
            // Only the host owning the live terminal card may withdraw it.
            if (state.interaction.broker) |current| if (current != owner) return;
            if (state.interaction.id != null) try collectChoice(app);
            // Like main's inline prompt, the offer gives way to any question or
            // approval, then returns once that decision surface is free.
            if (state.interaction.id != null and otherOwnerActive(app)) state.interaction.cancel();
            if (state.offer != null and state.interaction.id == null and state.job == null and !otherOwnerActive(app)) {
                try present(app);
            }
        }

        /// Browser/desktop adapters answer the same offer directly, rather
        /// than manufacturing a terminal interaction.
        pub fn respond(app: *App, choice: Choice) !Status {
            const state = app.updateState();
            if (state.interaction.id != null) try collectChoice(app);
            if (state.offer == null or state.job != null or state.stopping) return error.InteractionClosed;
            try choose(app, choice);
            if (state.offer != null) return error.UpdateResponseFailed;
            return state.status();
        }

        /// Signals cancellation without joining: the worker can still be in DNS.
        pub fn requestStop(app: *App) void {
            const state = app.updateState();
            state.stopping = true;
            if (state.job) |job| job.cancel.store(true, .release);
        }

        /// Process exit waits only for an install, whose replacement must not be
        /// torn mid-transaction; download stages observe the cancellation.
        pub fn finishForProcessExit(app: *App) void {
            requestStop(app);
            const job = app.updateState().job orelse return;
            if (job.kind != .install) return;
            if (job.thread) |thread| {
                thread.join();
                job.thread = null;
            }
        }

        /// Full teardown; runs before the interaction broker is released.
        pub fn stop(app: *App) void {
            requestStop(app);
            const state = app.updateState();
            if (state.job) |job| job.destroy();
            state.job = null;
            clearOffer(state);
        }

        fn startCheck(app: *App, origin: Origin) !void {
            const state = app.updateState();
            if (state.stopping or state.job != null) return;
            const job = try app.alloc.create(Job);
            errdefer app.alloc.destroy(job);
            job.* = .{ .alloc = app.alloc, .kind = .check, .ops = state.ops orelse productionOps(), .wake = state.wake, .origin = origin };
            job.thread = try io_mod.spawnThread(.{}, Job.run, .{job});
            state.job = job;
        }

        fn startInstall(app: *App) !void {
            const state = app.updateState();
            if (state.stopping) return;
            if (state.job != null) return notice(app, .information, localized_text.text(.app_commands, "update_busy"));
            const job = try app.alloc.create(Job);
            job.* = .{ .alloc = app.alloc, .kind = .install, .ops = state.ops orelse productionOps(), .wake = state.wake, .origin = .manual, .release = state.offer };
            job.thread = io_mod.spawnThread(.{}, Job.run, .{job}) catch |err| {
                // The offer still owns the release and is presented again.
                app.alloc.destroy(job);
                return failureNotice(app, .install, err);
            };
            state.offer = null;
            state.interaction.cancel();
            state.job = job;
        }

        /// Esc on the choice cancels it, which postpones like `later`.
        fn collectChoice(app: *App) !void {
            const state = app.updateState();
            var response = (state.interaction.take(app.alloc) catch |err| switch (err) {
                error.Canceled, error.InteractionClosed => return choose(app, .later),
                else => return err,
            }) orelse return;
            defer response.deinit();
            const selected = response.value.value.object.get("selected").?.array.items;
            try choose(app, std.meta.stringToEnum(Choice, selected[0].string) orelse return error.InvalidResponse);
        }

        fn choose(app: *App, choice: Choice) !void {
            if (comptime host_target.is_wasm) return;
            const state = app.updateState();
            if (state.offer == null) return;
            const version = state.offer.?.version;
            switch (choice) {
                .later => {
                    clearOffer(state);
                    try notice(app, .neutral, localized_text.text(.app_commands, "update_postponed"));
                },
                .skip => {
                    (state.ops orelse productionOps()).skip_version(app.alloc, version) catch |err| {
                        // The offer stays live and is presented again, so the
                        // user can retry or postpone.
                        return notice(app, .warning, localized_text.format(.app_commands, "update_skip_failed", &.{.{ .string = @errorName(err) }}));
                    };
                    clearOffer(state);
                    try notice(app, .neutral, localized_text.format(.app_commands, "update_skipped", &.{.{ .string = &version }}));
                },
                .install => try startInstall(app),
            }
        }

        fn reportStages(app: *App, job: *Job) !void {
            const published = job.stages.load(.acquire);
            for (all_stages) |stage| {
                const bit = stageBit(stage);
                if ((published & bit) == 0 or (job.reported_stages & bit) != 0) continue;
                job.reported_stages |= bit;
                switch (stage) {
                    .downloading => try notice(app, .information, localized_text.format(.app_commands, "update_stage_downloading", &.{.{ .string = &job.release.?.version }})),
                    .verifying => try notice(app, .information, localized_text.text(.app_commands, "update_stage_verifying")),
                    .extracting => try notice(app, .information, localized_text.text(.app_commands, "update_stage_extracting")),
                    .replacing => try notice(app, .information, localized_text.text(.app_commands, "update_stage_replacing")),
                }
            }
        }

        fn finish(app: *App, job: *Job) !void {
            switch (job.kind) {
                .check => try finishCheck(app, job),
                .install => try finishInstall(app, job),
            }
        }

        fn finishCheck(app: *App, job: *Job) !void {
            const manual = job.origin == .manual;
            app.updateState().terminal_phase = if (job.failure == null) .idle else .failed;
            if (job.failure) |err| {
                if (!manual) {
                    telemetry.log(.debug, "update", .{}, "automatic check failed err={s}", .{@errorName(err)});
                    return;
                }
                telemetry.log(.warn, "update", .{}, "manual check failed err={s}", .{@errorName(err)});
                return failureNotice(app, .check, err);
            }
            if (!job.release.?.available) {
                if (!manual) return;
                return notice(app, .success, localized_text.format(.app_commands, "update_up_to_date", &.{.{ .string = update.currentVersion() }}));
            }
            if (!manual and job.skipped) return;
            const state = app.updateState();
            clearOffer(state);
            state.offer = job.release;
            job.release = null;
        }

        fn finishInstall(app: *App, job: *Job) !void {
            app.updateState().terminal_phase = if (job.failure == null) .installed else .failed;
            if (job.failure) |err| return failureNotice(app, .install, err);
            try notice(app, .success, localized_text.format(.app_commands, "update_installed", &.{.{ .string = &job.release.?.version }}));
        }

        /// Opens the offer as a single-select advisory `.choice` with option ids
        /// `install`, `later`, and `skip`. Like main's inline prompt, it never
        /// keeps the session or daemon busy.
        fn present(app: *App) !void {
            const state = app.updateState();
            const owner = broker(app) orelse return;
            const title = localized_text.text(.app_commands, "update_offer_title");
            const json = try std.json.Stringify.valueAlloc(app.alloc, .{
                .prompt = localized_text.format(.app_commands, "update_offer_prompt", &.{ .{ .string = &state.offer.?.version }, .{ .string = update.currentVersion() } }),
                .options = &.{
                    .{ .id = @tagName(Choice.install), .label = localized_text.text(.app_commands, "update_offer_install") },
                    .{ .id = @tagName(Choice.later), .label = localized_text.forPresentation(&.{ localized_text.text(.app_commands, "update_offer_later"), localized_text.text(.app_commands, "update_offer_later_terminal") }) },
                    .{ .id = @tagName(Choice.skip), .label = localized_text.text(.app_commands, "update_offer_skip") },
                },
                .multi = false,
            }, .{});
            defer app.alloc.free(json);
            var payload = try std.json.parseFromSlice(std.json.Value, app.alloc, json, .{});
            defer payload.deinit();
            try state.interaction.open(owner, .{ .kind = .choice, .scope = .{ .app = .update_offer }, .title = title, .payload = payload.value, .advisory = true });
        }

        fn broker(app: *App) ?*interactions.Broker {
            return app.updateBroker();
        }

        /// The offer waits while a question, approval, or any other
        /// non-advisory interaction owns the session's decision surface.
        fn otherOwnerActive(app: *App) bool {
            const owner = broker(app) orelse return true;
            return owner.pendingCount() != 0;
        }

        fn failureNotice(app: *App, kind: FailureKind, err: anyerror) !void {
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            try notice(app, if (err == error.UpdateInProgress) .information else .@"error", try failureText(arena.allocator(), kind, err));
        }

        fn notice(app: *App, tone: types.NoticeTone, body: LocalizedText) !void {
            if (@hasDecl(App, "writeDomainNotice")) try app.writeDomainNotice(.{ .topic = topic, .tone = tone, .body = body }, true);
        }
    };
}

/// Daemon adapter. The same update state machine runs without a terminal broker.
/// The daemon owns serialization and lifetime, just as the TUI owner does.
pub const Daemon = struct {
    alloc: Allocator,
    update_check: bool,
    state: State = .{},
    mutex: std.Io.Mutex = .init,
    notice_sink: ?struct { ctx: *anyopaque, send: *const fn (*anyopaque, types.SemanticNotice) void } = null,

    pub const Flow = Runtime(Daemon);

    pub fn updateState(self: *Daemon) *State {
        return &self.state;
    }

    pub fn updateBroker(_: *Daemon) ?*interactions.Broker {
        return null;
    }

    pub fn writeDomainNotice(self: *Daemon, notice: types.SemanticNotice, _: bool) !void {
        if (self.notice_sink) |sink| sink.send(sink.ctx, notice);
    }

    /// Closing a session retires only its card; the offer remains daemon-wide.
    pub fn detach(self: *Daemon, broker_owner: *interactions.Broker) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state.interaction.broker == broker_owner) self.state.interaction.cancel();
    }
};

const FakeCore = struct {
    var available: bool = true;
    var skipped: bool = false;
    var check_error: ?anyerror = null;
    var install_error: ?anyerror = null;
    var skip_error: ?anyerror = null;
    var skip_calls: usize = 0;

    fn reset() void {
        available = true;
        skipped = false;
        check_error = null;
        install_error = null;
        skip_error = null;
        skip_calls = 0;
    }

    fn ops() Ops {
        return .{ .check = check, .install = install, .is_skipped = isSkipped, .skip_version = skipVersion };
    }

    fn check(alloc: Allocator, _: *std.atomic.Value(bool)) anyerror!update.Release {
        if (check_error) |err| return err;
        return .{
            .arena = .init(alloc),
            .version = "abcdef123456".*,
            .available = available,
            .target = "",
            .archive_name = "",
            .parts = &.{},
            .checksum_url = "",
        };
    }

    fn install(_: Allocator, _: *const update.Release, _: *std.atomic.Value(bool), progress: ?update.Progress) anyerror!void {
        const reporter = progress.?;
        for (all_stages) |stage| reporter.emit(reporter.context, stage);
        if (install_error) |err| return err;
    }

    fn isSkipped(_: Allocator, _: [12]u8) bool {
        return skipped;
    }

    fn skipVersion(_: Allocator, _: [12]u8) anyerror!void {
        skip_calls += 1;
        if (skip_error) |err| return err;
    }
};

test "daemon update response postpones an offer exactly once" {
    const alloc = std.testing.allocator;
    FakeCore.reset();
    var daemon: Daemon = .{ .alloc = alloc, .update_check = true };
    daemon.state.ops = FakeCore.ops();
    daemon.state.offer = try FakeCore.check(alloc, undefined);
    defer Daemon.Flow.stop(&daemon);
    try std.testing.expectEqualStrings("abcdef123456", &daemon.state.status().available_version.?);
    const dismissed = try Daemon.Flow.respond(&daemon, .later);
    try std.testing.expectEqual(.idle, dismissed.state);
    try std.testing.expectEqual(@as(?[12]u8, null), dismissed.available_version);
    try std.testing.expectError(error.InteractionClosed, Daemon.Flow.respond(&daemon, .skip));
    try std.testing.expectEqual(@as(usize, 0), FakeCore.skip_calls);
}

const TestApp = struct {
    alloc: Allocator,
    update_check: bool = true,
    state: State = .{ .ops = FakeCore.ops() },
    broker: interactions.Broker,
    notices: std.ArrayList(u8) = .empty,

    fn init() TestApp {
        FakeCore.reset();
        return .{ .alloc = std.testing.allocator, .broker = .init(std.testing.allocator, "update-test") };
    }

    fn deinit(self: *TestApp) void {
        Runtime(TestApp).stop(self);
        self.broker.deinit();
        self.notices.deinit(self.alloc);
    }

    pub fn updateState(self: *TestApp) *State {
        return &self.state;
    }

    pub fn updateBroker(self: *TestApp) ?*interactions.Broker {
        return &self.broker;
    }

    pub fn writeDomainNotice(self: *TestApp, notice: types.SemanticNotice, _: bool) !void {
        const body = try notice.body.render(self.alloc, .en);
        defer self.alloc.free(body);
        try self.notices.appendSlice(self.alloc, body);
        try self.notices.append(self.alloc, '\n');
    }

    /// Waits for the published job deterministically, then collects it.
    fn settle(self: *TestApp) !void {
        const job = self.state.job.?;
        job.thread.?.join();
        job.thread = null;
        try Runtime(TestApp).tick(self);
    }

    fn presented(self: *const TestApp) bool {
        return self.state.interaction.id != null;
    }

    /// Answers the presented offer as a client would, then collects it.
    fn answer(self: *TestApp, choice: Choice) !void {
        const json = try std.fmt.allocPrint(self.alloc, "{{\"selected\":[\"{s}\"]}}", .{@tagName(choice)});
        defer self.alloc.free(json);
        var value = try std.json.parseFromSlice(std.json.Value, self.alloc, json, .{});
        defer value.deinit();
        try self.broker.respond(0, self.state.interaction.id.?, value.value);
        try Runtime(TestApp).tick(self);
    }

    fn offerJsonContains(self: *TestApp, needle: []const u8) !bool {
        const json = try self.broker.pendingJson(self.alloc);
        defer self.alloc.free(json);
        return std.mem.find(u8, json, needle) != null;
    }

    fn noticed(self: *const TestApp, needle: []const u8) bool {
        return std.mem.find(u8, self.notices.items, needle) != null;
    }
};

const TestRuntime = Runtime(TestApp);

test "update offer shows current and nightly hashes as an install/later/skip choice and later dismisses it" {
    var app = TestApp.init();
    defer app.deinit();
    try TestRuntime.startCheck(&app, .automatic);
    try app.settle();

    try std.testing.expect(app.presented());
    try std.testing.expect(try app.offerJsonContains("abcdef123456"));
    try std.testing.expect(try app.offerJsonContains(update.currentVersion()));
    for ([_][]const u8{ "\"install\"", "\"later\"", "\"skip\"" }) |id| try std.testing.expect(try app.offerJsonContains(id));
    const pending = try app.broker.pendingJson(app.alloc);
    defer app.alloc.free(pending);
    var parsed = try std.json.parseFromSlice(std.json.Value, app.alloc, pending, .{});
    defer parsed.deinit();
    const offer = parsed.value.array.items[0];
    const encode = @import("../host/encode.zig");
    for ([_]@import("../i18n/i18n.zig").Locale{ .en, .zh, .ja }, [_][]const u8{ "Later", "稍后", "後で" }) |locale, later| {
        const bytes = try encode.snapshot(app.alloc, offer, locale);
        defer app.alloc.free(bytes);
        var projected = try std.json.parseFromSlice(std.json.Value, app.alloc, bytes, .{});
        defer projected.deinit();
        const fields = projected.value.object;
        const title = fields.get("title").?.string;
        const prompt = fields.get("prompt").?.string;
        try std.testing.expect(!std.mem.eql(u8, title, prompt));
        try std.testing.expect(std.mem.find(u8, title, "abcdef123456") == null);
        try std.testing.expect(std.mem.find(u8, prompt, "abcdef123456") != null);
        try std.testing.expect(std.mem.find(u8, prompt, update.currentVersion()) != null);
        try std.testing.expectEqualStrings(later, fields.get("options").?.array.items[1].object.get("label").?.string);
    }
    const later = offer.object.get("options").?.array.items[1].object.get("label").?;
    const terminal = (try localized_text.renderJsonFor(app.alloc, later, .en, true)).?;
    defer app.alloc.free(terminal);
    try std.testing.expectEqualStrings("Later  (or esc)", terminal);

    try app.answer(.later);
    try std.testing.expect(app.state.offer == null);
    try std.testing.expect(!app.presented());
    try std.testing.expect(app.noticed("Update postponed."));
    try TestRuntime.tick(&app);
    try std.testing.expect(!app.presented());
    try std.testing.expect(app.state.job == null);
}

test "automatic update check stays silent for skipped, current, and failed checks and honors a disabled setting" {
    var app = TestApp.init();
    defer app.deinit();
    FakeCore.skipped = true;
    try TestRuntime.startCheck(&app, .automatic);
    try app.settle();
    FakeCore.skipped = false;
    FakeCore.available = false;
    try TestRuntime.startCheck(&app, .automatic);
    try app.settle();
    FakeCore.check_error = error.ReleaseRequestFailed;
    try TestRuntime.startCheck(&app, .automatic);
    try app.settle();

    try std.testing.expect(app.state.offer == null);
    try std.testing.expect(!app.presented());
    try std.testing.expectEqual(@as(usize, 0), app.broker.pendingCount());
    try std.testing.expectEqual(@as(usize, 0), app.notices.items.len);

    app.update_check = false;
    TestRuntime.startAutomatic(&app);
    try std.testing.expect(app.state.job == null);
}

test "manual update ignores a skipped version and reports current and failed checks" {
    var app = TestApp.init();
    defer app.deinit();
    FakeCore.skipped = true;
    try TestRuntime.command(&app);
    try std.testing.expect(app.noticed("Checking for reirin updates"));
    try app.settle();
    try std.testing.expect(app.state.offer != null);
    try std.testing.expect(app.presented());

    FakeCore.available = false;
    try TestRuntime.command(&app);
    try std.testing.expect(app.state.offer == null);
    try std.testing.expectEqual(@as(usize, 0), app.broker.pendingCount());
    try app.settle();
    try std.testing.expect(app.noticed(" is up to date."));

    FakeCore.check_error = error.ReleaseRequestFailed;
    try TestRuntime.command(&app);
    try app.settle();
    try std.testing.expect(app.noticed("Update check failed. Run /update to try again. Reason: ReleaseRequestFailed"));
}

test "update skip failure keeps the offer answerable until skip persists" {
    var app = TestApp.init();
    defer app.deinit();
    try TestRuntime.startCheck(&app, .automatic);
    try app.settle();

    FakeCore.skip_error = error.WouldBlock;
    try app.answer(.skip);
    try std.testing.expect(app.noticed("Could not save the skipped version: WouldBlock"));
    try std.testing.expect(!app.noticed("Skipped reirin"));
    // The same tick presents the retained offer again.
    try std.testing.expect(app.state.offer != null);
    try std.testing.expect(app.presented());

    FakeCore.skip_error = null;
    try app.answer(.skip);
    try std.testing.expect(app.noticed("Skipped reirin abcdef123456."));
    try std.testing.expect(app.state.offer == null);
    try std.testing.expect(!app.presented());
    try std.testing.expectEqual(@as(usize, 2), FakeCore.skip_calls);
}

test "update offer waits for other interactions before presenting and Esc postpones it" {
    var app = TestApp.init();
    defer app.deinit();
    var question = try std.json.parseFromSlice(std.json.Value, app.alloc, "{\"options\":[{\"id\":\"a\"}],\"multi\":false}", .{});
    defer question.deinit();
    const other = try app.broker.open(.{ .kind = .choice, .title = .{ .literal = "Question" }, .payload = question.value });
    try TestRuntime.startCheck(&app, .automatic);
    try app.settle();
    try std.testing.expect(app.state.offer != null);
    try std.testing.expect(!app.presented());
    try TestRuntime.tick(&app);
    try std.testing.expect(!app.presented());

    try app.broker.cancel(null, other);
    try TestRuntime.tick(&app);
    try std.testing.expect(app.presented());
    try std.testing.expect(try app.offerJsonContains("abcdef123456"));

    // Esc on the choice cancels the interaction, which postpones the offer.
    try app.broker.cancel(null, app.state.interaction.id.?);
    try TestRuntime.tick(&app);
    try std.testing.expect(app.noticed("Update postponed."));
    try std.testing.expect(app.state.offer == null);
    try std.testing.expect(!app.presented());
}

test "update install reports every stage and restart advice" {
    var app = TestApp.init();
    defer app.deinit();
    try TestRuntime.startCheck(&app, .automatic);
    try app.settle();

    try app.answer(.install);
    try std.testing.expect(app.state.offer == null);
    try std.testing.expect(!app.presented());
    try TestRuntime.command(&app);
    try std.testing.expect(app.noticed("already being installed"));
    try app.settle();

    const expected = [_][]const u8{
        "Downloading reirin abcdef123456",
        "Verifying the download",
        "Extracting the update",
        "Replacing the installed reirin",
        "Updated reirin to abcdef123456. Restart reirin to use the new version.",
    };
    var cursor: usize = 0;
    for (expected) |needle| {
        const at = std.mem.find(u8, app.notices.items[cursor..], needle) orelse return error.TestExpectedEqual;
        cursor += at + needle.len;
    }
    try std.testing.expect(app.state.job == null);
}

test "update install failure maps recovery and rollback errors without claiming success" {
    var app = TestApp.init();
    defer app.deinit();
    try TestRuntime.startCheck(&app, .automatic);
    try app.settle();
    FakeCore.install_error = error.RecoveryRequired;
    try app.answer(.install);
    try app.settle();
    try std.testing.expect(app.noticed("A previous reirin update did not finish"));
    try std.testing.expect(!app.noticed("Updated reirin"));

    const alloc = std.testing.allocator;
    const cases = [_]struct { err: anyerror, kind: FailureKind, needle: []const u8 }{
        .{ .err = error.RollbackFailed, .kind = .install, .needle = "Update rollback failed." },
        .{ .err = error.UpdateInProgress, .kind = .install, .needle = "already being installed" },
        .{ .err = error.ChecksumMismatch, .kind = .install, .needle = "checksum verification" },
        .{ .err = error.AccessDenied, .kind = .install, .needle = "Permission denied" },
        .{ .err = error.UnsupportedPlatform, .kind = .check, .needle = "not supported on this platform" },
        .{ .err = error.Timeout, .kind = .install, .needle = "Update failed. Run /update to try again. Reason: Timeout" },
        .{ .err = error.Timeout, .kind = .check, .needle = "Update check failed. Run /update to try again. Reason: Timeout" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const text = try (try failureText(arena.allocator(), case.kind, case.err)).render(arena.allocator(), .en);
        try std.testing.expect(std.mem.find(u8, text, case.needle) != null);
    }
}

test "update offer is advisory and gives way to a later question until it closes" {
    var app = TestApp.init();
    defer app.deinit();
    try TestRuntime.startCheck(&app, .automatic);
    try app.settle();
    try std.testing.expect(app.presented());
    // Nothing waits on the offer: it keeps no session, daemon or admission busy.
    try std.testing.expectEqual(@as(usize, 0), app.broker.pendingCount());
    try std.testing.expect(!app.broker.hasSessionDecision());

    var question = try std.json.parseFromSlice(std.json.Value, app.alloc, "{\"options\":[{\"id\":\"a\"}],\"multi\":false}", .{});
    defer question.deinit();
    const other = try app.broker.open(.{ .kind = .choice, .title = .{ .literal = "Question" }, .payload = question.value });
    try TestRuntime.tick(&app);
    try std.testing.expect(!app.presented());
    try std.testing.expect(app.state.offer != null);
    try std.testing.expect(!app.noticed("Update postponed."));

    try app.broker.cancel(null, other);
    try TestRuntime.tick(&app);
    try std.testing.expect(app.presented());
    try std.testing.expect(try app.offerJsonContains("abcdef123456"));
}
