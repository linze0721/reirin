const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const io_mod = @import("../shared/io.zig");
const test_env = @import("../shared/test_env.zig");
const agent_steps = @import("../config/agent_steps.zig");
const config_runtime = @import("../config/config_runtime.zig");
const motion_level = @import("../config/motion_level.zig");
const i18n = @import("../i18n/i18n.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const host = @import("../hosts/host.zig");
const model_provider = @import("../config/model_provider.zig");
const configured_provider = @import("../config/configured_provider.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const diagnostics_reader = @import("../workspace/diagnostics.zig");
const shared_theme = @import("../shared/theme.zig");
const record_tape = @import("../workspace/record_tape.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const notification_sound = @import("../notifications/sound.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const types = @import("../shared/types.zig");
const ui_render = @import("../../ui/render.zig");
const motion = @import("../../ui/motion.zig");
const transcript_presentation = @import("../output/transcript_presentation.zig");
const shell_runtime = @import("../../ui/shell_runtime.zig");
const ui_terminal = @import("../../ui/terminal/terminal.zig");
const graphics_protocol = @import("../../ui/terminal/graphics_protocol.zig");
const tsp_probe = @import("../../ui/tsp/probe.zig");
const terminal_diff = @import("../../ui/render_engine/terminal_diff.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");
const test_fixtures = @import("../shared/test_fixtures.zig");
const ui_wake = @import("../shared/ui_wake.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;
const PermissionMode = types.PermissionMode;
const CursorPosition = shell_runtime.CursorPosition;
const TerminalState = shell_runtime.TerminalState;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
pub const ResizeHandler = shell_runtime.ResizeHandler;
const default_permission_mode = config_runtime.default_permission_mode;

/// Compile-time terminal restoration for one async-signal-safe `write(2)` call.
/// Resets terminal modes and ends with a newline before the next shell prompt.
const abnormal_exit_restore_prefix = "\x1b[?2026l\x1b[?1000l\x1b[?1002l\x1b[?1004l\x1b[?1006l\x1b[?1l\x1b>\x1b[?1049l\x1b[?7h\x1b[4l\x1b[?6l\x1b[0m\x1b[?25h\x1b[?2031l\x1b[?2004l";
const abnormal_exit_restore = abnormal_exit_restore_prefix ++ "\x1b[<u\x1b[>4;0m\n";
const tmux_abnormal_exit_restore = abnormal_exit_restore_prefix ++ "\x1b[>4;0m\n";
const normal_exit_restore_prefix = ui_terminal.theme_notification_disable_sequence ++ "\x1b[?2026l\x1b[?1000l\x1b[?1002l\x1b[?1004l\x1b[?1006l\x1b[?1l\x1b>\x1b[4l\x1b[?6l\x1b[?2004l";
const normal_exit_restore = normal_exit_restore_prefix ++ "\x1b[<u\x1b[>4;0m";
const tmux_normal_exit_restore = normal_exit_restore_prefix ++ "\x1b[>4;0m";
const alternate_screen_enter = "\x1b[?1049h";
const alternate_mouse_tracking_enter = "\x1b[?1000h\x1b[?1006h";

/// Original handlers, written at bootstrap and restored at shutdown.
/// Signal context never mutates them.
var old_sigterm_action: ?std.posix.Sigaction = null;
var old_sighup_action: ?std.posix.Sigaction = null;
/// The first SIGTERM/SIGHUP received while the terminal is owned; zero when
/// none. The event loop exits through the ordinary shutdown, which detaches
/// from the daemon like `/exit`, then `redeliverTerminationSignal` dies by it.
var termination_signal: std.atomic.Value(u32) = .init(0);

/// Must remain async-signal-safe: atomics, `write(2)`, `sigaction(2)`,
/// `raise(3)`, and the wake descriptor. A repeated signal dies immediately.
fn terminationHandler(sig: std.posix.SIG) callconv(.c) void {
    if (termination_signal.cmpxchgStrong(0, @intFromEnum(sig), .acq_rel, .acquire) == null) {
        ui_wake.notify();
        return;
    }
    const restore = if (tmux_session) tmux_abnormal_exit_restore else abnormal_exit_restore;
    // Signal context cannot recover from a failed async-signal-safe write.
    _ = std.c.write(std.posix.STDOUT_FILENO, restore.ptr, restore.len);
    const default_action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(sig, &default_action, null);
    _ = std.c.raise(sig);
}
/// Written at install, before the handler can run.
var tmux_session = false;

pub fn terminationRequested() bool {
    return termination_signal.load(.acquire) != 0;
}

/// Re-raises a recorded termination signal under its default disposition so
/// the parent observes the same signal exit. Call after terminal shutdown.
pub fn redeliverTerminationSignal() void {
    if (!shell_runtime.supports_resize_signal) return;
    const raw = termination_signal.swap(0, .acq_rel);
    if (raw == 0) return;
    const sig: std.posix.SIG = @enumFromInt(raw);
    const default_action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(sig, &default_action, null);
    _ = std.c.raise(sig);
}

/// Install handlers for SIGTERM and SIGHUP so an externally-terminated
/// reirin restores terminal state and leaves its session like `/exit`.
/// SIGINT is not included because raw mode disables terminal-generated SIGINT.
fn installTerminationHandlers() void {
    if (!shell_runtime.supports_resize_signal) return;
    tmux_session = io_mod.getenv("TMUX") != null;

    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = terminationHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };

    var old_term: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, &act, &old_term);
    old_sigterm_action = old_term;

    var old_hup: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.HUP, &act, &old_hup);
    old_sighup_action = old_hup;
}

fn uninstallTerminationHandlers() void {
    if (!shell_runtime.supports_resize_signal) return;

    if (old_sigterm_action) |old| {
        std.posix.sigaction(std.posix.SIG.TERM, &old, null);
        old_sigterm_action = null;
    }
    if (old_sighup_action) |old| {
        std.posix.sigaction(std.posix.SIG.HUP, &old, null);
        old_sighup_action = null;
    }
}

/// Presentation-only terminal admission. This deliberately has no session,
/// configuration, provider, or credential loading side effects.
pub const TerminalBootstrapConfig = struct {
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
    footer_rows: u16,
    startup_min_body_rows: u16 = 0,
    resize_handler: ResizeHandler,
    reirin_version: []const u8 = "",
    animations: ?motion_level.MotionLevel = null,
    theme: ?[]const u8 = null,
    debug_options: @import("debug_options.zig").DebugOptions = .{},
    tsp_pref: tsp_probe.TspPreference = .auto,
};

fn admitInteractiveTerminal(cfg: TerminalBootstrapConfig) !void {
    try cfg.terminal.ensureInteractive();
    try cfg.terminal.captureOriginalTermios();
    cfg.shell.sync_updates_enabled = shell_runtime.detectSyncUpdatesEnabled(cfg.debug_options.sync_updates);
    cfg.shell.history_reset_uses_ris = shell_runtime.detectHistoryResetUsesRis(cfg.alloc);
    cfg.shell.layout = minimalLayout();
    try cfg.shell.initBacking(cfg.alloc);
}

pub const BootstrapResult = struct {
    theme_monitor: bool = false,
    tsp_outcome: tsp_probe.ProbeOutcome = .{},
};

pub fn bootstrapTerminal(cfg: TerminalBootstrapConfig) !BootstrapResult {
    try admitInteractiveTerminal(cfg);
    return finishInteractiveTerminal(cfg);
}

fn finishInteractiveTerminal(cfg: TerminalBootstrapConfig) !BootstrapResult {
    errdefer shutdownInteractiveShell(cfg.terminal, cfg.shell, cfg.metrics, cfg.terminal_title);
    try cfg.terminal.enableRawMode();
    cfg.terminal.installResizeSignal(cfg.resize_handler);
    installTerminationHandlers();
    cfg.shell.layout = try cfg.terminal.queryLayout(cfg.footer_rows);
    telemetry.setEphemeral(false);

    record_tape.configureFromOptions(cfg.alloc, cfg.shell.layout.cols, cfg.shell.layout.rows, cfg.reirin_version, cfg.debug_options) catch |err| {
        telemetry.log(.err, "record", .{}, "startup recording failed err={s}", .{@errorName(err)});
        return error.RecordingStartFailed;
    };
    try cfg.shell.enableShadowVt(cfg.alloc);

    const term = io_mod.getenv("TERM");
    const truecolor = ui_render.truecolorSupportedForValues(io_mod.getenv("COLORTERM"), io_mod.getenv("TERM_PROGRAM"), term);
    ui_render.setTruecolorSupport(truecolor);
    cfg.shell.render_requests.motion_level = motion_level.effective(cfg.animations);
    cfg.shell.render_requests.color = motion.ColorCapability.detect(io_mod.getenv("NO_COLOR") != null, term, truecolor);
    // Sixteen-color terminals take the builtin ANSI16 palettes before any
    // theme resolves; NO_COLOR and TERM=dumb strip color at the frame sink.
    ui_render.applyColorCapability(cfg.shell.render_requests.color);

    const ProbeTerminal = struct {
        terminal: *TerminalState,
        stdout_file: *std.Io.File,

        pub fn writeAll(self: @This(), bytes: []const u8) !void {
            try self.stdout_file.writeStreamingAll(io_mod.getIo(), bytes);
        }

        pub fn pollInput(self: @This(), timeout_ms: i32) !shell_runtime.PollResult {
            return self.terminal.pollInput(timeout_ms);
        }

        pub fn read(self: @This(), out: []u8) !usize {
            return self.terminal.read(out);
        }
    };
    var tsp_outcome = tsp_probe.detect(
        cfg.alloc,
        ProbeTerminal{ .terminal = cfg.terminal, .stdout_file = &cfg.shell.stdout_file },
        cfg.tsp_pref,
        cfg.reirin_version,
        tsp_probe.default_timeout_ms,
    ) catch tsp_probe.ProbeOutcome{};
    errdefer tsp_outcome.deinit(cfg.alloc);
    cfg.terminal.graphics_capabilities = .{
        .kitty_graphics = tsp_outcome.kitty_graphics,
        .sixel = tsp_outcome.sixel,
    };

    if (tsp_outcome.hello) |hello| {
        shared_theme.setSource(null, false);
        ui_render.initTheme(!hello.dark, null);
        if (hello.cols > 0) cfg.shell.layout.cols = hello.cols;
        try enableInteractiveTerminalModes(cfg.shell, cfg.metrics);
        return .{
            .theme_monitor = false,
            .tsp_outcome = tsp_outcome,
        };
    }

    if (if (cfg.theme) |value| shared_theme.classifyValue(value) else null) |choice| {
        switch (choice) {
            .pin_light, .pin_dark => {
                shared_theme.setSource(null, true);
                ui_render.initTheme(choice == .pin_light, null);
            },
            .custom => |name| {
                shared_theme.setSource(name, false);
                const detected = ui_render.detectTheme(cfg.terminal);
                const custom_theme = shared_theme.resolveNamed(cfg.alloc, name, detected.light, .{ .truecolor = truecolor }) catch |err| blk: {
                    telemetry.log(.warn, "theme", .{}, "custom_theme_resolve_failed name={s} err={s}", .{ name, @errorName(err) });
                    break :blk null;
                };
                if (custom_theme) |resolved| {
                    ui_render.applyTheme(resolved, detected.rgb);
                } else {
                    ui_render.initTheme(detected.light, detected.rgb);
                }
            },
        }
    } else {
        shared_theme.setSource(null, false);
        const detected = ui_render.detectTheme(cfg.terminal);
        ui_render.initTheme(detected.light, detected.rgb);
    }

    const cursor = cfg.terminal.queryCursorPosition(cfg.shell.stdout_file) catch CursorPosition{ .row = cfg.shell.layout.content_bottom, .col = 1 };
    var launch_start_row = cursor.row;
    if (cursor.col > 1 and launch_start_row < cfg.shell.layout.rows) launch_start_row += 1;
    try prepareStartupViewport(cfg.shell, cfg.metrics, &launch_start_row);
    try enableInteractiveTerminalModes(cfg.shell, cfg.metrics);
    try cfg.shell.initViewportWithReservedRows(cfg.metrics, launch_start_row, cfg.startup_min_body_rows);
    return .{
        .theme_monitor = !ui_render.themeInputLocked(),
        .tsp_outcome = tsp_outcome,
    };
}

fn prepareStartupViewport(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    launch_start_row: *u16,
) !void {
    if (launch_start_row.* > 1) {
        try pushLaunchRowsIntoScrollback(shell, metrics, launch_start_row.* - 1);
        launch_start_row.* = 1;
    }
}

fn pushLaunchRowsIntoScrollback(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    rows: u16,
) !void {
    telemetry.log(.debug, "render", .{}, "launch_scrollback_push rows={d} cols={d} content_bottom={d}", .{
        rows,
        shell.layout.cols,
        shell.layout.content_bottom,
    });
    var cursor_buf: [32]u8 = undefined;
    const cursor = try ui_terminal.moveCursorSequence(&cursor_buf, shell.layout.rows, 1);
    try writeLifecycleTerminalBytes(shell, metrics, cursor);

    var newlines: [64]u8 = undefined;
    @memset(newlines[0..], '\n');
    var remaining = rows;
    while (remaining > 0) {
        const count: u16 = @min(remaining, newlines.len);
        try writeLifecycleTerminalBytes(shell, metrics, newlines[0..count]);
        remaining -= count;
    }
}

pub fn shutdownInteractiveShell(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
) void {
    leaveAlternateScreens(terminal, shell, metrics);
    terminal.uninstallResizeSignal();
    uninstallTerminationHandlers();
    _ = writeLifecycleTerminalBytes(shell, metrics, normalExitRestoreSequence(io_mod.getenv("TMUX"))) catch {};
    terminal_title.clear();
    record_tape.shutdown();
    finishLeavingInteractiveMode(terminal, shell, metrics);
}

/// Real shutdown spans replace the separate persisted diagnostics report. The
/// root is attributed to the closing session, so its stages land in that
/// session's telemetry file (or the profile log when it was never saved).
pub const ShutdownStageTrace = struct {
    root: telemetry.Span = .{},
    stage_span: telemetry.Span = .{},
    enabled: bool = false,
    started_ms: i64 = 0,
    last_ms: i64 = 0,

    pub fn init(enabled: bool, session_id: ?[]const u8) ShutdownStageTrace {
        if (!enabled) return .{};
        const root = telemetry.startSpan("reirin.shutdown", .{ .session_id = session_id }, .internal);
        const stage_span = telemetry.startSpan("reirin.shutdown.stage", root.context(), .internal);
        const now = io_mod.milliTimestamp();
        return .{ .root = root, .stage_span = stage_span, .enabled = true, .started_ms = now, .last_ms = now };
    }

    pub fn mark(self: *ShutdownStageTrace, stage: []const u8) void {
        if (!self.enabled) return;
        const now = io_mod.milliTimestamp();
        self.stage_span.attr("reirin.shutdown.stage", stage);
        self.stage_span.end();
        telemetry.log(.info, "shutdown", self.root.context(), "stage name={s} step_ms={d} total_ms={d}", .{ stage, now - self.last_ms, now - self.started_ms });
        self.last_ms = now;
        self.stage_span = telemetry.startSpan("reirin.shutdown.stage", self.root.context(), .internal);
    }

    pub fn finish(self: *ShutdownStageTrace) void {
        if (!self.enabled) return;
        self.stage_span.attr("reirin.shutdown.stage", "finalize");
        self.stage_span.end();
        self.root.end();
        self.enabled = false;
    }
};

/// Cooked-mode handoff for Ctrl-Z / SIGTSTP. Same terminal restore as
/// shutdown, but keeps signal handlers, title, and recording so resume can
/// continue the same session.
fn suspendTerminalForJobControl(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) void {
    leaveAlternateScreens(terminal, shell, metrics);
    _ = writeLifecycleTerminalBytes(shell, metrics, normalExitRestoreSequence(io_mod.getenv("TMUX"))) catch {};
    finishLeavingInteractiveMode(terminal, shell, metrics);
}

/// Raise SIGTSTP after restoring cooked mode; on SIGCONT rebuild interactive
/// terminal state and request a full repaint. Platforms without job-control
/// signals (same set as `supports_resize_signal`) are a no-op.
pub fn suspendToJobControl(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    footer_rows: u16,
) !void {
    if (!shell_runtime.supports_resize_signal) return;

    suspendTerminalForJobControl(terminal, shell, metrics);
    _ = std.c.raise(std.posix.SIG.TSTP);
    try resumeTerminalAfterJobControl(terminal, shell, metrics, footer_rows);
}

fn leaveAlternateScreens(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) void {
    switch (terminal.alternate_screen_owner) {
        .none => {},
        .file_approval => _ = leaveApprovalScreen(terminal, shell, metrics) catch {},
        .full_transcript => _ = leaveFullTranscriptScreen(terminal, shell, metrics) catch {},
        .catalog_menu => _ = leaveCatalogMenuScreen(terminal, shell, metrics) catch {},
        .crew_view => _ = leaveCrewViewScreen(terminal, shell, metrics) catch {},
        .visual_viewer => _ = leaveVisualViewerScreen(terminal, shell, metrics) catch {},
    }
}

fn finishLeavingInteractiveMode(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) void {
    shell.footer_viewport.eraseCurrentFrame(shell, metrics) catch {};
    terminal.disableRawMode();
    emitShutdownCleanupAndResume(shell, metrics);
}

/// Re-arm raw mode after a job-control continue, re-query layout in case the
/// terminal was resized while stopped, then request a full repaint.
fn resumeTerminalAfterJobControl(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    footer_rows: u16,
) !void {
    shell.layout = try terminal.queryLayout(footer_rows);
    try terminal.captureOriginalTermios();
    try terminal.enableRawMode();
    try enableInteractiveTerminalModes(shell, metrics);
    try shell.requestTerminalReset(metrics);
    shell.render_requests.request(.first_frame);
}

fn enableInteractiveTerminalModes(shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try writeLifecycleTerminalBytes(
        shell,
        metrics,
        ui_terminal.interactiveModeEnableSequence(io_mod.getenv("TMUX")),
    );
}

fn normalExitRestoreSequence(tmux: ?[]const u8) []const u8 {
    return if (tmux == null)
        normal_exit_restore
    else
        tmux_normal_exit_restore;
}

/// Full transcript steady state is `active`: the terminal owns the
/// full-transcript alternate screen and the shell projection is active.
/// The drift states exist only while a recovery or approval handoff path
/// is resolving a partially transitioned screen.
const FullTranscriptLifecycleState = enum {
    inactive,
    active,
    terminal_only,
    projection_only,
};

const FullTranscriptApprovalTransition = enum {
    inactive,
    closed,
    handed_off,
};

fn fullTranscriptLifecycleState(
    terminal: *const TerminalState,
    shell: *const TranscriptRuntime,
) FullTranscriptLifecycleState {
    const terminal_active = terminal.fullTranscriptScreenActive();
    const projection_active = shell.fullTranscriptActive();
    if (terminal_active and projection_active) return .active;
    if (terminal_active) return .terminal_only;
    if (projection_active) return .projection_only;
    return .inactive;
}

fn fullTranscriptStateOwnsAlternateScreen(state: FullTranscriptLifecycleState) bool {
    return state == .active or state == .terminal_only;
}

fn fullTranscriptStateDrifted(state: FullTranscriptLifecycleState) bool {
    return state == .terminal_only or state == .projection_only;
}

pub fn closeFullTranscriptIfActive(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !bool {
    if (fullTranscriptLifecycleState(terminal, shell) == .inactive) return false;
    try closeFullTranscript(alloc, terminal, shell, metrics);
    return true;
}

pub fn recoverFullTranscriptDriftBeforeRender(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !bool {
    const state = fullTranscriptLifecycleState(terminal, shell);
    if (!fullTranscriptStateDrifted(state)) return false;

    telemetry.log(
        .warn,
        "full_transcript",
        .{},
        "reconcile_before_render state={s} action=recover_to_inline",
        .{@tagName(state)},
    );
    try closeFullTranscript(alloc, terminal, shell, metrics);
    return true;
}

pub fn transitionFullTranscriptForApproval(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    approval_screen_active: bool,
) !FullTranscriptApprovalTransition {
    const state = fullTranscriptLifecycleState(terminal, shell);
    if (state == .inactive) return .inactive;

    if (approval_screen_active and fullTranscriptStateOwnsAlternateScreen(state)) {
        try handoffFullTranscriptToApproval(alloc, terminal, shell, metrics);
        return .handed_off;
    }

    try closeFullTranscript(alloc, terminal, shell, metrics);
    return .closed;
}

pub fn enterApprovalScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try enterAlternateScreen(terminal, shell, metrics, .file_approval);
}

pub fn leaveApprovalScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try leaveAlternateScreen(terminal, shell, metrics, .file_approval);
}

pub fn approvalInlineRestoreTransition(
    terminal: *const TerminalState,
) terminal_diff.FrameTerminalTransition {
    if (!terminal.fileApprovalScreenActive()) return .none;
    return .{ .restore_normal_screen = .{
        .mouse_tracking_active = terminal.alternate_mouse_tracking_active,
    } };
}

pub fn commitApprovalInlineRestore(terminal: *TerminalState) void {
    if (!terminal.fileApprovalScreenActive()) return;
    terminal.alternate_mouse_tracking_active = false;
    terminal.alternate_screen_owner = .none;
    terminal.alternate_frame_layout = .{};
}

pub fn setApprovalScreenMouseTracking(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    enabled: bool,
) !void {
    try setAlternateScreenMouseTracking(terminal, shell, metrics, .file_approval, enabled);
}

pub fn leaveCatalogMenuScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try leaveAlternateScreen(terminal, shell, metrics, .catalog_menu);
}

pub fn enterCrewViewScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try enterAlternateScreen(terminal, shell, metrics, .crew_view);
}

pub fn leaveCrewViewScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try leaveAlternateScreen(terminal, shell, metrics, .crew_view);
}

pub fn enterVisualViewerScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try enterAlternateScreen(terminal, shell, metrics, .visual_viewer);
}

pub fn leaveVisualViewerScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    if (terminal.graphics_capabilities.kitty_graphics) {
        _ = shell.stdout_file.writeStreamingAll(io_mod.getIo(), graphics_protocol.kitty_delete_all) catch {};
        record_tape.recordStdout(graphics_protocol.kitty_delete_all);
        metrics.ansi_bytes += graphics_protocol.kitty_delete_all.len;
    }
    try leaveAlternateScreen(terminal, shell, metrics, .visual_viewer);
}

pub fn openFullTranscript(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !void {
    if (terminal.alternate_screen_owner != .none and !terminal.fullTranscriptScreenActive()) {
        return error.AlternateScreenAlreadyOwned;
    }

    try setFullTranscriptProjection(alloc, shell, .full);
    errdefer {
        if (terminal.fullTranscriptScreenActive()) {
            leaveFullTranscriptScreen(terminal, shell, metrics) catch {};
        }
        setFullTranscriptProjection(alloc, shell, .inline_mode) catch {};
    }

    try enterFullTranscriptScreen(terminal, shell, metrics);
}

pub fn closeFullTranscript(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !void {
    const primary_restore = shell.fullTranscriptPrimaryRestore();
    telemetry.log(
        .debug,
        "full_transcript",
        .{},
        "close_full_transcript restore={s}",
        .{@tagName(primary_restore)},
    );
    if (terminal.fullTranscriptScreenActive()) {
        try leaveFullTranscriptScreen(terminal, shell, metrics);
    }
    try setFullTranscriptProjection(alloc, shell, .inline_mode);
    switch (primary_restore) {
        .changed => {},
        .exact => shell.retainRestoredPrimaryTranscript(),
        .resized => shell.repaintRestoredPrimaryTranscriptAfterResize(),
    }
}

fn handoffFullTranscriptToApproval(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !void {
    try setFullTranscriptScreenMouseTracking(terminal, shell, metrics, true);
    const from = shell.transcriptPresentationDepth();
    try setFullTranscriptProjection(alloc, shell, .inline_mode);
    telemetry.log(
        .debug,
        "full_transcript",
        .{},
        "depth_transition from={s} to=inline route=root trigger=approval_handoff",
        .{switch (from) {
            .inline_mode => "inline",
            .full => "full",
        }},
    );
    terminal.alternate_screen_owner = .file_approval;
    terminal.alternate_frame_layout = .{};
}

fn setFullTranscriptProjection(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    depth: transcript_presentation.Depth,
) !void {
    _ = try shell.setTranscriptPresentationDepth(alloc, depth);
}

fn enterFullTranscriptScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try enterAlternateScreen(terminal, shell, metrics, .full_transcript);
}

fn leaveFullTranscriptScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try leaveAlternateScreen(terminal, shell, metrics, .full_transcript);
}

fn setFullTranscriptScreenMouseTracking(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    enabled: bool,
) !void {
    try setAlternateScreenMouseTracking(terminal, shell, metrics, .full_transcript, enabled);
}

fn enterAlternateScreen(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    owner: shell_runtime.AlternateScreenOwner,
) !void {
    if (terminal.alternate_screen_owner == owner) return;
    if (terminal.alternate_screen_owner != .none) return error.AlternateScreenAlreadyOwned;
    // Keep the flag set if the write fails so shutdown still attempts a restore.
    terminal.alternate_screen_owner = owner;
    terminal.alternate_frame_layout = .{};
    try writeLifecycleTerminalBytes(shell, metrics, alternate_screen_enter);
}

fn leaveAlternateScreen(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    owner: shell_runtime.AlternateScreenOwner,
) !void {
    if (terminal.alternate_screen_owner != owner) return;
    const restore = ui_terminal.alternateScreenLeaveSequence(
        terminal.alternate_mouse_tracking_active,
    );
    try writeLifecycleTerminalBytes(shell, metrics, restore);
    terminal.alternate_mouse_tracking_active = false;
    terminal.alternate_screen_owner = .none;
    terminal.alternate_frame_layout = .{};
}

fn setAlternateScreenMouseTracking(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    owner: shell_runtime.AlternateScreenOwner,
    enabled: bool,
) !void {
    if (terminal.alternate_screen_owner != owner or
        terminal.alternate_mouse_tracking_active == enabled)
    {
        return;
    }
    if (enabled) {
        // Keep the state armed on an enable write failure so leave/shutdown
        // still attempts to restore the terminal mode.
        terminal.alternate_mouse_tracking_active = true;
        try writeLifecycleTerminalBytes(shell, metrics, alternate_mouse_tracking_enter);
        return;
    }

    // Keep the state armed on a disable failure so leave/shutdown still
    // attempts to restore the terminal mode.
    try writeLifecycleTerminalBytes(
        shell,
        metrics,
        ui_terminal.alternate_mouse_tracking_leave_sequence,
    );
    terminal.alternate_mouse_tracking_active = false;
}

fn emitShutdownCleanupAndResume(shell: *TranscriptRuntime, metrics: *Metrics) void {
    if (shell.sync_updates_enabled) {
        _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?2026l") catch {};
    }
    _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?7h\x1b[0m") catch {};

    var cursor_buf: [32]u8 = undefined;
    if (ui_terminal.moveCursorSequence(&cursor_buf, shutdownCleanupRow(shell), 1)) |cursor| {
        _ = writeLifecycleTerminalBytes(shell, metrics, cursor) catch {};
    } else |_| {}
    _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[J\x1b[?25h\n") catch {};
}

/// Every call carries complete sequences (a mode switch, a cursor move, or a
/// whole alternate screen), so the color filter never sees a split SGR.
pub fn writeLifecycleTerminalBytes(shell: *TranscriptRuntime, metrics: *Metrics, bytes: []const u8) !void {
    var stripped: ?[]u8 = null;
    defer if (stripped) |owned| std.heap.c_allocator.free(owned);
    if (!shared_theme.colorEnabled() and std.mem.find(u8, bytes, "\x1b[") != null) {
        stripped = try shared_theme.dupeWithoutColor(std.heap.c_allocator, bytes);
    }
    const wire = stripped orelse bytes;
    try shell.stdout_file.writeStreamingAll(io_mod.getIo(), wire);
    if (shell.shadow_vt) |grid| {
        try grid.feed(wire);
    }
    record_tape.recordStdout(wire);
    metrics.ansi_bytes += wire.len;
}

fn shutdownCleanupRow(shell: *const TranscriptRuntime) u16 {
    const row = if (shell.footer_viewport.has_frame)
        shell.footer_viewport.geometry.top
    else
        shell.cursor_row;

    if (row == 0) return 1;
    if (shell.layout.rows == 0) return row;
    return @min(row, shell.layout.rows);
}

const EnvEntry = struct {
    key: []const u8,
    value: []const u8,
};

const TestEnv = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, entries: []const EnvEntry) !*TestEnv {
        _ = try test_env.stableEmptyTestEnviron();

        const self = try alloc.create(TestEnv);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        for (entries) |entry| {
            try self.map.put(entry.key, entry.value);
        }

        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestEnv) void {
        test_env.restoreTestEnviron();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

fn minimalLayout() types.Layout {
    return .{
        .rows = 1,
        .cols = 1,
        .content_bottom = 1,
        .divider_top_row = 1,
        .input_row = 1,
        .divider_bottom_row = 1,
        .hint_row = 1,
    };
}

const screen_test_layout: types.Layout = .{
    .rows = 4,
    .cols = 16,
    .content_bottom = 1,
    .divider_top_row = 1,
    .input_row = 2,
    .divider_bottom_row = 3,
    .hint_row = 4,
};

/// A shell whose terminal output lands in a temp file, so tests can count the
/// escape sequences a lifecycle transition emits.
const ScreenFixture = struct {
    tmp: std.testing.TmpDir,
    shell: TranscriptRuntime,
    metrics: Metrics,
    terminal: TerminalState,

    fn init(self: *ScreenFixture, alloc: Allocator, layout: types.Layout, shadow_vt: bool) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const out_file = try self.tmp.dir.createFile(io_mod.getIo(), "screen.out", .{ .truncate = true });
        self.shell = .{ .stdout_file = out_file, .layout = layout };
        errdefer self.shell.deinit(alloc);
        if (shadow_vt) try self.shell.enableShadowVt(alloc);
        self.metrics = .{};
        self.terminal = .{};
    }

    fn deinit(self: *ScreenFixture, alloc: Allocator) void {
        self.shell.deinit(alloc);
        self.tmp.cleanup();
    }

    /// Closes the shell output and returns every byte written to it.
    fn output(self: *ScreenFixture, alloc: Allocator) ![]u8 {
        self.shell.stdout_file.close(io_mod.getIo());
        var file = try self.tmp.dir.openFile(io_mod.getIo(), "screen.out", .{});
        defer file.close(io_mod.getIo());
        return io_mod.readFileToEnd(alloc, &file, 1024);
    }
};

/// Alternate screen enter/leave pairs and mouse tracking enable/disable pairs.
fn expectScreenSequences(bytes: []const u8, alternate: usize, mouse: usize) !void {
    try std.testing.expectEqual(alternate, std.mem.count(u8, bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(alternate, std.mem.count(u8, bytes, "\x1b[?1049l"));
    try std.testing.expectEqual(mouse, std.mem.count(u8, bytes, "\x1b[?1000h"));
    try std.testing.expectEqual(mouse, std.mem.count(u8, bytes, "\x1b[?1006h"));
    try std.testing.expectEqual(mouse, std.mem.count(u8, bytes, "\x1b[?1000l"));
    try std.testing.expectEqual(mouse, std.mem.count(u8, bytes, "\x1b[?1006l"));
}

test "approval alternate screen lifecycle restores the shadow terminal once" {
    const alloc = std.testing.allocator;
    var f: ScreenFixture = undefined;
    try f.init(alloc, screen_test_layout, true);
    defer f.deinit(alloc);

    try writeLifecycleTerminalBytes(&f.shell, &f.metrics, "normal");
    try enterApprovalScreen(&f.terminal, &f.shell, &f.metrics);
    try enterApprovalScreen(&f.terminal, &f.shell, &f.metrics);
    try setApprovalScreenMouseTracking(&f.terminal, &f.shell, &f.metrics, true);
    try setApprovalScreenMouseTracking(&f.terminal, &f.shell, &f.metrics, true);
    try writeLifecycleTerminalBytes(&f.shell, &f.metrics, "approval");
    try leaveApprovalScreen(&f.terminal, &f.shell, &f.metrics);
    try leaveApprovalScreen(&f.terminal, &f.shell, &f.metrics);
    const bytes = try f.output(alloc);
    defer alloc.free(bytes);

    try expectScreenSequences(bytes, 1, 1);
    try std.testing.expect(!f.terminal.fileApprovalScreenActive());
    try std.testing.expect(!f.terminal.alternate_mouse_tracking_active);
    try std.testing.expectEqual(@as(u21, 'n'), f.shell.shadow_vt.?.cellAt(1, 1).?.codepoint);
}

test "approval inline restore keeps ownership armed until frame commit" {
    var terminal = TerminalState{
        .alternate_screen_owner = .file_approval,
        .alternate_mouse_tracking_active = true,
        .alternate_frame_layout = .{ .layout_id = 51 },
    };

    switch (approvalInlineRestoreTransition(&terminal)) {
        .none => return error.TestExpectedApprovalRestore,
        .restore_normal_screen => |restore| {
            try std.testing.expect(restore.mouse_tracking_active);
        },
    }
    try std.testing.expect(terminal.fileApprovalScreenActive());
    try std.testing.expect(terminal.alternate_mouse_tracking_active);
    try std.testing.expectEqual(@as(u64, 51), terminal.alternate_frame_layout.layout_id);

    commitApprovalInlineRestore(&terminal);
    try std.testing.expect(!terminal.fileApprovalScreenActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    try std.testing.expectEqual(@as(u64, 0), terminal.alternate_frame_layout.layout_id);
    try std.testing.expectEqual(
        terminal_diff.FrameTerminalTransition.none,
        approvalInlineRestoreTransition(&terminal),
    );
}

test "full transcript transitions own terminal and projection together" {
    const alloc = std.testing.allocator;
    var f: ScreenFixture = undefined;
    try f.init(alloc, screen_test_layout, true);
    defer f.deinit(alloc);
    const terminal = &f.terminal;
    const shell = &f.shell;
    const metrics = &f.metrics;

    // Opening is idempotent, resets the frame layout, and keeps native
    // selection by never enabling mouse tracking.
    try writeLifecycleTerminalBytes(shell, metrics, "normal");
    terminal.alternate_frame_layout.layout_id = 41;
    try openFullTranscript(alloc, terminal, shell, metrics);
    try std.testing.expectEqual(@as(u64, 0), terminal.alternate_frame_layout.layout_id);
    try writeLifecycleTerminalBytes(shell, metrics, "viewer");
    try openFullTranscript(alloc, terminal, shell, metrics);
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.active,
        fullTranscriptLifecycleState(terminal, shell),
    );
    try std.testing.expect(terminal.fullTranscriptScreenActive());
    try std.testing.expect(shell.fullTranscriptActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);

    // An approval that needs its own screen reuses the alternate screen.
    terminal.alternate_frame_layout.layout_id = 43;
    try handoffFullTranscriptToApproval(alloc, terminal, shell, metrics);
    try std.testing.expectEqual(@as(u64, 0), terminal.alternate_frame_layout.layout_id);
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.inactive,
        fullTranscriptLifecycleState(terminal, shell),
    );
    try std.testing.expect(terminal.fileApprovalScreenActive());
    try std.testing.expect(!shell.fullTranscriptActive());
    try std.testing.expect(terminal.alternate_mouse_tracking_active);
    try writeLifecycleTerminalBytes(shell, metrics, "approval");
    try leaveApprovalScreen(terminal, shell, metrics);
    try std.testing.expect(!terminal.fileApprovalScreenActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    try std.testing.expectEqual(@as(u21, 'n'), shell.shadow_vt.?.cellAt(1, 1).?.codepoint);

    try openFullTranscript(alloc, terminal, shell, metrics);
    try std.testing.expect(terminal.fullTranscriptScreenActive());
    try std.testing.expect(shell.fullTranscriptActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    shell.render_requests.clearReason(.footer);
    terminal.alternate_frame_layout.layout_id = 42;
    try closeFullTranscript(alloc, terminal, shell, metrics);
    try closeFullTranscript(alloc, terminal, shell, metrics);
    try std.testing.expectEqual(@as(u64, 0), terminal.alternate_frame_layout.layout_id);
    try std.testing.expect(!terminal.fullTranscriptScreenActive());
    try std.testing.expect(!shell.fullTranscriptActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    try std.testing.expect(!shell.transcript_band_dirty);
    try std.testing.expect(!shell.render_requests.hasReason(.transcript));
    try std.testing.expect(shell.render_requests.hasReason(.footer));

    try openFullTranscript(alloc, terminal, shell, metrics);
    shell.layout.cols += 1;
    shell.terminal_reset_pending = true;
    shell.resize_history_row_delta = 12;
    try closeFullTranscript(alloc, terminal, shell, metrics);
    try std.testing.expect(shell.transcript_band_dirty);
    try std.testing.expect(shell.render_requests.hasReason(.transcript));
    try std.testing.expect(shell.terminal_reset_pending);
    try std.testing.expectEqual(@as(?i32, null), shell.resize_history_row_delta);
    shell.layout.cols -= 1;
    shell.terminal_reset_pending = false;
    shell.transcript_band_dirty = false;
    shell.render_requests.clearReason(.transcript);

    try openFullTranscript(alloc, terminal, shell, metrics);
    shell.markTranscriptContentDirty();
    try closeFullTranscript(alloc, terminal, shell, metrics);
    try std.testing.expect(shell.transcript_band_dirty);
    try std.testing.expect(shell.render_requests.hasReason(.transcript));

    const bytes = try f.output(alloc);
    defer alloc.free(bytes);
    try expectScreenSequences(bytes, 4, 1);
}

test "full transcript drift recovery is explicit and scoped to lifecycle" {
    const alloc = std.testing.allocator;

    var terminal_only: ScreenFixture = undefined;
    try terminal_only.init(alloc, screen_test_layout, true);
    defer terminal_only.deinit(alloc);
    terminal_only.terminal.alternate_screen_owner = .full_transcript;
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.terminal_only,
        fullTranscriptLifecycleState(&terminal_only.terminal, &terminal_only.shell),
    );
    try std.testing.expect(try recoverFullTranscriptDriftBeforeRender(
        alloc,
        &terminal_only.terminal,
        &terminal_only.shell,
        &terminal_only.metrics,
    ));
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.inactive,
        fullTranscriptLifecycleState(&terminal_only.terminal, &terminal_only.shell),
    );
    const terminal_only_bytes = try terminal_only.output(alloc);
    defer alloc.free(terminal_only_bytes);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, terminal_only_bytes, ui_terminal.alternate_screen_leave_sequence),
    );

    // A projection without a terminal screen recovers without writing a leave.
    var projection_only: ScreenFixture = undefined;
    try projection_only.init(alloc, screen_test_layout, false);
    defer projection_only.deinit(alloc);
    try setFullTranscriptProjection(alloc, &projection_only.shell, .full);
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.projection_only,
        fullTranscriptLifecycleState(&projection_only.terminal, &projection_only.shell),
    );
    try std.testing.expect(try recoverFullTranscriptDriftBeforeRender(
        alloc,
        &projection_only.terminal,
        &projection_only.shell,
        &projection_only.metrics,
    ));
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.inactive,
        fullTranscriptLifecycleState(&projection_only.terminal, &projection_only.shell),
    );
    const projection_only_bytes = try projection_only.output(alloc);
    defer alloc.free(projection_only_bytes);
    try std.testing.expectEqual(
        @as(usize, 0),
        std.mem.count(u8, projection_only_bytes, ui_terminal.alternate_screen_leave_sequence),
    );
}

test "shutdown cleanup erases from footer frame top after frame commit" {
    const alloc = std.testing.allocator;
    var f: ScreenFixture = undefined;
    try f.init(alloc, .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    }, false);
    defer f.deinit(alloc);
    f.shell.sync_updates_enabled = false;
    f.shell.cursor_row = 6;
    f.shell.cursor_col = 1;
    f.shell.has_committed_frame = true;
    f.shell.footer_viewport.has_frame = true;
    f.shell.footer_viewport.geometry = .{
        .top = 21,
        .top_divider = 21,
        .input_base = 22,
        .bottom_divider = 23,
        .hint = 24,
    };

    emitShutdownCleanupAndResume(&f.shell, &f.metrics);
    const bytes = try f.output(alloc);
    defer alloc.free(bytes);

    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[6;1H\x1b[J") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[21;1H\x1b[J") != null);
}

test "shutdown stages are read from telemetry spans without a diagnostics sidecar" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(directory);
    const path = try std.fs.path.join(alloc, &.{ directory, "telemetry.jsonl" });
    defer alloc.free(path);
    const debug = telemetry.overrideDebugForTest(.{ .telemetry_log = path, .log_level = .info });
    defer debug.restore();
    const upload = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer upload.restore();
    var disabled = ShutdownStageTrace.init(false, null);
    disabled.mark("not_interactive");
    disabled.finish();
    try std.testing.expect(diagnostics_reader.lastShutdown(path) == null);
    var trace = ShutdownStageTrace.init(true, null);
    trace.mark("terminal_released");
    trace.mark("worker_thread_joined");
    trace.finish();
    trace.finish();
    const report = diagnostics_reader.lastShutdown(path) orelse return error.MissingShutdownSpan;
    try std.testing.expect(report.recorded_at_ms > 0);
    try std.testing.expectEqual(@as(usize, 3), report.stages_len);
    try std.testing.expectEqualStrings("terminal_released", report.stages[0].name());
    try std.testing.expectEqualStrings("worker_thread_joined", report.stages[1].name());
    try std.testing.expectEqualStrings("finalize", report.stages[2].name());
    try std.testing.expect(report.total_ms >= report.stages[1].total_ms);
}

test "unsaved session shutdown stages reach the profile log without session storage" {
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const debug = telemetry.overrideDebugForTest(.{ .log_level = .info });
    defer debug.restore();
    const upload = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer upload.restore();
    const consent = @import("../telemetry/consent.zig");
    const was_ephemeral = consent.isEphemeral();
    telemetry.setEphemeral(false);
    defer telemetry.setEphemeral(was_ephemeral);
    var previous_path_buffer: [telemetry.max_path_bytes]u8 = undefined;
    const previous_path = telemetry.logPathOverride(&previous_path_buffer);
    telemetry.setLogPath("");
    defer telemetry.setLogPath(previous_path);
    const home_dir = try std.Io.Dir.openDirAbsolute(std.testing.io, home.home, .{ .iterate = true });
    defer home_dir.close(std.testing.io);
    var profile = try io_mod.openOrCreateVerifiedPrivateDirFromDir(home_dir, ".reirin");
    defer profile.close();
    {
        const blocked = try profile.dir.createFile(std.testing.io, "sessions", .{ .permissions = io_mod.private_file_permissions });
        defer blocked.close(std.testing.io);
        try blocked.writeStreamingAll(std.testing.io, "blocked\n");
    }

    var trace = ShutdownStageTrace.init(true, "memory-only-session");
    trace.mark("terminal_released");
    trace.finish();
    const report = diagnostics_reader.latestShutdown(alloc) orelse return error.MissingShutdownSpan;
    try std.testing.expectEqual(@as(usize, 2), report.stages_len);
    try std.testing.expectEqualStrings("terminal_released", report.stages[0].name());
    try std.testing.expectEqualStrings("finalize", report.stages[1].name());
    try std.testing.expectError(error.FileNotFound, profile.dir.statFile(std.testing.io, "diagnostics", .{}));
    _ = try profile.dir.statFile(std.testing.io, "logs/telemetry.jsonl", .{});
    const sessions_path = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "sessions" });
    defer alloc.free(sessions_path);
    const blocked_bytes = try test_env.readAbsoluteFile(alloc, sessions_path, 64);
    defer alloc.free(blocked_bytes);
    try std.testing.expectEqualStrings("blocked\n", blocked_bytes);
}
