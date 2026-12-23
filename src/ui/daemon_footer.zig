//! Footer projection for the daemon-backed terminal client. Every product value
//! comes from the attached session snapshot: status phase and host elapsed
//! time, status segments, config, queued prompts, activity, children, and
//! background roots. Nothing is forecast, estimated, or looked up locally.
//! The full-access warning's 4000 ms visible-time clock is client-local; its
//! persistence belongs to the host and is requested through the App.
const std = @import("std");
const io_mod = @import("../core/shared/io.zig");
const types = @import("../core/shared/types.zig");
const i18n = @import("../core/i18n/i18n.zig");
const output_messages = @import("../core/i18n/messages/output.zig");
const activity_status = @import("../core/output/activity_status.zig");
const activity_runtime = @import("../core/output/activity_runtime.zig");
const worker_status = @import("../core/output/worker_status.zig");
const compaction_activity = @import("../core/output/compaction_activity.zig");
const ui_projection = @import("../core/terminal/ui_projection.zig");
const full_access_warning = @import("../core/app/full_access_warning.zig");
const render_input = @import("footer/render_input.zig");
const status_band = @import("footer/status_band_presentation.zig");
const ui_render = @import("render.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const shell_runtime = @import("shell_runtime.zig");
const event_loop = @import("event_loop.zig");

const Value = std.json.Value;
const Allocator = std.mem.Allocator;

/// Frozen with the shared TUI smoke; shown above the composer while a client
/// that attached once is disconnected or not yet re-attached.
pub fn reconnect_banner_text(locale: i18n.Locale) []const u8 {
    return switch (locale) {
        .en => "Reconnecting to the reirin daemon. Your draft is kept.",
        .zh => "正在重新连接 reirin 守护进程，草稿已保留。",
        .ja => "reirin デーモンに再接続しています。下書きは保持されています。",
    };
}

/// Shown above the composer when the daemon stopped gracefully and
/// auto-reconnect is paused until the user requests reconnection.
pub fn stopped_banner_text(locale: i18n.Locale) []const u8 {
    return switch (locale) {
        .en => "Daemon stopped · Press Enter to reconnect",
        .zh => "守护进程已停止 · 按 Enter 重新连接",
        .ja => "デーモンは停止しました · Enter で再接続",
    };
}

/// Shown above the composer while a connected client is switching to another
/// session (for example via `/resume`, `/new`, or `/fork`) and waiting for its
/// snapshot to load.
pub fn loading_session_banner_text(locale: i18n.Locale) []const u8 {
    return switch (locale) {
        .en => "Loading session…",
        .zh => "正在加载会话…",
        .ja => "セッションを読み込んでいます…",
    };
}

/// Shown above the composer when the first connection never succeeded,
/// with the failure's cause; the composer keeps the draft meanwhile.
pub fn unreachable_banner_text(scratch: Allocator, locale: i18n.Locale, err: anyerror) ![]const u8 {
    const cause = connection_failure_cause(locale, err);
    return switch (locale) {
        .en => std.fmt.allocPrint(scratch, "Cannot reach the reirin daemon: {s}. Draft kept.", .{cause}),
        .zh => std.fmt.allocPrint(scratch, "无法连接 reirin 守护进程：{s}。草稿已保留。", .{cause}),
        .ja => std.fmt.allocPrint(scratch, "reirin デーモンに接続できません: {s}。下書きは保持されています。", .{cause}),
    };
}

fn is_actionable_connection_error(err: anyerror) bool {
    return switch (err) {
        error.DaemonVersionMismatch,
        error.PermissionDenied,
        error.AccessDenied,
        error.DaemonDirectoryUnsafe,
        error.DaemonEndpointUnsafe,
        error.DaemonConnectTimeout,
        error.DaemonInitializeTimeout,
        error.DaemonResponseTimeout,
        => true,
        else => false,
    };
}

fn connection_failure_cause(locale: i18n.Locale, err: anyerror) []const u8 {
    return switch (err) {
        error.DaemonVersionMismatch => switch (locale) {
            .en => "protocol version differs, restart it when idle",
            .zh => "协议版本不同，请在空闲时重启",
            .ja => "プロトコルが異なります。アイドル時に再起動してください",
        },
        error.DaemonDirectoryUnsafe, error.DaemonEndpointUnsafe => switch (locale) {
            .en => "unsafe runtime directory",
            .zh => "运行目录不安全",
            .ja => "ランタイムディレクトリが安全ではありません",
        },
        error.AccessDenied, error.PermissionDenied => switch (locale) {
            .en => "permission denied",
            .zh => "权限被拒绝",
            .ja => "アクセスが拒否されました",
        },
        else => @errorName(err),
    };
}

/// Transient compaction feedback from a `notice` event with code `compact`.
/// Informational and warning outcomes expire like the old no-op/busy
/// feedback; errors and cancellations stay until dismissed or new work starts.
const compaction_notice_visible_ms: i64 = 1500;

const CompactionNotice = struct {
    text: []u8,
    tone: activity_runtime.ActivityProjection.Tone,
    expires_at_ms: ?i64,
    progress: bool = false,
};

/// Host elapsed counters are sampled when an event is published. Anchoring
/// each value at the instant it was first observed lets the local clock keep
/// counting between status events without estimating anything.
const ElapsedAnchor = struct {
    elapsed_ms: u64 = 0,
    observed_ms: i64 = 0,

    fn started_ms(self: ElapsedAnchor) i64 {
        return self.observed_ms -| @as(i64, @intCast(@min(self.elapsed_ms, std.math.maxInt(i64))));
    }
};

const ActivityAnchor = struct {
    id: []u8,
    anchor: ElapsedAnchor,
};

const RecoveryCountdown = struct {
    published_at_ms: i64,
    retry_after_ms: u64,
    observed_ms: i64,
};

pub const State = struct {
    /// Per-frame storage for every slice the returned context borrows.
    frame: std.heap.ArenaAllocator.State = .{},
    warning: full_access_warning.Warning = .{},
    /// Whether the last observed config satisfied the arming condition;
    /// arming happens only on its false-to-true transition.
    warning_condition: bool = false,
    /// The App's acknowledgement is requested at most once per footer state.
    /// The App additionally guards the request once per process.
    acknowledgement_requested: bool = false,
    /// Set after the first successful attach; the reconnect banner never
    /// shows before the client has connected once.
    attached_once: bool = false,
    status_anchor: ?ElapsedAnchor = null,
    status_clock_paused: bool = false,
    /// The turn/compaction clock must tick even with animations disabled.
    status_refresh_ms: ?i64 = null,
    activity_anchors: std.ArrayList(ActivityAnchor) = .empty,
    /// Host `status.services[]` elapsed counters, by `ServiceKind`.
    service_anchors: [std.meta.fields(ServiceKind).len]?ElapsedAnchor = @splat(null),
    /// Wall-clock instant the composed activity band's elapsed counters next
    /// change; null while the band shows none.
    band_refresh_ms: ?i64 = null,
    recovery_countdown: ?RecoveryCountdown = null,
    recovery_refresh_ms: ?i64 = null,
    compaction_notice: ?CompactionNotice = null,

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.frame.promote(alloc).deinit();
        for (self.activity_anchors.items) |entry| alloc.free(entry.id);
        self.activity_anchors.deinit(alloc);
        if (self.compaction_notice) |notice| alloc.free(notice.text);
        self.* = .{};
    }
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const Input = @import("daemon_input.zig").Runtime(App);
        const Surfaces = @import("daemon_surfaces.zig").Runtime(App);

        fn state(app: *App) *State {
            return &app.render.footer;
        }

        /// The normal footer context for one frame attempt. Slices borrow the
        /// footer state and the session snapshot until the next `context`
        /// call or store mutation.
        pub fn context(app: *App) !render_input.RenderContext {
            return context_at(app, io_mod.milliTimestamp(), full_access_warning.monotonicMillis());
        }

        /// Records a frame attempt. Only a committed frame advances the
        /// warning clock; the first committed frame that showed the warning
        /// requests the host acknowledgement once.
        pub fn after_commit(app: *App, committed: bool, warning_visible: bool) !void {
            return after_commit_at(app, committed, warning_visible, full_access_warning.monotonicMillis());
        }

        /// Wakes the loop for warning expiry and compaction feedback expiry.
        pub fn schedule_wake(app: *App, schedule: *event_loop.WakeSchedule) void {
            schedule_wake_at(app, schedule, io_mod.milliTimestamp(), full_access_warning.monotonicMillis());
        }

        /// Shows a `compact` notice as transient footer feedback instead of a
        /// transcript entry.
        pub fn compaction_notice(app: *App, level: []const u8, text: []const u8) !void {
            return compaction_notice_at(app, level, text, io_mod.milliTimestamp());
        }

        pub fn compaction_progress(app: *App, text: []const u8) !void {
            try compaction_notice(app, "info", text);
            state(app).compaction_notice.?.progress = true;
        }

        /// Consumes Esc only when local compaction feedback is visible. This
        /// never cancels the authoritative compaction operation or root turn.
        pub fn dismiss_compaction_notice(app: *App) bool {
            if (state(app).compaction_notice == null) return false;
            clear_compaction_notice(app);
            app.shell.render_requests.request(.footer);
            return true;
        }

        pub fn compaction_status_changed(app: *App) void {
            const notice = state(app).compaction_notice orelse return;
            if (!notice.progress) return;
            clear_compaction_notice(app);
            app.shell.render_requests.request(.footer);
        }

        fn compaction_notice_at(app: *App, level: []const u8, text: []const u8, now_ms: i64) !void {
            const self = state(app);
            const owned = try app.alloc.dupe(u8, text);
            if (self.compaction_notice) |previous| app.alloc.free(previous.text);
            const persistent = std.mem.eql(u8, level, "error") or std.mem.eql(u8, level, "cancel");
            self.compaction_notice = .{
                .text = owned,
                .tone = if (std.mem.eql(u8, level, "error")) .danger else if (std.mem.eql(u8, level, "warning")) .warning else .neutral,
                .expires_at_ms = if (persistent) null else now_ms +| compaction_notice_visible_ms,
            };
            app.shell.render_requests.request(.footer);
        }

        fn after_commit_at(app: *App, committed: bool, warning_visible: bool, monotonic_ms: i64) !void {
            if (!committed) return;
            const self = state(app);
            const was_active = self.warning.active;
            self.warning.frameCommitted(monotonic_ms, warning_visible);
            if (!was_active or !warning_visible or self.acknowledgement_requested) return;
            self.acknowledgement_requested = true;
            try app.acknowledge_full_access();
        }

        fn schedule_wake_at(app: *App, schedule: *event_loop.WakeSchedule, now_ms: i64, monotonic_ms: i64) void {
            const self = state(app);
            refresh_warning(app);
            if (self.warning.tick(monotonic_ms)) {
                app.shell.render_requests.request(.footer);
                schedule.wakeNow();
            } else if (self.warning.expiryDeadlineMs()) |deadline| {
                schedule.dueAt(deadline, monotonic_ms);
            }
            if (self.compaction_notice) |notice| {
                if (notice.expires_at_ms) |expiry| {
                    if (now_ms >= expiry) {
                        clear_compaction_notice(app);
                        app.shell.render_requests.request(.footer);
                        schedule.wakeNow();
                    } else schedule.dueAt(expiry, now_ms);
                }
            }
            // Host-backed clocks tick even when no animation repaints them.
            for ([_]?i64{ self.status_refresh_ms, self.band_refresh_ms, self.recovery_refresh_ms }) |deadline| {
                if (deadline) |refresh| {
                    if (now_ms >= refresh) {
                        app.shell.render_requests.request(.footer);
                        schedule.wakeNow();
                    } else schedule.dueAt(refresh, now_ms);
                }
            }
        }

        fn clear_compaction_notice(app: *App) void {
            const self = state(app);
            if (self.compaction_notice) |notice| app.alloc.free(notice.text);
            self.compaction_notice = null;
        }

        /// Arms only when the wire says full access and an acknowledgement
        /// that is exactly `false`. A later `true` never cuts an armed
        /// warning short; leaving full access clears it.
        fn refresh_warning(app: *App) void {
            const self = state(app);
            const config = field(app.snapshot() orelse return, "config") orelse return;
            const full_access = if (string(field(config, "permission_mode"))) |mode| std.mem.eql(u8, mode, types.PermissionMode.full_access.id()) else false;
            if (!full_access) {
                self.warning.clear();
                self.warning_condition = false;
                return;
            }
            const unacknowledged = if (field(config, "full_access_acknowledged")) |value| value == .bool and !value.bool else false;
            if (unacknowledged and !self.warning_condition) self.warning.arm();
            self.warning_condition = unacknowledged;
        }

        fn context_at(app: *App, now_ms: i64, monotonic_ms: i64) !render_input.RenderContext {
            const self = state(app);
            var arena = self.frame.promote(app.alloc);
            _ = arena.reset(.{ .retain_with_limit = 64 * 1024 });
            defer self.frame = arena.state;
            const scratch = arena.allocator();

            refresh_warning(app);
            if (self.warning.tick(monotonic_ms)) app.shell.render_requests.request(.footer);
            if (app.attached) self.attached_once = true;

            const snapshot = app.snapshot();
            const config = if (snapshot) |value| field(value, "config") else null;
            const status = if (snapshot) |value| field(value, "status") else null;
            const locale = app.locale;
            const phase = if (status) |value| string(field(value, "phase")) orelse "idle" else "idle";
            const idle = std.mem.eql(u8, phase, "idle");
            const compacting = std.mem.eql(u8, phase, "compacting");

            if (self.compaction_notice) |notice| {
                const expired = if (notice.expires_at_ms) |expiry| now_ms >= expiry else false;
                if (expired or (!idle and !compacting)) clear_compaction_notice(app);
            }

            var stream = visible_stream(app, status, phase, now_ms);
            if (std.mem.eql(u8, phase, "waiting")) if (snapshot) |value| {
                if (field(value, "activity")) |activity| if (activity == .array) for (activity.array.items) |item| {
                    if (std.mem.eql(u8, string(field(item, "kind")) orelse "", "child_wait")) {
                        stream.phase = .waiting_for_subagent;
                        break;
                    }
                };
            };
            const model = if (config) |value| string(field(value, "model")) orelse "" else "";
            const effort: types.ReasoningEffort = if (config) |value| if (string(field(value, "effort"))) |raw| types.ReasoningEffort.parse(raw) orelse .auto else .auto else .auto;
            const warning_active = self.warning.active;
            sync_service_status(&app.shell, status);

            const queued = try with_unadmitted(app, scratch, try queued_messages(scratch, snapshot));

            var ctx: render_input.RenderContext = .{
                .stream = stream,
                .compaction = if (compacting) compaction_snapshot(status.?, stream, locale) else .{},
                .pending_prompt_activity = idle and app.submit_inflight != null,
                .pending_prompt_auth = if (comptime @hasDecl(App, "awaiting_auth")) app.awaiting_auth() else false,
                .completed_assistant_presentation_tail = app.pacer.hasCompletedAssistantPresentationTail(),
                .writing_response = app.pacer.hasPending(),
                // The daemon owns credentials; its config says whether the
                // selected provider has one, as main's footer login hint does.
                .has_api_key = if (config) |value| boolean(field(value, "credential_ready")) orelse true else true,
                .model = model,
                .locale = locale,
                .pending_images = app.pending_images.items,
                .permission_mode = if (config) |value| if (string(field(value, "permission_mode"))) |raw| types.PermissionMode.parse(raw) orelse .ask else .ask else .ask,
                .steering_messages = queued.steering,
                .follow_up_messages = queued.follow_up,
                // An intrinsic Fast alias is always fast, as in main's footer.
                .fast_indicator_active = model_capabilities.capabilitiesForModel(model).intrinsic_fast or
                    if (config) |value| boolean(field(value, "fast_mode")) orelse false else false,
                .effort = effort,
                .model_supports_effort = !effort.isDefault(),
                .now_ms = now_ms,
                .danger_status = if (warning_active) i18n.permissions.text(locale, .full_access_status_detail) else "",
                .danger_status_compact = if (warning_active) i18n.permissions.text(locale, .full_access_status_compact) else "",
                .statusline = try statusline_items(scratch, status, locale),
                .activity = shell_runtime.activityProjection(&app.shell),
                .background = background_status(snapshot),
                .input = &app.input_runtime,
            };
            const recovery = try recovery_projection(self, scratch, status, locale, now_ms);
            if (recovery != .none) ctx.activity = recovery;
            if (self.compaction_notice) |notice| {
                ctx.activity = .{ .turn_thinking = .{ .label = notice.text, .tone = notice.tone } };
            }
            ctx.turn_status = turn_status(app, scratch, snapshot, phase, locale, stream);
            ctx.progress_panel_rows = try banner_rows(app, scratch, snapshot, locale, now_ms, monotonic_ms, &ctx.turn_status);
            ctx.composer_visible = Surfaces.composer_visible(app);
            Input.fill_footer(app, &ctx);
            Surfaces.fill_footer(app, &ctx);
            quiet_cancelling_footer(&ctx, phase);
            return ctx;
        }

        /// Rows above the composer owned by the footer: the live activity
        /// band, then the reconnect banner directly above the composer. The
        /// renderer prepends its Ctrl+G progress panel rows.
        /// The band may name the turn's current activity (a wait on listed
        /// children); it then replaces the turn status row's phase.
        fn banner_rows(app: *App, scratch: Allocator, snapshot: ?Value, locale: i18n.Locale, now_ms: i64, monotonic_ms: i64, turn: *activity_status.TurnStatus) ![]const []const u8 {
            const self = state(app);
            var rows: std.ArrayList([]const u8) = .empty;
            self.band_refresh_ms = null;
            const decision_open = app.surfaces.approval_prompt.isActive() or app.surfaces.question_prompt.isActive();
            const band_snapshot = try activity_band(app, scratch, snapshot, now_ms);
            if (!decision_open) {
                const band = try status_band.compose(scratch, &band_snapshot, .{
                    .width = app.shell.layout.cols,
                    .now_ms = now_ms,
                    .sample = app.shell.render_requests.sampleAt(monotonic_ms),
                    .locale = locale,
                    .max_rows = @min(status_band.max_rows, app.shell.layout.rows / 3),
                });
                try rows.appendSlice(scratch, band.lines.items);
                if (band.turn_activity) |activity| turn.activity = activity;
                if (band.clock_origin_ms) |origin| {
                    self.band_refresh_ms = next_clock_refresh(origin, now_ms);
                }
            }
            if (daemon_stopped(app)) {
                try rows.append(scratch, try std.mem.concat(scratch, u8, &.{ ui_render.warning_style, stopped_banner_text(locale), ui_render.reset_style }));
            } else if (loading_session(app)) {
                try rows.append(scratch, try std.mem.concat(scratch, u8, &.{ ui_render.statusline_style, loading_session_banner_text(locale), ui_render.reset_style }));
            } else if (reconnecting(app)) {
                try rows.append(scratch, try std.mem.concat(scratch, u8, &.{ ui_render.statusline_style, reconnect_banner_text(locale), ui_render.reset_style }));
            } else if (comptime @hasField(App, "connection_error")) if (!app.attached) if (app.connection_error) |err| {
                // Never attached, or failed with an actionable cause after attach: say why instead of hiding it.
                try rows.append(scratch, try std.mem.concat(scratch, u8, &.{ ui_render.warning_style, try unreachable_banner_text(scratch, locale, err), ui_render.reset_style }));
            };
            return rows.items;
        }

        /// Wire `activity[]` as band entries: tool rows `title target` and
        /// subagent rows with host steps, tokens, cost, and last sentence.
        /// Elapsed counters continue from each entry's host `elapsed_ms`.
        fn activity_band(app: *App, scratch: Allocator, snapshot: ?Value, now_ms: i64) !status_band.Snapshot {
            const activity = if (snapshot) |value| field(value, "activity") else null;
            const items: []const Value = if (activity) |value| if (value == .array) value.array.items else &.{} else &.{};
            prune_anchors(app, items);
            var tools: std.ArrayList(status_band.ToolEntry) = .empty;
            var child_waits: std.ArrayList(status_band.ToolEntry) = .empty;
            var subagents: std.ArrayList(status_band.SubagentEntry) = .empty;
            for (items, 0..) |item, index| {
                const id = string(field(item, "id")) orelse continue;
                const kind = string(field(item, "kind")) orelse continue;
                const started_ms = try anchor_started(app, id, unsigned(field(item, "elapsed_ms")) orelse continue, now_ms);
                const title = string(field(item, "title")) orelse "";
                const target = string(field(item, "target"));
                const order: u32 = @intCast(@min(index, std.math.maxInt(u32)));
                if (std.mem.eql(u8, kind, "subagent")) {
                    const child_phase = if (string(field(item, "phase"))) |value| std.meta.stringToEnum(@FieldType(types.SubagentLiveStatus, "phase"), value) orelse .running else .running;
                    if (child_phase == .finished) continue;
                    const status = try scratch.create(types.SubagentLiveStatus);
                    status.* = .{ .phase = child_phase, .steps = unsigned(field(item, "steps")) orelse 0, .failed_steps = unsigned(field(item, "failed_steps")) orelse 0, .tokens = unsigned(field(item, "tokens")), .cost_usd = number(field(item, "cost")) };
                    status.name_len = copy_bounded(&status.name_buf, title);
                    status.activity_len = copy_bounded(&status.activity_buf, target orelse "");
                    status.output_len = copy_bounded(&status.output_buf, string(field(item, "last_sentence")) orelse "");
                    try subagents.append(scratch, .{ .status = status, .started_ms = started_ms, .order = order });
                } else if (std.mem.eql(u8, kind, "tool") or std.mem.eql(u8, kind, "child_wait")) {
                    const phrase = if (target) |value| if (value.len > 0) try std.mem.concat(scratch, u8, &.{ title, " ", value }) else title else title;
                    if (phrase.len == 0) continue;
                    const entry: status_band.ToolEntry = .{ .phrase = phrase, .started_ms = started_ms, .order = order };
                    // A `subagent` wait call: the turn status row names the
                    // wait while its children are listed in the band.
                    try (if (std.mem.eql(u8, kind, "child_wait")) &child_waits else &tools).append(scratch, entry);
                }
            }
            var band: status_band.Snapshot = .{ .tools = tools.items, .child_waits = child_waits.items, .subagents = subagents.items };
            if (snapshot) |value| apply_services(&band, field(value, "status"), &state(app).service_anchors, now_ms);
            return band;
        }

        fn anchor_started(app: *App, id: []const u8, elapsed_ms: u64, now_ms: i64) !i64 {
            const self = state(app);
            for (self.activity_anchors.items) |*entry| {
                if (!std.mem.eql(u8, entry.id, id)) continue;
                if (entry.anchor.elapsed_ms != elapsed_ms) entry.anchor = .{ .elapsed_ms = elapsed_ms, .observed_ms = now_ms };
                return entry.anchor.started_ms();
            }
            const owned = try app.alloc.dupe(u8, id);
            errdefer app.alloc.free(owned);
            const anchor: ElapsedAnchor = .{ .elapsed_ms = elapsed_ms, .observed_ms = now_ms };
            try self.activity_anchors.append(app.alloc, .{ .id = owned, .anchor = anchor });
            return anchor.started_ms();
        }

        fn prune_anchors(app: *App, items: []const Value) void {
            const self = state(app);
            var index: usize = 0;
            while (index < self.activity_anchors.items.len) {
                const id = self.activity_anchors.items[index].id;
                const present = for (items) |item| {
                    if (string(field(item, "id"))) |item_id| if (std.mem.eql(u8, item_id, id)) break true;
                } else false;
                if (present) {
                    index += 1;
                    continue;
                }
                app.alloc.free(id);
                _ = self.activity_anchors.swapRemove(index);
            }
        }

        fn daemon_stopped(app: *const App) bool {
            return if (comptime @hasField(App, "connection_state")) app.connection_state == .stopped else false;
        }

        fn loading_session(app: *const App) bool {
            if (comptime !@hasField(App, "connection_state") or !@hasField(App, "attach_changes_session") or !@hasField(App, "attach_inflight")) return false;
            return app.connection_state == .connected and !app.attached and app.attach_changes_session and app.attach_inflight != null;
        }

        fn actionable_connection_error(app: *const App) ?anyerror {
            if (comptime !@hasField(App, "connection_error") or !@hasField(App, "connection_state")) return null;
            if (daemon_stopped(app) or app.attached or app.connection_state == .connected) return null;
            const err = app.connection_error orelse return null;
            return if (is_actionable_connection_error(err)) err else null;
        }

        fn reconnecting(app: *App) bool {
            if (daemon_stopped(app) or loading_session(app)) return false;
            if (actionable_connection_error(app) != null) return false;
            if (!state(app).attached_once) return false;
            return !app.attached or app.connection_state != .connected;
        }

        fn visible_stream(app: *App, status: ?Value, phase: []const u8, now_ms: i64) types.StreamState {
            const self = state(app);
            var stream = app.stream;
            const active = !std.mem.eql(u8, phase, "idle") and !std.mem.eql(u8, phase, "compacting") and !std.mem.eql(u8, phase, "cancelling");
            stream.active = active;
            stream.phase = turn_phase(phase);
            stream.waiting_since_ms = 0;
            stream.turn_started_ms = 0;
            // `waiting` also covers waiting for a child. Only the host's
            // explicit clock flag denotes excluded human-interaction time.
            const paused = if (status) |value| !(boolean(field(value, "elapsed_running")) orelse true) else false;
            const clock_visible = active or std.mem.eql(u8, phase, "compacting");
            const elapsed = if (clock_visible) if (status) |value| unsigned(field(value, "elapsed_ms")) else null else null;
            self.status_refresh_ms = null;
            if (elapsed) |ms| {
                const anchor = if (self.status_anchor) |current| if (current.elapsed_ms == ms and self.status_clock_paused == paused) current else ElapsedAnchor{ .elapsed_ms = ms, .observed_ms = now_ms } else ElapsedAnchor{ .elapsed_ms = ms, .observed_ms = now_ms };
                self.status_anchor = anchor;
                stream.turn_started_ms = @max(anchor.started_ms(), 1);
                // Freeze at the exact host sample, not the last local tick.
                if (paused) {
                    stream.waiting_since_ms = @max(anchor.observed_ms, 1);
                } else self.status_refresh_ms = next_clock_refresh(stream.turn_started_ms, now_ms);
            } else {
                self.status_anchor = null;
            }
            self.status_clock_paused = paused;
            if (!stream.active) {
                if (app.pacer.completedAssistantPresentationTokenProgress()) |progress| stream.token_progress = progress;
            }
            return stream;
        }

        fn turn_status(app: *App, scratch: Allocator, snapshot: ?Value, phase: []const u8, locale: i18n.Locale, stream: types.StreamState) activity_status.TurnStatus {
            var status: activity_status.TurnStatus = .{ .locale = locale };
            if (!stream.active) return status;
            if (app.shell.codeActionStatus(scratch)) |activity| status.activity = activity;
            status.planning = std.mem.eql(u8, phase, "planning");
            status.step = progress_step(snapshot);
            return status;
        }
    };
}

fn quiet_cancelling_footer(ctx: *render_input.RenderContext, phase: []const u8) void {
    if (!std.mem.eql(u8, phase, "cancelling")) return;
    ctx.activity = .none;
    ctx.writing_response = false;
    ctx.completed_assistant_presentation_tail = false;
    ctx.turn_status = .{ .locale = ctx.locale };
    ctx.esc_interrupt_armed = false;
}

fn recovery_projection(self: *State, scratch: Allocator, status: ?Value, locale: i18n.Locale, now_ms: i64) !activity_runtime.ActivityProjection {
    self.recovery_refresh_ms = null;
    const wire = if (status) |value| field(value, "route_recovery") else null;
    const kind = if (wire) |value| if (string(field(value, "kind"))) |raw| std.meta.stringToEnum(types.RouteRecoveryStatus.Kind, raw) else null else null;
    if (kind == null) {
        self.recovery_countdown = null;
        if (status) |value| if (string(field(value, "api_status"))) |label| {
            return .{ .turn_thinking = .{ .label = try std.mem.concat(scratch, u8, &.{ "⚠ ", label }), .tone = .danger } };
        };
        return .none;
    }
    const value = wire.?;
    var recovery: types.RouteRecoveryStatus = .{
        .kind = kind.?,
        .failed_attempt = @intCast(@min(unsigned(field(value, "failed_attempt")) orelse 0, std.math.maxInt(usize))),
        .succeeded_attempt = @intCast(@min(unsigned(field(value, "succeeded_attempt")) orelse 0, std.math.maxInt(usize))),
        .attempt_limit = @intCast(@min(unsigned(field(value, "attempt_limit")) orelse 0, std.math.maxInt(usize))),
        .cause = if (string(field(value, "cause"))) |raw| std.meta.stringToEnum(types.ModelRecoveryCause, raw) else null,
        .action = if (string(field(value, "action"))) |raw| std.meta.stringToEnum(types.ModelRecoveryAction, raw) else null,
        .required_action = if (string(field(value, "required_action"))) |raw| std.meta.stringToEnum(types.ModelRecoveryRequiredAction, raw) orelse .none else .none,
        .delay_seconds = unsigned(field(value, "delay_seconds")) orelse 0,
        .diagnostic = if (string(field(value, "diagnostic"))) |raw| types.ModelFailureDiagnostic.init(raw) else null,
    };
    if (unsigned(field(value, "retry_after_ms"))) |retry_after_ms| {
        const published_at_ms: i64 = @intCast(@min(unsigned(field(value, "published_at_ms")) orelse 0, std.math.maxInt(i64)));
        const anchor = if (self.recovery_countdown) |current|
            if (current.published_at_ms == published_at_ms and current.retry_after_ms == retry_after_ms) current else RecoveryCountdown{ .published_at_ms = published_at_ms, .retry_after_ms = retry_after_ms, .observed_ms = now_ms }
        else
            RecoveryCountdown{ .published_at_ms = published_at_ms, .retry_after_ms = retry_after_ms, .observed_ms = now_ms };
        self.recovery_countdown = anchor;
        const elapsed: u64 = @intCast(@max(now_ms -| anchor.observed_ms, 0));
        const remaining = retry_after_ms -| elapsed;
        recovery.delay_seconds = (remaining +| (std.time.ms_per_s - 1)) / std.time.ms_per_s;
        if (remaining > 0) self.recovery_refresh_ms = now_ms +| @as(i64, @intCast((remaining - 1) % std.time.ms_per_s + 1));
        // The shared gateway label distinguishes queued and in-flight attempts
        // by deadline presence. Normalize only this presentation copy, without
        // fabricating a cross-process monotonic timestamp.
        if (recovery.cause == .gateway_cutoff) recovery.failed_attempt +|= 1;
    } else self.recovery_countdown = null;
    var buf: [types.RouteRecoveryStatus.label_max_bytes + 128]u8 = undefined;
    return .{ .turn_thinking = .{
        .label = try scratch.dupe(u8, worker_status.format_status_label(&buf, recovery, locale)),
        .tone = switch (recovery.tone()) {
            .warning => .warning,
            .success => .success,
            .danger => .danger,
        },
    } };
}

fn next_clock_refresh(origin_ms: i64, now_ms: i64) i64 {
    const elapsed = @max(now_ms -| origin_ms, 0);
    return origin_ms +| (@divTrunc(elapsed, std.time.ms_per_s) +| 1) *| std.time.ms_per_s;
}

fn turn_phase(phase: []const u8) types.TurnPhase {
    if (std.mem.eql(u8, phase, "answering")) return .generating;
    if (std.mem.eql(u8, phase, "running_tool") or std.mem.eql(u8, phase, "waiting")) return .running;
    return .thinking;
}

/// One-based active root step among the host's progress roots.
fn progress_step(snapshot: ?Value) ?activity_status.TurnStep {
    const progress = field(snapshot orelse return null, "progress") orelse return null;
    const nodes = field(progress, "nodes") orelse return null;
    if (nodes != .array) return null;
    var total: u16 = 0;
    var active: ?u16 = null;
    for (nodes.array.items) |node| {
        if (field(node, "parent")) |parent| if (parent != .null) continue;
        total +|= 1;
        if (active == null) if (string(field(node, "state"))) |node_state| {
            if (std.mem.eql(u8, node_state, "active")) active = total;
        };
    }
    if (total < 2) return null;
    return .{ .index = active orelse return null, .total = total };
}

/// A host compacting phase is presented through the existing compaction
/// activity row: the host label selects the stage after its catalog glyph is
/// stripped, and the row's clock counts from the host elapsed anchor.
fn compaction_snapshot(status: Value, stream: types.StreamState, locale: i18n.Locale) compaction_activity.Snapshot {
    const label = strip_glyph(string(field(status, "label")) orelse "");
    const preparing = strip_glyph(output_messages.text(locale, .activity_compaction_preparing));
    const stopping = strip_glyph(output_messages.text(locale, .activity_compaction_stopping));
    const phase_preparing = std.mem.eql(u8, label, preparing);
    const phase_stopping = std.mem.eql(u8, label, stopping);
    return .{
        .revision = 1,
        .operation = .{
            .id = @enumFromInt(1),
            .turn_id = null,
            // Manual origin makes the row read the operation's own clock.
            .origin = .manual,
            .phase = if (phase_preparing) .preparing else if (phase_stopping) .{ .stopping = .summary } else .{ .running = .summary },
            .started_at_ms = stream.turn_started_ms,
        },
    };
}

fn strip_glyph(label: []const u8) []const u8 {
    const glyph = "• ";
    return if (std.mem.startsWith(u8, label, glyph)) label[glyph.len..] else label;
}

const QueuedMessages = struct {
    steering: []const []const u8 = &.{},
    follow_up: []const []const u8 = &.{},
};

/// Host user blocks still queued render in the footer pending groups, oldest
/// first, until the host clears `queued`.
fn queued_messages(scratch: Allocator, snapshot: ?Value) !QueuedMessages {
    const blocks = field(snapshot orelse return .{}, "blocks") orelse return .{};
    if (blocks != .array) return .{};
    var steering: std.ArrayList([]const u8) = .empty;
    var follow_up: std.ArrayList([]const u8) = .empty;
    for (blocks.array.items) |block| {
        const kind = string(field(block, "kind")) orelse continue;
        if (!std.mem.eql(u8, kind, "user")) continue;
        const queued = string(field(block, "queued")) orelse continue;
        const text = string(field(block, "text")) orelse "";
        if (std.mem.eql(u8, queued, "steer")) {
            try steering.append(scratch, text);
        } else if (std.mem.eql(u8, queued, "follow_up")) {
            try follow_up.append(scratch, text);
        }
    }
    return .{ .steering = steering.items, .follow_up = follow_up.items };
}

/// Steering and follow-ups the host has not admitted yet join the pending
/// groups at once, as main's footer showed them from the keypress. The intent
/// in flight is dropped once the host's queued block for it has arrived.
fn with_unadmitted(app: anytype, scratch: Allocator, admitted: QueuedMessages) !QueuedMessages {
    if (comptime !@hasField(@TypeOf(app.*), "intents")) return admitted;
    const state = &app.intents;
    var steering: std.ArrayList([]const u8) = .empty;
    var follow_up: std.ArrayList([]const u8) = .empty;
    try steering.appendSlice(scratch, admitted.steering);
    try follow_up.appendSlice(scratch, admitted.follow_up);
    for (state.queue.items[state.head..], state.head..) |intent, index| {
        const submission = switch (intent) {
            .submission => |value| value,
            .command, .visual_action => continue,
        };
        const list = switch (submission.mode) {
            .steer => &steering,
            .follow_up => &follow_up,
            .prompt, .background => continue,
        };
        const text = string(field(submission.draft.value, "text")) orelse "";
        const in_flight = if (state.active) |active| active.phase == .submit and index == state.head else false;
        if (in_flight and list.items.len > 0 and std.mem.eql(u8, list.items[list.items.len - 1], text)) continue;
        try list.append(scratch, text);
    }
    return .{ .steering = steering.items, .follow_up = follow_up.items };
}

/// Host status segments only; an absent segment hides its item.
fn statusline_items(scratch: Allocator, status: ?Value, locale: i18n.Locale) !ui_render.StatuslineItems {
    var items: ui_render.StatuslineItems = .{ .locale = locale };
    const segments = field(status orelse return items, "segments") orelse return items;
    if (segments != .object) return items;
    if (unsigned(field(segments, "context_used"))) |used| items.context_used = used;
    if (unsigned(field(segments, "context_size"))) |size| items.context_total = std.math.cast(u32, size) orelse std.math.maxInt(u32);
    if (string(field(segments, "workspace"))) |workspace| {
        const identity = split_workspace(workspace);
        items.workspace_label = try scratch.dupe(u8, identity.path);
        if (identity.branch) |branch| items.git_branch = try scratch.dupe(u8, branch);
    }
    return items;
}

fn sync_service_status(shell: anytype, status: ?Value) void {
    _ = shell;
    _ = status;
}

const WorkspaceIdentity = struct { path: []const u8, branch: ?[]const u8 = null };

/// The host workspace segment is `path` or `path (branch)`.
fn split_workspace(workspace: []const u8) WorkspaceIdentity {
    if (!std.mem.endsWith(u8, workspace, ")")) return .{ .path = workspace };
    const open = std.mem.findLast(u8, workspace, " (") orelse return .{ .path = workspace };
    const branch = workspace[open + 2 .. workspace.len - 1];
    if (open == 0 or branch.len == 0) return .{ .path = workspace };
    return .{ .path = workspace[0..open], .branch = branch };
}

/// Host `status.services[]` as the band's background-service rows. Each
/// clock origin is anchored where its host `elapsed_ms` was first observed,
/// so it keeps counting between status events. A settled review (`outcome`
/// set) and comic runs have no band row; comic pages report through notices.
fn apply_services(_: *status_band.Snapshot, _: ?Value, anchors: *[std.meta.fields(ServiceKind).len]?ElapsedAnchor, _: i64) void {
    for (anchors) |*slot| slot.* = null;
}

const ServiceKind = enum { review, plan, comic, retro };

fn count_services(_: *ui_projection.BackgroundStatus, _: ?Value) void {}

/// Background roots, running children and background services advertised
/// by the host.
fn background_status(snapshot: ?Value) ui_projection.BackgroundStatus {
    var status: ui_projection.BackgroundStatus = .{};
    const value = snapshot orelse return status;
    if (field(value, "background")) |background| if (background == .array) {
        for (background.array.items) |turn| {
            const turn_state = string(field(turn, "state")) orelse continue;
            if (std.mem.eql(u8, turn_state, "running") or std.mem.eql(u8, turn_state, "waiting")) status.root_turns += 1;
        }
    };
    if (field(value, "children")) |children| if (children == .array) {
        for (children.array.items) |child| {
            const child_state = string(field(child, "state")) orelse continue;
            if (std.mem.eql(u8, child_state, "running")) status.subagents += 1;
        }
    };
    count_services(&status, if (field(value, "status")) |host_status| field(host_status, "services") else null);
    status.count = status.root_turns + status.subagents + status.review + status.retro + status.plan;
    status.running = status.count > 0;
    return status;
}

fn field(value: Value, key: []const u8) ?Value {
    return if (value == .object) value.object.get(key) else null;
}

fn string(value: ?Value) ?[]const u8 {
    const present = value orelse return null;
    return if (present == .string) present.string else null;
}

fn boolean(value: ?Value) ?bool {
    const present = value orelse return null;
    return if (present == .bool) present.bool else null;
}

fn unsigned(value: ?Value) ?u64 {
    const present = value orelse return null;
    return switch (present) {
        .integer => |integer| if (integer >= 0) @intCast(integer) else null,
        else => null,
    };
}

fn number(value: ?Value) ?f64 {
    const present = value orelse return null;
    return switch (present) {
        .float => |float| if (std.math.isFinite(float) and float >= 0) float else null,
        .integer => |integer| if (integer >= 0) @floatFromInt(integer) else null,
        else => null,
    };
}

/// Copies at most `buf.len` bytes without splitting a UTF-8 sequence.
fn copy_bounded(buf: []u8, text: []const u8) u8 {
    var len = @min(text.len, buf.len, std.math.maxInt(u8));
    if (len < text.len) {
        while (len > 0 and (text[len] & 0xC0) == 0x80) len -= 1;
    }
    @memcpy(buf[0..len], text[0..len]);
    return @intCast(len);
}

const render_request = @import("render_request.zig");

const TestApp = struct {
    alloc: Allocator = std.testing.allocator,
    render: struct { footer: State = .{} } = .{},
    shell: struct {
        render_requests: render_request.RenderRequestState = .{},
    } = .{},
    stream: types.StreamState = .{},
    pacer: struct {
        pub fn completedAssistantPresentationTokenProgress(_: *const @This()) ?types.TurnTokenProgress {
            return null;
        }
    } = .{},
    parsed: ?std.json.Parsed(Value) = null,
    acknowledgements: usize = 0,
    acknowledgement_fails: bool = false,

    fn deinit(self: *TestApp) void {
        if (self.parsed) |*parsed| parsed.deinit();
        self.render.footer.deinit(self.alloc);
    }

    fn set_config(self: *TestApp, mode: []const u8, acknowledged: bool) !void {
        if (self.parsed) |*parsed| parsed.deinit();
        const json = try std.fmt.allocPrint(self.alloc, "{{\"config\":{{\"permission_mode\":\"{s}\",\"full_access_acknowledged\":{}}}}}", .{ mode, acknowledged });
        defer self.alloc.free(json);
        self.parsed = try std.json.parseFromSlice(Value, self.alloc, json, .{});
    }

    pub fn snapshot(self: *const TestApp) ?Value {
        return if (self.parsed) |parsed| parsed.value else null;
    }

    pub fn acknowledge_full_access(self: *TestApp) !void {
        self.acknowledgements += 1;
        if (self.acknowledgement_fails) return error.DaemonRequestFailed;
    }
};

fn test_parse(json: []const u8) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, std.testing.allocator, json, .{});
}

test "full access ack follows first committed warning frame" {
    const R = Runtime(TestApp);
    var app: TestApp = .{};
    defer app.deinit();
    try app.set_config("full-access", false);
    var schedule: event_loop.WakeSchedule = .{};
    R.schedule_wake_at(&app, &schedule, 0, 0);
    try std.testing.expect(app.render.footer.warning.active);

    // Receiving full access is not evidence the warning was displayed.
    try R.after_commit_at(&app, false, true, 50);
    try R.after_commit_at(&app, true, false, 100);
    try std.testing.expectEqual(@as(usize, 0), app.acknowledgements);

    try R.after_commit_at(&app, true, true, 200);
    try std.testing.expectEqual(@as(usize, 1), app.acknowledgements);
    try std.testing.expectEqual(@as(?i64, 200), app.render.footer.warning.visible_since_ms);
    try R.after_commit_at(&app, true, true, 300);
    try std.testing.expectEqual(@as(usize, 1), app.acknowledgements);

    // The host persisting the acknowledgement never cuts the armed window short.
    try app.set_config("full-access", true);
    schedule = .{};
    R.schedule_wake_at(&app, &schedule, 0, 4199);
    try std.testing.expect(app.render.footer.warning.active);
    try std.testing.expectEqual(@as(i32, 1), schedule.timeoutMs());
    schedule = .{};
    R.schedule_wake_at(&app, &schedule, 0, 4200);
    try std.testing.expect(!app.render.footer.warning.active);
    try std.testing.expect(schedule.immediate);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "failed full access ack attempted at most once per process" {
    const R = Runtime(TestApp);
    var app: TestApp = .{ .acknowledgement_fails = true };
    defer app.deinit();
    try app.set_config("full-access", false);
    var schedule: event_loop.WakeSchedule = .{};
    R.schedule_wake_at(&app, &schedule, 0, 0);
    try std.testing.expectError(error.DaemonRequestFailed, R.after_commit_at(&app, true, true, 100));
    try R.after_commit_at(&app, true, true, 200);
    try std.testing.expectEqual(@as(usize, 1), app.acknowledgements);
    try std.testing.expect(app.render.footer.warning.active);
}

test "full access warning arms only on wire false and counts visible time" {
    const R = Runtime(TestApp);
    var app: TestApp = .{};
    defer app.deinit();
    var schedule: event_loop.WakeSchedule = .{};
    for ([_]struct { mode: []const u8, acknowledged: bool }{
        .{ .mode = "ask", .acknowledged = false },
        .{ .mode = "auto", .acknowledged = false },
        .{ .mode = "full-access", .acknowledged = true },
    }) |case| {
        try app.set_config(case.mode, case.acknowledged);
        R.schedule_wake_at(&app, &schedule, 0, 0);
        try std.testing.expect(!app.render.footer.warning.active);
    }
    // A missing acknowledgement is not `false`.
    if (app.parsed) |*parsed| parsed.deinit();
    app.parsed = try test_parse("{\"config\":{\"permission_mode\":\"full-access\"}}");
    R.schedule_wake_at(&app, &schedule, 0, 0);
    try std.testing.expect(!app.render.footer.warning.active);

    try app.set_config("full-access", false);
    R.schedule_wake_at(&app, &schedule, 0, 0);
    try std.testing.expect(app.render.footer.warning.active);
    try R.after_commit_at(&app, true, true, 100);
    // Hidden frames pause the clock; uncommitted attempts change nothing.
    try R.after_commit_at(&app, true, false, 1100);
    try R.after_commit_at(&app, false, true, 2000);
    try std.testing.expectEqual(@as(i64, 3000), app.render.footer.warning.remaining_visible_ms);
    schedule = .{};
    R.schedule_wake_at(&app, &schedule, 0, 50_000);
    try std.testing.expect(app.render.footer.warning.active);
    try std.testing.expectEqual(@as(i32, -1), schedule.timeoutMs());
    try R.after_commit_at(&app, true, true, 60_000);
    schedule = .{};
    R.schedule_wake_at(&app, &schedule, 0, 62_999);
    try std.testing.expect(app.render.footer.warning.active);
    R.schedule_wake_at(&app, &schedule, 0, 63_000);
    try std.testing.expect(!app.render.footer.warning.active);
    // Expiry does not re-arm while the same unacknowledged config persists.
    R.schedule_wake_at(&app, &schedule, 0, 70_000);
    try std.testing.expect(!app.render.footer.warning.active);
    // Leaving full access clears; returning re-arms while still unacknowledged.
    try app.set_config("ask", false);
    R.schedule_wake_at(&app, &schedule, 0, 71_000);
    try app.set_config("full-access", false);
    R.schedule_wake_at(&app, &schedule, 0, 72_000);
    try std.testing.expect(app.render.footer.warning.active);
    try std.testing.expectEqual(full_access_warning.visible_ms, app.render.footer.warning.remaining_visible_ms);
}

test "compaction notice is transient footer feedback" {
    const R = Runtime(TestApp);
    var app: TestApp = .{};
    defer app.deinit();
    try R.compaction_notice_at(&app, "info", "No context to compact.", 1000);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    var schedule: event_loop.WakeSchedule = .{};
    R.schedule_wake_at(&app, &schedule, 1100, 0);
    try std.testing.expectEqual(@as(i32, 1400), schedule.timeoutMs());
    schedule = .{};
    R.schedule_wake_at(&app, &schedule, 2500, 0);
    try std.testing.expect(app.render.footer.compaction_notice == null);
    try std.testing.expect(schedule.immediate);

    try R.compaction_notice_at(&app, "info", "Preparing compaction", 3000);
    app.render.footer.compaction_notice.?.progress = true;
    R.compaction_status_changed(&app);
    try std.testing.expect(app.render.footer.compaction_notice == null);

    try R.compaction_notice_at(&app, "error", "Compaction failed. Try /compact again.", 0);
    try std.testing.expectEqual(activity_runtime.ActivityProjection.Tone.danger, app.render.footer.compaction_notice.?.tone);
    R.compaction_status_changed(&app);
    try std.testing.expect(app.render.footer.compaction_notice != null);
    schedule = .{};
    R.schedule_wake_at(&app, &schedule, 1_000_000, 0);
    try std.testing.expect(app.render.footer.compaction_notice != null);
    try std.testing.expectEqual(@as(i32, -1), schedule.timeoutMs());
}

test "statusline renders host segments and hides unknown values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var parsed = try test_parse(
        \\{"session":{"title":"fix the header parser"},"status":{"phase":"running_tool","label":"Reading","segments":{"context_used":43000,"context_size":1000000,"workspace":"/data/reirin-zig (main)"}}}
    );
    defer parsed.deinit();
    const items = try statusline_items(scratch, field(parsed.value, "status"), .en);
    try std.testing.expectEqual(@as(u64, 43_000), items.context_used);
    try std.testing.expectEqual(@as(?u32, 1_000_000), items.context_total);
    try std.testing.expectEqualStrings("/data/reirin-zig", items.workspace_label);
    try std.testing.expectEqualStrings("main", items.git_branch.?);
    var buf: [512]u8 = undefined;
    const line = ui_render.buildHintLine(false, true, "opus-4.8", .auto, false, .auto, false, items, 200, &buf);
    try std.testing.expect(std.mem.find(u8, line, "43k/1000k 4%") != null);
    try std.testing.expect(std.mem.find(u8, line, "/data/reirin-zig (main)") != null);
    // The session title is never a status item.
    try std.testing.expect(std.mem.find(u8, line, "fix the header parser") == null);

    var bare = try test_parse("{\"session\":{\"title\":\"t\"},\"status\":{\"phase\":\"idle\",\"label\":\"Idle\"}}");
    defer bare.deinit();
    const empty = try statusline_items(scratch, field(bare.value, "status"), .en);
    try std.testing.expectEqual(@as(u64, 0), empty.context_used);
    try std.testing.expect(empty.context_total == null);
    try std.testing.expectEqualStrings("", empty.workspace_label);
}

test "queued user blocks project into pending groups in order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parsed = try test_parse(
        \\{"blocks":[{"kind":"user","text":"done","queued":null},{"kind":"user","text":"steer one","queued":"steer"},{"kind":"assistant","text":"x"},{"kind":"user","text":"after turn","queued":"follow_up"},{"kind":"user","text":"steer two","queued":"steer"}]}
    );
    defer parsed.deinit();
    const queued = try queued_messages(arena.allocator(), parsed.value);
    try std.testing.expectEqual(@as(usize, 2), queued.steering.len);
    try std.testing.expectEqualStrings("steer one", queued.steering[0]);
    try std.testing.expectEqualStrings("steer two", queued.steering[1]);
    try std.testing.expectEqual(@as(usize, 1), queued.follow_up.len);
    try std.testing.expectEqualStrings("after turn", queued.follow_up[0]);
}

test "background count comes from host background roots and running children" {
    var parsed = try test_parse(
        \\{"background":[{"turn_id":"a","state":"running"},{"turn_id":"b","state":"waiting"},{"turn_id":"c","state":"completed"}],"children":[{"child_id":"x","state":"running"},{"child_id":"y","state":"completed"}]}
    );
    defer parsed.deinit();
    const status = background_status(parsed.value);
    try std.testing.expectEqual(@as(usize, 2), status.root_turns);
    try std.testing.expectEqual(@as(usize, 1), status.subagents);
    try std.testing.expectEqual(@as(usize, 3), status.count);
    try std.testing.expect(status.running);
    try std.testing.expect(!background_status(null).running);
}

test "compacting phase shows the stripped label with host elapsed time" {
    var parsed = try test_parse("{\"phase\":\"compacting\",\"label\":\"• phase label\",\"elapsed_ms\":7000}");
    defer parsed.deinit();
    const snapshot = compaction_snapshot(parsed.value, .{ .turn_started_ms = 3000 }, .en);
    var buf: [128]u8 = undefined;
    const projection = activity_status.compactionProjection(&buf, snapshot, .{}, 10_000, .en);
    try std.testing.expect(std.mem.endsWith(u8, projection.turn_thinking.label, "  0:07"));

    const alloc = std.testing.allocator;
    const preparing_json = try std.json.Stringify.valueAlloc(alloc, .{
        .phase = "compacting",
        .label = output_messages.text(.en, .activity_compaction_preparing),
    }, .{});
    defer alloc.free(preparing_json);
    var preparing = try test_parse(preparing_json);
    defer preparing.deinit();
    const prep = compaction_snapshot(preparing.value, .{ .turn_started_ms = 3000 }, .en);
    try std.testing.expect(prep.operation.?.phase == .preparing);
    try std.testing.expectEqualStrings("phase label", strip_glyph("• phase label"));
}

test "wire subagent text copies are bounded at UTF-8 boundaries" {
    var buf: [4]u8 = undefined;
    try std.testing.expectEqual(@as(u8, 3), copy_bounded(&buf, "界海"));
    try std.testing.expectEqualStrings("界", buf[0..3]);
    try std.testing.expectEqual(@as(u8, 2), copy_bounded(&buf, "ab"));
}

test "compaction feedback Escape consumes only an existing notice" {
    const R = Runtime(TestApp);
    var app: TestApp = .{};
    defer app.deinit();
    try std.testing.expect(!R.dismiss_compaction_notice(&app));
    for ([_][]const u8{ "info", "error", "cancel" }) |level| {
        try R.compaction_notice_at(&app, level, "Compaction feedback", 1000);
        try std.testing.expect(R.dismiss_compaction_notice(&app));
        try std.testing.expect(app.render.footer.compaction_notice == null);
        try std.testing.expect(app.shell.render_requests.hasReason(.footer));
        try std.testing.expect(!R.dismiss_compaction_notice(&app));
    }
}

test "host turn clock ticks freezes waiting resumes and resets while idle" {
    const R = Runtime(TestApp);
    var app: TestApp = .{};
    defer app.deinit();
    var parsed = try test_parse("{\"phase\":\"thinking\",\"elapsed_ms\":7000,\"elapsed_running\":true}");
    defer parsed.deinit();
    var buf: [256]u8 = undefined;
    const first = R.visible_stream(&app, parsed.value, "thinking", 10_000);
    try std.testing.expectEqualStrings("• Thinking  0:07", activity_status.buildTurnLabel(&buf, first, 10_000, .en).?);
    try std.testing.expectEqual(@as(?i64, 11_000), app.render.footer.status_refresh_ms);
    const advanced = R.visible_stream(&app, parsed.value, "thinking", 12_000);
    try std.testing.expectEqualStrings("• Thinking  0:09", activity_status.buildTurnLabel(&buf, advanced, 12_000, .en).?);
    const child_wait = R.visible_stream(&app, parsed.value, "waiting", 12_500);
    try std.testing.expectEqualStrings("• Running  0:09", activity_status.buildTurnLabel(&buf, child_wait, 12_500, .en).?);
    var paused = try test_parse("{\"phase\":\"waiting\",\"elapsed_ms\":7000,\"elapsed_running\":false}");
    defer paused.deinit();
    const waiting = R.visible_stream(&app, paused.value, "waiting", 13_000);
    try std.testing.expectEqualStrings("• Running  0:07", activity_status.buildTurnLabel(&buf, waiting, 50_000, .en).?);
    try std.testing.expect(app.render.footer.status_refresh_ms == null);
    const resumed = R.visible_stream(&app, parsed.value, "thinking", 60_000);
    try std.testing.expectEqualStrings("• Thinking  0:07", activity_status.buildTurnLabel(&buf, resumed, 60_000, .en).?);
    var schedule: event_loop.WakeSchedule = .{};
    R.schedule_wake_at(&app, &schedule, 60_999, 0);
    try std.testing.expectEqual(@as(i32, 1), schedule.timeoutMs());
    schedule = .{};
    R.schedule_wake_at(&app, &schedule, 61_000, 0);
    try std.testing.expect(schedule.immediate);

    _ = R.visible_stream(&app, parsed.value, "idle", 62_000);
    try std.testing.expect(app.render.footer.status_anchor == null);
    try std.testing.expect(app.render.footer.status_refresh_ms == null);
    const next = R.visible_stream(&app, parsed.value, "thinking", 70_000);
    try std.testing.expectEqualStrings("• Thinking  0:07", activity_status.buildTurnLabel(&buf, next, 70_000, .en).?);
    const unknown = R.visible_stream(&app, null, "thinking", 71_000);
    try std.testing.expectEqualStrings("• Thinking", activity_status.buildTurnLabel(&buf, unknown, 71_000, .en).?);
    try std.testing.expect(app.render.footer.status_refresh_ms == null);
}

test "daemon cancelling phase hides turn activity clock tail and interrupt affordances" {
    const R = Runtime(TestApp);
    var app: TestApp = .{ .stream = .{ .active = true, .phase = .running, .turn_started_ms = 1000 } };
    defer app.deinit();
    var parsed = try test_parse("{\"phase\":\"cancelling\",\"elapsed_ms\":7000,\"elapsed_running\":true}");
    defer parsed.deinit();
    const stream = R.visible_stream(&app, parsed.value, "cancelling", 10_000);
    try std.testing.expect(!stream.active);
    try std.testing.expectEqual(@as(i64, 0), stream.turn_started_ms);
    try std.testing.expect(app.render.footer.status_anchor == null);
    try std.testing.expect(app.render.footer.status_refresh_ms == null);
    const TranscriptRuntime = @import("transcript/runtime.zig").TranscriptRuntime;
    var shell = TranscriptRuntime.init(std.Io.File.stdout());
    defer shell.deinit(std.testing.allocator);
    var input: @import("../core/input/runtime.zig").Runtime = .{};
    defer input.deinit(std.testing.allocator);
    var ctx: render_input.RenderContext = .{
        .stream = stream,
        .has_api_key = true,
        .model = "model",
        .input = &input,
        .activity = .{ .turn_thinking = .{ .label = "Running", .tone = .neutral } },
        .writing_response = true,
        .completed_assistant_presentation_tail = true,
        .esc_interrupt_armed = true,
        .turn_status = .{ .interrupt_hint = true, .step = .{ .index = 1, .total = 3 } },
    };
    quiet_cancelling_footer(&ctx, "cancelling");
    var buf: [256]u8 = undefined;
    try std.testing.expect(render_input.frameOwnedActivityProjection(&buf, &shell, ctx, null) == .none);
    try std.testing.expect(!ctx.turn_status.interrupt_hint and !ctx.esc_interrupt_armed);
    try std.testing.expect(ctx.turn_status.step == null);
    try std.testing.expectEqualStrings("cancelling", string(field(parsed.value, "phase")).?);
}

test "host compaction elapsed drives its label and refresh deadline" {
    const R = Runtime(TestApp);
    var app: TestApp = .{};
    defer app.deinit();
    var parsed = try test_parse("{\"phase\":\"compacting\",\"label\":\"• Compacting\",\"elapsed_ms\":7000}");
    defer parsed.deinit();
    const stream = R.visible_stream(&app, parsed.value, "compacting", 10_000);
    try std.testing.expect(!stream.active);
    const snapshot = compaction_snapshot(parsed.value, stream, .en);
    var buf: [128]u8 = undefined;
    const projection = activity_status.compactionProjection(&buf, snapshot, stream, 12_000, .en);
    try std.testing.expectEqualStrings("• Compacting  0:09", projection.turn_thinking.label);
    try std.testing.expectEqual(@as(?i64, 11_000), app.render.footer.status_refresh_ms);
}

test "persistent child activity keeps named rows clocks output and overflow" {
    const R = Runtime(TestApp);
    var app: TestApp = .{};
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var parsed = try test_parse(
        \\{"status":{"phase":"idle"},"activity":[{"id":"child-scout","kind":"subagent","title":"scout","target":"Running sh hold.sh scout","elapsed_ms":5000,"steps":3,"failed_steps":1,"tokens":1234,"cost":0.02,"last_sentence":"Found the ownership boundary."}],"children":[{"child_id":"child-scout","name":"scout","state":"running"}]}
    );
    defer parsed.deinit();
    const first = try R.activity_band(&app, scratch, parsed.value, 10_000);
    try std.testing.expectEqual(@as(usize, 1), first.subagents.len);
    const child = first.subagents[0];
    try std.testing.expectEqualStrings("scout", child.status.name());
    try std.testing.expectEqualStrings("Running sh hold.sh scout", child.status.activity());
    try std.testing.expectEqual(@as(u64, 3), child.status.steps);
    try std.testing.expectEqual(@as(u64, 1), child.status.failed_steps);
    try std.testing.expectEqual(@as(?u64, 1234), child.status.tokens);
    try std.testing.expectEqual(@as(?f64, 0.02), child.status.cost_usd);
    const advanced = try R.activity_band(&app, scratch, parsed.value, 12_000);
    try std.testing.expectEqual(child.started_ms, advanced.subagents[0].started_ms);
    const rows = try status_band.compose(scratch, &advanced, .{ .width = 120, .now_ms = 12_000, .sample = .{ .level = .off, .color = .none } });
    try std.testing.expectEqual(@as(usize, 2), rows.lines.items.len);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[0], "1 failed") != null);
    try std.testing.expect(std.mem.startsWith(u8, rows.lines.items[0], "▸ scout  Running sh hold.sh scout"));
    try std.testing.expect(std.mem.endsWith(u8, rows.lines.items[0], "0:07"));
    try std.testing.expectEqualStrings("│ └ Found the ownership boundary.", rows.lines.items[1]);
    try std.testing.expectEqual(@as(i64, 13_000), next_clock_refresh(rows.clock_origin_ms.?, 12_000));

    // Each retained child gets one row before any child gets an output row.
    const crowded_entries: [7]status_band.SubagentEntry = @splat(child);
    const crowded: status_band.Snapshot = .{ .subagents = &crowded_entries };
    const crowded_rows = try status_band.compose(scratch, &crowded, .{ .width = 120, .now_ms = 12_000, .sample = .{ .level = .off, .color = .none } });
    try std.testing.expectEqual(@as(usize, 6), crowded_rows.lines.items.len);
    try std.testing.expectEqualStrings("… +2 more", crowded_rows.lines.items[5]);
    for (crowded_rows.lines.items[0..5]) |row| try std.testing.expect(std.mem.startsWith(u8, row, "▸ scout  "));

    var settled = try test_parse("{\"activity\":[],\"children\":[{\"child_id\":\"child-scout\",\"name\":\"scout\",\"state\":\"completed\"}]}");
    defer settled.deinit();
    const empty = try R.activity_band(&app, scratch, settled.value, 13_000);
    try std.testing.expectEqual(@as(usize, 0), empty.subagents.len);
    try std.testing.expectEqual(@as(usize, 0), app.render.footer.activity_anchors.items.len);
}

test "child phase is host supplied and registry alone never invents activity" {
    const R = Runtime(TestApp);
    var app: TestApp = .{};
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parsed = try test_parse(
        \\{"activity":[{"id":"queued","kind":"subagent","title":"queued child","phase":"queued","elapsed_ms":0},{"id":"approval","kind":"subagent","title":"approval child","phase":"awaiting_approval","elapsed_ms":1000},{"id":"settled","kind":"subagent","title":"finished child","phase":"finished","elapsed_ms":2000},{"id":"unknown-clock","kind":"subagent","title":"missing clock"}],"children":[{"child_id":"registry-only","name":"not activity","state":"running"}]}
    );
    defer parsed.deinit();
    const band = try R.activity_band(&app, arena.allocator(), parsed.value, 10_000);
    try std.testing.expectEqual(@as(usize, 2), band.subagents.len);
    try std.testing.expectEqual(.queued, band.subagents[0].status.phase);
    try std.testing.expectEqual(.awaiting_approval, band.subagents[1].status.phase);
    try std.testing.expectEqual(@as(i64, 10_000), band.subagents[0].started_ms);
}

test "daemon footer recovery phases reuse the shared localized labels and tones" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    for (std.meta.tags(types.RouteRecoveryStatus.Kind)) |kind| {
        const recovery: types.RouteRecoveryStatus = .{
            .kind = kind,
            .cause = .response_interrupted,
            .action = .retrying_request,
            .required_action = .surface_stall,
            .failed_attempt = 2,
            .succeeded_attempt = 3,
            .diagnostic = types.ModelFailureDiagnostic.init("StreamInterrupted"),
        };
        const json = try std.json.Stringify.valueAlloc(scratch, .{ .route_recovery = .{
            .kind = kind,
            .cause = recovery.cause,
            .action = recovery.action,
            .required_action = recovery.required_action,
            .failed_attempt = recovery.failed_attempt,
            .succeeded_attempt = recovery.succeeded_attempt,
            .diagnostic = recovery.diagnostic.?.view(),
        } }, .{});
        const wire = try std.json.parseFromSliceLeaky(Value, scratch, json, .{});
        for (std.meta.tags(i18n.Locale)) |locale| {
            const projection = try recovery_projection(&state, scratch, wire, locale, 1000);
            var expected: [types.RouteRecoveryStatus.label_max_bytes + 128]u8 = undefined;
            try std.testing.expectEqualStrings(worker_status.format_status_label(&expected, recovery, locale), projection.turn_thinking.label);
            try std.testing.expectEqual(switch (recovery.tone()) {
                .warning => activity_runtime.ActivityProjection.Tone.warning,
                .success => .success,
                .danger => .danger,
            }, projection.turn_thinking.tone);
        }
    }
}

test "daemon footer recovery countdown anchors publication once and wakes without motion" {
    const R = Runtime(TestApp);
    var app: TestApp = .{};
    defer app.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var parsed = try test_parse(
        \\{"route_recovery":{"kind":"auto_retry","cause":"response_interrupted","diagnostic":"StreamInterrupted","action":"retrying_request","retry_after_ms":3000,"published_at_ms":123}}
    );
    defer parsed.deinit();
    const first = try recovery_projection(&app.render.footer, scratch, parsed.value, .en, 1000);
    try std.testing.expect(std.mem.find(u8, first.turn_thinking.label, "Response ended early  stream interrupted") != null);
    try std.testing.expect(std.mem.find(u8, first.turn_thinking.label, "in 3s") != null);
    try std.testing.expectEqual(@as(?i64, 2000), app.render.footer.recovery_refresh_ms);
    var schedule: event_loop.WakeSchedule = .{};
    R.schedule_wake_at(&app, &schedule, 1500, 1500);
    try std.testing.expectEqual(@as(i32, 500), schedule.timeoutMs());
    const later = try recovery_projection(&app.render.footer, scratch, parsed.value, .en, 2000);
    try std.testing.expect(std.mem.find(u8, later.turn_thinking.label, "in 2s") != null);
    const expired = try recovery_projection(&app.render.footer, scratch, parsed.value, .en, 4000);
    try std.testing.expect(std.mem.find(u8, expired.turn_thinking.label, "in 0s") == null);
    try std.testing.expect(app.render.footer.recovery_refresh_ms == null);
    try std.testing.expectEqual(activity_runtime.ActivityProjection.none, try recovery_projection(&app.render.footer, scratch, null, .en, 5000));
    try std.testing.expect(app.render.footer.recovery_countdown == null);
}

test "daemon footer API failure status remains visible while idle" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parsed = try test_parse("{\"phase\":\"idle\",\"api_status\":\"API access denied  HTTP 403\"}");
    defer parsed.deinit();
    const projection = try recovery_projection(&state, arena.allocator(), parsed.value, .en, 1000);
    try std.testing.expectEqualStrings("⚠ API access denied  HTTP 403", projection.turn_thinking.label);
    try std.testing.expectEqual(activity_runtime.ActivityProjection.Tone.danger, projection.turn_thinking.tone);
    try std.testing.expectEqual(activity_runtime.ActivityProjection.none, try recovery_projection(&state, arena.allocator(), null, .en, 2000));
}

test "daemon footer surfaces actionable connection errors after attach without shadowing ordinary disconnects" {
    const FooterApp = struct {
        alloc: Allocator = std.testing.allocator,
        render: struct { footer: State = .{} } = .{},
        shell: struct {
            render_requests: render_request.RenderRequestState = .{},
        } = .{},
        attached: bool = false,
        connection_state: enum { connecting, connected, disconnected, reconnecting, stopped, failed } = .reconnecting,
        connection_error: ?anyerror = null,
    };
    const R = Runtime(FooterApp);
    var app: FooterApp = .{};
    defer app.render.footer.deinit(app.alloc);
    app.render.footer.attached_once = true;

    app.connection_error = error.DaemonDisconnected;
    try std.testing.expect(R.reconnecting(&app));
    app.connection_error = error.ConnectionResetByPeer;
    try std.testing.expect(R.reconnecting(&app));

    for ([_]anyerror{
        error.DaemonVersionMismatch,
        error.PermissionDenied,
        error.AccessDenied,
        error.DaemonDirectoryUnsafe,
        error.DaemonEndpointUnsafe,
        error.DaemonConnectTimeout,
        error.DaemonInitializeTimeout,
        error.DaemonResponseTimeout,
    }) |err| {
        app.connection_error = err;
        try std.testing.expect(!R.reconnecting(&app));
        try std.testing.expectEqual(@as(?anyerror, err), R.actionable_connection_error(&app));
    }
}
