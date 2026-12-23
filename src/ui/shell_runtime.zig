const std = @import("std");
const mem_utils = @import("../core/shared/mem_utils.zig");
const activity_runtime = @import("../core/output/activity_runtime.zig");
const builtin = @import("builtin");
const termios_cc = @import("../core/shared/termios_cc.zig");
const telemetry = @import("../core/telemetry/telemetry.zig");
const io_mod = @import("../core/shared/io.zig");
const types = @import("../core/shared/types.zig");
const transcript_runtime = @import("transcript/runtime.zig");
const frame_layout = @import("render_engine/frame_layout.zig");
const cursor_probe = @import("terminal/cursor_probe.zig");
const resize_runtime = @import("resize_runtime.zig");
const ui_terminal = @import("terminal/terminal.zig");
const wasm_terminal = if (builtin.os.tag == .wasi) @import("terminal/wasm_terminal.zig") else struct {};
const ui_wake = @import("../core/shared/ui_wake.zig");
const i18n = @import("../core/i18n/i18n.zig");

const Allocator = std.mem.Allocator;
const Layout = types.Layout;
const Metrics = types.Metrics;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;

const supports_test_pty = switch (builtin.os.tag) {
    .linux,
    .macos,
    .freebsd,
    .netbsd,
    .openbsd,
    => true,
    else => false,
};

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]u8;

pub const supports_resize_signal = resize_runtime.supports_resize_signal;
pub const ResizeHandler = switch (builtin.os.tag) {
    .wasi => *const fn () callconv(.c) void,
    // Windows has no SIGWINCH; the event loop polls the console viewport, so
    // the handler keeps the native launch signature but is never installed.
    .windows => *const fn (std.posix.SIG) callconv(.c) void,
    else => std.posix.Sigaction.handler_fn,
};
pub const ResizeApprovalInterlock = resize_runtime.ResizeApprovalInterlock;
pub const RedrawMode = resize_runtime.RedrawMode;

pub const PollResult = struct {
    readable: bool = false,
    hung_up: bool = false,
    has_error: bool = false,

    pub fn closed(self: PollResult) bool {
        return self.hung_up or self.has_error;
    }
};

pub const CursorPosition = cursor_probe.Position;

pub const AlternateScreenOwner = enum {
    none,
    file_approval,
    full_transcript,
    catalog_menu,
    crew_view,
    visual_viewer,
};

pub const TerminalState = struct {
    locale: i18n.Locale = .en,
    stdin_fd: std.posix.fd_t = if (builtin.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else std.posix.STDIN_FILENO,
    original_termios: if (builtin.os.tag == .windows) ui_terminal.WindowsConsoleState else std.posix.termios = undefined,
    raw_enabled: bool = false,
    alternate_screen_owner: AlternateScreenOwner = .none,
    alternate_frame_layout: frame_layout.CommittedLayoutSnapshot = .{},
    alternate_mouse_tracking_active: bool = false,
    signal_handler_installed: bool = false,
    old_winch_action: ?std.posix.Sigaction = null,
    graphics_capabilities: @import("terminal/graphics_protocol.zig").GraphicsCapabilities = .{},

    pub fn fileApprovalScreenActive(self: TerminalState) bool {
        return self.alternate_screen_owner == .file_approval;
    }

    pub fn fullTranscriptScreenActive(self: TerminalState) bool {
        return self.alternate_screen_owner == .full_transcript;
    }

    pub fn catalogMenuScreenActive(self: TerminalState) bool {
        return self.alternate_screen_owner == .catalog_menu;
    }

    pub fn crewViewScreenActive(self: TerminalState) bool {
        return self.alternate_screen_owner == .crew_view;
    }

    pub fn visualViewerScreenActive(self: TerminalState) bool {
        return self.alternate_screen_owner == .visual_viewer;
    }

    pub fn ensureInteractive(self: TerminalState) !void {
        if (comptime builtin.os.tag == .wasi) return;
        if (comptime builtin.os.tag == .windows) {
            _ = try ui_terminal.WindowsConsoleState.capture(self.stdin_fd);
            return;
        }
        if (std.c.isatty(self.stdin_fd) == 0 or std.c.isatty(std.posix.STDOUT_FILENO) == 0) {
            return error.NotATerminal;
        }
    }

    pub fn captureOriginalTermios(self: *TerminalState) !void {
        if (comptime builtin.os.tag == .wasi) return;
        if (comptime builtin.os.tag == .windows) {
            self.original_termios = try ui_terminal.WindowsConsoleState.capture(self.stdin_fd);
            return;
        }
        self.original_termios = try std.posix.tcgetattr(self.stdin_fd);
    }

    pub fn enableRawMode(self: *TerminalState) !void {
        if (comptime builtin.os.tag == .wasi) {
            self.raw_enabled = true;
            return;
        }
        if (comptime builtin.os.tag == .windows) {
            try self.original_termios.enable(self.stdin_fd);
            self.raw_enabled = true;
            return;
        }
        var raw = self.original_termios;

        raw.iflag.BRKINT = false;
        raw.iflag.IGNCR = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INLCR = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.iflag.IXOFF = false;

        raw.cflag.CSIZE = .CS8;

        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;

        const vmin_idx = termios_cc.vminIndex();
        const vtime_idx = termios_cc.vtimeIndex();
        raw.cc[vmin_idx] = 1;
        raw.cc[vtime_idx] = 0;

        try std.posix.tcsetattr(self.stdin_fd, .NOW, raw);
        self.raw_enabled = true;
    }

    pub fn disableRawMode(self: *TerminalState) void {
        if (!self.raw_enabled) return;
        if (comptime builtin.os.tag == .windows) {
            self.original_termios.restore(self.stdin_fd);
        } else if (comptime builtin.os.tag != .wasi) {
            // The PTY can disappear during teardown; don't use the POSIX
            // wrapper, which panics on some restoration failures.
            while (std.posix.errno(std.c.tcsetattr(self.stdin_fd, .FLUSH, &self.original_termios)) == .INTR) {}
        }
        self.raw_enabled = false;
    }

    pub fn installResizeSignal(self: *TerminalState, handler: ResizeHandler) void {
        if (!supports_resize_signal) return;

        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = handler },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESTART,
        };

        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.WINCH, &act, &old);
        self.old_winch_action = old;
        self.signal_handler_installed = true;
    }

    pub fn uninstallResizeSignal(self: *TerminalState) void {
        if (!supports_resize_signal or !self.signal_handler_installed) return;
        if (self.old_winch_action) |old| {
            std.posix.sigaction(std.posix.SIG.WINCH, &old, null);
        }
        self.signal_handler_installed = false;
    }

    pub fn queryLayout(self: TerminalState, footer_rows: u16) !Layout {
        return if (comptime builtin.os.tag == .wasi)
            wasm_terminal.queryLayout(footer_rows)
        else
            ui_terminal.queryLayout(self.stdin_fd, footer_rows);
    }

    // Every probe goes to the app's terminal sink (`shell.stdout_file`), the
    // same file every frame and lifecycle byte reaches.
    pub fn queryCursorPosition(self: TerminalState, out: std.Io.File) !CursorPosition {
        if (comptime builtin.os.tag == .wasi) {
            // JavaScript hosts provide a fresh terminal surface rather than an
            // existing shell viewport, so there are no launch rows to preserve.
            return .{ .row = 1, .col = 1 };
        }
        try out.writeStreamingAll(io_mod.getIo(), "\x1b[6n");

        var buf: [64]u8 = undefined;
        var len: usize = 0;
        const deadline_ms = io_mod.milliTimestamp() + 100;

        while (len < buf.len) {
            const now_ms = io_mod.milliTimestamp();
            if (now_ms >= deadline_ms) break;

            const remaining_ms: i32 = @intCast(deadline_ms - now_ms);
            const poll = try self.pollInput(remaining_ms);
            if (poll.closed() or !poll.readable) break;

            const n = try self.read(buf[len .. len + 1]);
            if (n == 0) break;
            len += n;
            if (cursor_probe.findPositionResponse(buf[0..len]) != null) break;
        }

        return cursor_probe.parsePositionResponse(buf[0..len]);
    }

    pub fn clearTmuxScreenAndHistory(_: *TerminalState, alloc: Allocator, out: std.Io.File) void {
        if (comptime builtin.is_test) return;
        if (io_mod.getenv("TMUX") == null) return;
        const pane = io_mod.getenv("TMUX_PANE") orelse return;

        out.writeStreamingAll(io_mod.getIo(), "\x1b[0m\x1b[2J\x1b[3J\x1b[H") catch |err| {
            telemetry.log(.debug, "resize", .{}, "tmux_clear_screen_failed pane={s} err={s}", .{ pane, @errorName(err) });
            return;
        };
        waitForTmuxScreenClear(alloc, pane) catch |err| {
            telemetry.log(.debug, "resize", .{}, "tmux_clear_screen_check_failed pane={s} err={s}", .{ pane, @errorName(err) });
            return;
        };
        clearTmuxHistoryForPane(alloc, pane);
    }

    pub fn requestResizeCursorPosition(
        _: TerminalState,
        out: std.Io.File,
        protocol: cursor_probe.Protocol,
    ) !void {
        try out.writeStreamingAll(io_mod.getIo(), cursor_probe.queryBytes(protocol));
    }

    pub fn enableThemeNotifications(_: TerminalState, out: std.Io.File) !void {
        try out.writeStreamingAll(io_mod.getIo(), ui_terminal.theme_notification_enable_sequence);
    }

    pub fn requestThemeColorScheme(_: TerminalState, out: std.Io.File) !void {
        try out.writeStreamingAll(io_mod.getIo(), ui_terminal.theme_color_scheme_query);
    }

    pub fn requestThemeResponseFence(_: TerminalState, out: std.Io.File) !void {
        try out.writeStreamingAll(io_mod.getIo(), ui_terminal.theme_response_fence_query);
    }

    pub fn requestThemeBackground(_: TerminalState, out: std.Io.File) !void {
        try out.writeStreamingAll(io_mod.getIo(), ui_terminal.theme_background_query_with_fence);
    }

    pub fn read(self: TerminalState, out: []u8) !usize {
        if (comptime builtin.os.tag == .wasi) {
            return std.Io.File.stdin().readStreaming(io_mod.getIo(), &.{out});
        }
        if (comptime builtin.os.tag == .windows) return windows_console_input.read(self.stdin_fd, out);
        return std.posix.read(self.stdin_fd, out);
    }

    pub fn pollInput(self: TerminalState, timeout_ms: i32) !PollResult {
        if (comptime builtin.os.tag == .wasi) {
            return switch (wasm_terminal.pollInput(timeout_ms)) {
                1 => .{ .readable = true },
                -1 => .{ .hung_up = true },
                else => .{},
            };
        }
        if (comptime builtin.os.tag == .windows) return windows_console_input.wait(self.stdin_fd, null, timeout_ms);
        var fds = [_]std.posix.pollfd{.{
            .fd = self.stdin_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};

        _ = try std.posix.poll(&fds, timeout_ms);
        const revents = fds[0].revents;
        return .{
            .readable = (revents & std.posix.POLL.IN) != 0,
            .hung_up = (revents & std.posix.POLL.HUP) != 0,
            .has_error = (revents & std.posix.POLL.ERR) != 0,
        };
    }

    /// Like `pollInput`, but also returns (not readable) when `wake` is
    /// signalled, so other threads can end a blocking wait. The caller
    /// drains `wake` before its next fact collection.
    pub fn waitInput(self: TerminalState, timeout_ms: i32, wake: *ui_wake.WakeSignal) !PollResult {
        if (comptime builtin.os.tag == .wasi) return self.pollInput(timeout_ms);
        const wake_fd = wake.pollFd() orelse return self.pollInput(timeout_ms);
        if (comptime builtin.os.tag == .windows) return windows_console_input.wait(self.stdin_fd, wake_fd, timeout_ms);
        var fds = [_]std.posix.pollfd{
            .{ .fd = self.stdin_fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = wake_fd, .events = std.posix.POLL.IN, .revents = 0 },
        };
        _ = try std.posix.poll(&fds, timeout_ms);
        const revents = fds[0].revents;
        return .{
            .readable = (revents & std.posix.POLL.IN) != 0,
            .hung_up = (revents & std.posix.POLL.HUP) != 0,
            .has_error = (revents & std.posix.POLL.ERR) != 0,
        };
    }
};

/// Windows console input is a queue of INPUT_RECORDs, not a byte stream. The
/// input HANDLE stays signaled while any record is queued, including records a
/// raw `ReadFile` skips (key-ups, modifier presses, focus and menu events), so
/// a signaled handle alone would let `read` block. `wait` discards leading
/// records that cannot produce bytes, mirroring conhost's raw-read filter
/// (`GetChar` in src/host/stream.cpp), before it reports input readable.
const windows_console_input = struct {
    const windows = std.os.windows;

    const key_event: windows.WORD = 0x0001;
    const vk_menu: windows.WORD = 0x12;
    const alt_pressed: windows.DWORD = 0x0001 | 0x0002;
    const ctrl_pressed: windows.DWORD = 0x0004 | 0x0008;
    const shift_pressed: windows.DWORD = 0x0010;
    const infinite: windows.DWORD = 0xFFFF_FFFF;
    const wait_timeout: windows.DWORD = 258;

    const KeyEventRecord = extern struct {
        key_down: windows.BOOL,
        repeat_count: windows.WORD,
        virtual_key_code: windows.WORD,
        virtual_scan_code: windows.WORD,
        unicode_char: windows.WCHAR,
        control_key_state: windows.DWORD,
    };

    const InputRecord = extern struct {
        event_type: windows.WORD,
        event: extern union {
            key: KeyEventRecord,
            /// MOUSE_EVENT_RECORD, the largest member, is 16 bytes.
            raw: [16]u8,
        },
    };

    comptime {
        std.debug.assert(@sizeOf(InputRecord) == 20);
    }

    extern "kernel32" fn PeekConsoleInputW(input: windows.HANDLE, buffer: [*]InputRecord, length: windows.DWORD, count: *windows.DWORD) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn ReadConsoleInputW(input: windows.HANDLE, buffer: [*]InputRecord, length: windows.DWORD, count: *windows.DWORD) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn WaitForMultipleObjects(count: windows.DWORD, handles: [*]const windows.HANDLE, wait_all: windows.BOOL, milliseconds: windows.DWORD) callconv(.winapi) windows.DWORD;
    extern "user32" fn VkKeyScanW(ch: windows.WCHAR) callconv(.winapi) windows.SHORT;

    /// UTF-8 continuation bytes conhost still caches after a raw read filled
    /// the buffer mid-character. Its input handle is already reset and a
    /// record peek would switch its reading mode and drop that cache, so these
    /// bytes are readable without waiting. A process has one console input
    /// buffer, read only by the UI thread.
    var pending_continuations: u8 = 0;

    const Signaled = enum { input, wake, timeout };
    const QueueState = enum { stream_input, empty, failed };

    fn read(input: windows.HANDLE, out: []u8) !usize {
        const file: std.Io.File = .{ .handle = input, .flags = .{ .nonblocking = false } };
        const len = file.readStreaming(io_mod.getIo(), &.{out}) catch |err| switch (err) {
            error.EndOfStream => return 0,
            else => |e| return e,
        };
        for (out[0..len]) |byte| {
            pending_continuations = if (byte & 0xC0 == 0x80)
                pending_continuations -| 1
            else
                @as(u8, std.unicode.utf8ByteSequenceLength(byte) catch 1) - 1;
        }
        return len;
    }

    /// `timeout_ms` < 0 waits indefinitely, 0 checks without blocking. A
    /// signaled `wake` returns not readable; the wait consumed the auto-reset
    /// event and the event loop collects facts next. Input is checked first
    /// so a ready console wins and a simultaneous wake stays pending.
    fn wait(input: windows.HANDLE, wake: ?windows.HANDLE, timeout_ms: i32) !PollResult {
        if (pending_continuations != 0) return .{ .readable = true };
        const deadline_ms: ?i64 = if (timeout_ms > 0) io_mod.awakeMillis() + timeout_ms else null;
        var zero_key: ?u16 = null;
        while (true) {
            const wait_ms: ?windows.DWORD = if (timeout_ms < 0)
                null
            else if (deadline_ms) |deadline|
                @intCast(@max(deadline - io_mod.awakeMillis(), 0))
            else
                0;
            switch (try waitHandles(input, wake, wait_ms)) {
                .input => switch (discardUntilStreamInput(input, &zero_key)) {
                    .stream_input => return .{ .readable = true },
                    // Only skipped records were queued; wait out the rest.
                    .empty => if (wait_ms == 0) return .{},
                    .failed => return .{ .has_error = true },
                },
                .wake, .timeout => return .{},
            }
        }
    }

    /// Index 0 is the console input handle, signaled while records are
    /// queued; index 1 is the optional auto-reset wake event.
    fn waitHandles(input: windows.HANDLE, wake: ?windows.HANDLE, wait_ms: ?windows.DWORD) !Signaled {
        const handles = [_]windows.HANDLE{ input, wake orelse input };
        const count: windows.DWORD = if (wake == null) 1 else 2;
        switch (WaitForMultipleObjects(count, &handles, .FALSE, wait_ms orelse infinite)) {
            0 => return .input,
            1 => return .wake,
            wait_timeout => return .timeout,
            else => return windows.unexpectedError(windows.GetLastError()),
        }
    }

    fn discardUntilStreamInput(input: windows.HANDLE, zero_key: *?u16) QueueState {
        var records: [32]InputRecord = undefined;
        while (true) {
            var count: windows.DWORD = 0;
            if (!PeekConsoleInputW(input, &records, records.len, &count).toBool()) return .failed;
            if (count == 0) return .empty;
            for (records[0..count]) |record| {
                if (producesStreamInput(record, zero_key)) return .stream_input;
            }
            // Only this thread consumes records, so the peeked prefix is
            // still at the front; later arrivals stay queued.
            var discarded: windows.DWORD = 0;
            if (!ReadConsoleInputW(input, &records, count, &discarded).toBool()) return .failed;
        }
    }

    /// Whether conhost's raw read returns a character for `record`. Raw mode
    /// enables VT input, which also forwards Escape and LF key presses.
    fn producesStreamInput(record: InputRecord, zero_key: *?u16) bool {
        if (record.event_type != key_event) return false;
        const key = record.event.key;
        const down = key.key_down.toBool();
        if (key.unicode_char != 0) {
            // An Alt release carries the Alt+Numpad composed character.
            if (down or key.virtual_key_code == vk_menu) return true;
            return false;
        }
        if (!down) return false;
        // NUL comes from the key that types U+0000 on the active layout.
        const zero = zero_key.* orelse zero: {
            const scan: u16 = @bitCast(VkKeyScanW(0));
            zero_key.* = scan;
            break :zero scan;
        };
        const state = key.control_key_state;
        return key.virtual_key_code == zero & 0xFF and
            (state & alt_pressed != 0) == (zero & 0x400 != 0) and
            (state & ctrl_pressed != 0) == (zero & 0x200 != 0) and
            (state & shift_pressed != 0) == (zero & 0x100 != 0);
    }
};

fn clearTmuxHistoryForPane(alloc: Allocator, pane: []const u8) void {
    runTmuxHistoryClear(alloc, pane) catch |err| {
        telemetry.log(
            .debug,
            "resize",
            .{},
            "tmux_clear_history_failed pane={s} err={s}",
            .{ pane, @errorName(err) },
        );
        return;
    };
    telemetry.log(.debug, "resize", .{}, "tmux_clear_history_complete pane={s}", .{pane});
}

fn waitForTmuxScreenClear(alloc: Allocator, pane: []const u8) !void {
    for (0..5) |attempt| {
        const clear = try tmuxScreenIsClear(alloc, pane);
        if (clear) return;
        if (attempt + 1 < 5) try io_mod.sleep(5 * std.time.ns_per_ms);
    }
    telemetry.log(.debug, "resize", .{}, "tmux_clear_screen_timeout pane={s}", .{pane});
}

fn tmuxScreenIsClear(alloc: Allocator, pane: []const u8) !bool {
    const result = try std.process.run(alloc, io_mod.getIo(), .{
        .argv = &.{ "tmux", "capture-pane", "-p", "-t", pane },
    });
    defer mem_utils.free(alloc, result.stdout);
    defer mem_utils.free(alloc, result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.TmuxCapturePaneFailed;
    return std.mem.trim(u8, result.stdout, " \t\r\n").len == 0;
}

fn runTmuxHistoryClear(alloc: Allocator, pane: []const u8) !void {
    const result = try std.process.run(alloc, io_mod.getIo(), .{
        .argv = &.{ "tmux", "clear-history", "-t", pane },
    });
    defer mem_utils.free(alloc, result.stdout);
    defer mem_utils.free(alloc, result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.TmuxClearHistoryFailed;
}

pub fn detectSyncUpdatesEnabled(override: ?bool) bool {
    return override orelse syncUpdatesEnabledForValues(io_mod.getenv("FLASH_SYNC_UPDATES"), io_mod.getenv("TERM"));
}

pub fn detectHistoryResetUsesRis(_: Allocator) bool {
    return historyResetUsesRisForValues(
        io_mod.getenv("TERM_PROGRAM"),
        io_mod.getenv("TMUX"),
    );
}

pub fn applyToolLifecyclePreservingNormalBufferAnchor(
    alloc: Allocator,
    shell: anytype,
    event: types.ToolLifecycleEvent,
) !?types.ToolActivityKind {
    return shell.applyToolLifecyclePreservingNormalBufferAnchor(alloc, event);
}

pub fn activityProjection(
    shell: anytype,
) activity_runtime.ActivityProjection {
    return shell.activityProjection();
}

pub fn activeToolActivityCount(shell: anytype) usize {
    return shell.activeToolActivityCount();
}

pub fn presentActiveToolCancellation(
    alloc: Allocator,
    shell: anytype,
) !bool {
    return shell.presentActiveToolCancellation(alloc);
}

pub fn writeTurnCancellation(
    alloc: Allocator,
    shell: anytype,
    metrics: *Metrics,
    record: bool,
) !void {
    try shell.writeTurnCancellation(alloc, metrics, record);
}

pub fn requestRedraw(
    shell: *TranscriptRuntime,
    mode: RedrawMode,
) !void {
    return resize_runtime.requestRedraw(shell, mode);
}

pub fn collectResizeFacts(
    terminal: TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    probe: *cursor_probe.Parser,
    resize_interlock: *ResizeApprovalInterlock,
    footer_rows: u16,
    debounce_ms: i64,
    cursor_probe_allowed: bool,
) !void {
    return resize_runtime.collectResizeFacts(
        terminal,
        shell,
        metrics,
        probe,
        resize_interlock,
        footer_rows,
        debounce_ms,
        cursor_probe_allowed,
    );
}

pub fn admitResizeSignal(
    shell: *TranscriptRuntime,
    resize_interlock: *ResizeApprovalInterlock,
    now_ms: i64,
    debounce_ms: i64,
    source: []const u8,
) bool {
    return resize_runtime.admitResizeSignal(
        shell,
        resize_interlock,
        now_ms,
        debounce_ms,
        source,
    );
}

pub fn resizeLifecycleIdle(shell: anytype) bool {
    return resize_runtime.lifecycleIdle(shell);
}

pub fn resizeBlocksFrameCommit(shell: anytype) bool {
    return resize_runtime.blocksFrameCommit(shell);
}

pub const ResizeFrameCommit = resize_runtime.FrameCommit;

pub fn pendingResizeFrameCommit(shell: anytype, resize_reason: bool) ResizeFrameCommit {
    return resize_runtime.pendingFrameCommit(shell, resize_reason);
}

pub fn acknowledgeResizeFrameCommit(shell: anytype, commit: ResizeFrameCommit) void {
    resize_runtime.acknowledgeFrameCommit(shell, commit);
}

pub fn completeResizeCursorProbe(
    shell: *TranscriptRuntime,
    position: CursorPosition,
) void {
    resize_runtime.completeResizeCursorProbe(shell, position);
}

pub fn suspendResizeCursorProbeForPaste(probe: *cursor_probe.Parser) void {
    return resize_runtime.suspendResizeCursorProbeForPaste(probe);
}

pub fn resumeResizeCursorProbeAfterPaste(probe: *cursor_probe.Parser, now_ms: i64) void {
    return resize_runtime.resumeResizeCursorProbeAfterPaste(probe, now_ms);
}

pub fn applyResizeWithLayout(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    new_layout: Layout,
    settled: bool,
) !void {
    return resize_runtime.applyResizeWithLayout(shell, metrics, new_layout, settled);
}

fn syncUpdatesEnabledForValues(override: ?[]const u8, term: ?[]const u8) bool {
    if (override) |value| {
        if (std.ascii.eqlIgnoreCase(value, "0") or
            std.ascii.eqlIgnoreCase(value, "false") or
            std.ascii.eqlIgnoreCase(value, "off"))
        {
            return false;
        }
        if (std.ascii.eqlIgnoreCase(value, "1") or
            std.ascii.eqlIgnoreCase(value, "true") or
            std.ascii.eqlIgnoreCase(value, "on"))
        {
            return true;
        }
    }

    if (term) |value| {
        if (std.mem.eql(u8, value, "dumb")) return false;
    }

    return true;
}

fn historyResetUsesRisForValues(term_program: ?[]const u8, tmux: ?[]const u8) bool {
    return tmux == null and
        term_program != null and
        std.mem.eql(u8, term_program.?, "Apple_Terminal");
}

test "sync updates override beats dumb term" {
    try std.testing.expect(syncUpdatesEnabledForValues("on", "dumb"));
    try std.testing.expect(!syncUpdatesEnabledForValues("off", "xterm-256color"));
    try std.testing.expect(!syncUpdatesEnabledForValues(null, "dumb"));
}

const TestPty = struct {
    master: std.posix.fd_t,
    slave: std.posix.fd_t,

    fn open() !TestPty {
        const flags = std.posix.O{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        };
        const flags_int: c_int = @bitCast(flags);
        const master_fd = posix_openpt(flags_int);
        if (master_fd < 0) return error.PtyUnavailable;
        errdefer closeTestFd(master_fd);

        if (grantpt(master_fd) != 0) return error.PtyUnavailable;
        if (unlockpt(master_fd) != 0) return error.PtyUnavailable;
        const slave_name = ptsname(master_fd) orelse return error.PtyUnavailable;
        const slave_fd = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, flags, 0);
        errdefer closeTestFd(slave_fd);

        return .{
            .master = master_fd,
            .slave = slave_fd,
        };
    }

    fn close(self: TestPty) void {
        closeTestFd(self.master);
        closeTestFd(self.slave);
    }
};

fn closeTestFd(fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(io_mod.getIo());
}

test "enableRawMode preserves already queued input" {
    if (!supports_test_pty) return @import("test_tier").skip(.platform_unsupported, "raw mode test requires a native POSIX PTY");

    const pty = try TestPty.open();
    defer pty.close();

    var original = try std.posix.tcgetattr(pty.slave);
    original.lflag.ECHO = false;
    original.lflag.ICANON = false;
    original.lflag.ISIG = false;
    const vmin_idx = termios_cc.vminIndex();
    const vtime_idx = termios_cc.vtimeIndex();
    original.cc[vmin_idx] = 1;
    original.cc[vtime_idx] = 0;
    try std.posix.tcsetattr(pty.slave, .NOW, original);

    var terminal = TerminalState{ .stdin_fd = pty.slave };
    try terminal.captureOriginalTermios();

    const queued = [_]u8{3};
    try (std.Io.File{
        .handle = pty.master,
        .flags = .{ .nonblocking = false },
    }).writeStreamingAll(io_mod.getIo(), &queued);

    try terminal.enableRawMode();
    defer terminal.disableRawMode();

    var fds = [_]std.posix.pollfd{.{
        .fd = pty.slave,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 100));
    try std.testing.expect((fds[0].revents & std.posix.POLL.IN) != 0);

    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try std.posix.read(pty.slave, &buf));
    try std.testing.expectEqual(@as(u8, 3), buf[0]);
}

test "enableRawMode preserves carriage return input" {
    if (!supports_test_pty) return @import("test_tier").skip(.platform_unsupported, "raw mode test requires a native POSIX PTY");

    const pty = try TestPty.open();
    defer pty.close();

    var original = try std.posix.tcgetattr(pty.slave);
    original.iflag.IGNCR = true;
    original.iflag.ICRNL = true;
    original.iflag.INLCR = true;
    try std.posix.tcsetattr(pty.slave, .NOW, original);

    var terminal = TerminalState{ .stdin_fd = pty.slave };
    try terminal.captureOriginalTermios();
    try terminal.enableRawMode();
    defer terminal.disableRawMode();

    const raw = try std.posix.tcgetattr(pty.slave);
    try std.testing.expect(!raw.iflag.IGNCR);
    try std.testing.expect(!raw.iflag.ICRNL);
    try std.testing.expect(!raw.iflag.INLCR);

    const enter = [_]u8{'\r'};
    try (std.Io.File{
        .handle = pty.master,
        .flags = .{ .nonblocking = false },
    }).writeStreamingAll(io_mod.getIo(), &enter);

    var fds = [_]std.posix.pollfd{.{
        .fd = pty.slave,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 100));
    try std.testing.expect((fds[0].revents & std.posix.POLL.IN) != 0);

    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try std.posix.read(pty.slave, &buf));
    try std.testing.expectEqual(@as(u8, '\r'), buf[0]);
}

test "disableRawMode tolerates a hung-up PTY" {
    if (!supports_test_pty) return @import("test_tier").skip(.platform_unsupported, "raw mode test requires a native POSIX PTY");

    const pty = try TestPty.open();
    defer closeTestFd(pty.slave);
    var terminal = TerminalState{ .stdin_fd = pty.slave };
    {
        errdefer closeTestFd(pty.master);
        try terminal.captureOriginalTermios();
        try terminal.enableRawMode();
    }
    closeTestFd(pty.master);
    terminal.disableRawMode();
    try std.testing.expect(!terminal.raw_enabled);
}
