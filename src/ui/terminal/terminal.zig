const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../core/shared/types.zig");

pub const interactive_mode_enable_sequence = "\x1b[>4;2m\x1b[>1u\x1b[?2004h\x1b[?7l";
const tmux_interactive_mode_enable_sequence = "\x1b[>4;2m\x1b[?2004h\x1b[?7l";
pub const theme_notification_enable_sequence = "\x1b[?2031h";
pub const theme_notification_disable_sequence = "\x1b[?2031l";
pub const theme_color_scheme_query = "\x1b[?996n";
pub const theme_background_query = "\x1b]11;?\x1b\\";
pub const theme_response_fence_query = "\x1b[c";
pub const theme_background_query_with_fence = theme_background_query ++ theme_response_fence_query;
pub const alternate_screen_leave_sequence = "\x1b[?1049l";
pub const alternate_mouse_tracking_leave_sequence = "\x1b[?1000l\x1b[?1002l\x1b[?1006l";

pub fn alternateScreenLeaveSequence(mouse_tracking_active: bool) []const u8 {
    return if (mouse_tracking_active)
        alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence
    else
        alternate_screen_leave_sequence;
}

pub fn alternateScreenFrameRestoreSequence(mouse_tracking_active: bool) []const u8 {
    return if (mouse_tracking_active)
        alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence ++ "\x1b[?25l"
    else
        alternate_screen_leave_sequence ++ "\x1b[?25l";
}

pub fn interactiveModeEnableSequence(tmux: ?[]const u8) []const u8 {
    return if (tmux == null)
        interactive_mode_enable_sequence
    else
        tmux_interactive_mode_enable_sequence;
}

const windows = std.os.windows;

const ConsoleScreenBufferInfo = extern struct {
    size: windows.COORD,
    cursor_position: windows.COORD,
    attributes: windows.WORD,
    window: extern struct { left: i16, top: i16, right: i16, bottom: i16 },
    maximum_window_size: windows.COORD,
};

extern "kernel32" fn GetConsoleMode(windows.HANDLE, *windows.DWORD) callconv(.winapi) windows.BOOL;
extern "kernel32" fn SetConsoleMode(windows.HANDLE, windows.DWORD) callconv(.winapi) windows.BOOL;
extern "kernel32" fn GetConsoleCP() callconv(.winapi) windows.UINT;
extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) windows.UINT;
extern "kernel32" fn SetConsoleCP(windows.UINT) callconv(.winapi) windows.BOOL;
extern "kernel32" fn SetConsoleOutputCP(windows.UINT) callconv(.winapi) windows.BOOL;
extern "kernel32" fn GetConsoleScreenBufferInfo(windows.HANDLE, *ConsoleScreenBufferInfo) callconv(.winapi) windows.BOOL;

/// Console modes and code pages belong to the attached console, not the process.
/// Restore the exact captured values when leaving the UI or after partial setup.
pub const WindowsConsoleState = struct {
    input_mode: windows.DWORD,
    output_mode: windows.DWORD,
    input_code_page: windows.UINT,
    output_code_page: windows.UINT,

    pub fn capture(input: windows.HANDLE) !WindowsConsoleState {
        var state: WindowsConsoleState = undefined;
        if (!GetConsoleMode(input, &state.input_mode).toBool() or
            !GetConsoleMode(std.Io.File.stdout().handle, &state.output_mode).toBool())
            return error.NotATerminal;
        state.input_code_page = GetConsoleCP();
        state.output_code_page = GetConsoleOutputCP();
        if (state.input_code_page == 0 or state.output_code_page == 0)
            return error.UnableToReadConsoleCodePage;
        return state;
    }

    pub fn enable(self: WindowsConsoleState, input: windows.HANDLE) !void {
        errdefer self.restore(input);
        // VT input, with line editing, echo, Ctrl-C processing, window/mouse
        // records and Quick Edit disabled. Resize is polled from the viewport.
        const input_mode = (self.input_mode | 0x0200 | 0x0080) & ~@as(windows.DWORD, 0x0001 | 0x0002 | 0x0004 | 0x0008 | 0x0010 | 0x0040);
        if (!SetConsoleMode(input, input_mode).toBool() or
            !SetConsoleMode(std.Io.File.stdout().handle, self.output_mode | 0x0001 | windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING).toBool())
            return error.UnableToSetConsoleMode;
        if (!SetConsoleCP(65001).toBool() or !SetConsoleOutputCP(65001).toBool())
            return error.UnableToSetConsoleCodePage;
    }

    pub fn restore(self: WindowsConsoleState, input: windows.HANDLE) void {
        _ = SetConsoleMode(input, self.input_mode);
        _ = SetConsoleMode(std.Io.File.stdout().handle, self.output_mode);
        _ = SetConsoleCP(self.input_code_page);
        _ = SetConsoleOutputCP(self.output_code_page);
    }
};

pub fn queryLayout(fd: std.posix.fd_t, footer_rows: u16) !types.Layout {
    if (comptime builtin.os.tag == .windows) {
        var info: ConsoleScreenBufferInfo = undefined;
        if (!GetConsoleScreenBufferInfo(std.Io.File.stdout().handle, &info).toBool())
            return error.UnableToReadTerminalSize;
        const rows = @as(i32, info.window.bottom) - info.window.top + 1;
        const cols = @as(i32, info.window.right) - info.window.left + 1;
        if (rows <= 0 or cols <= 0) return error.UnableToReadTerminalSize;
        return layoutFromSize(@intCast(rows), @intCast(cols), footer_rows);
    }
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };

    const req: c_int = @intCast(std.c.T.IOCGWINSZ);
    const rc = std.c.ioctl(fd, req, &ws);
    if (rc == -1 or ws.row == 0 or ws.col == 0) {
        return error.UnableToReadTerminalSize;
    }
    return layoutFromSize(ws.row, ws.col, footer_rows);
}

pub fn layoutFromSize(rows: u16, cols: u16, footer_rows: u16) !types.Layout {
    if (rows <= footer_rows) return error.TerminalTooSmall;

    return .{
        .rows = rows,
        .cols = cols,
        .content_bottom = rows - footer_rows,
        .divider_top_row = rows - 3,
        .input_row = rows - 2,
        .divider_bottom_row = rows - 1,
        .hint_row = rows,
    };
}

pub fn isInvalidLayoutError(err: anyerror) bool {
    return err == error.UnableToReadTerminalSize or err == error.TerminalTooSmall;
}

pub fn moveCursorSequence(buf: []u8, row: u16, col: u16) ![]const u8 {
    return std.fmt.bufPrint(buf, "\x1b[{d};{d}H", .{ row, col });
}

test "layoutFromSize rejects terminal dimensions without content space" {
    try std.testing.expectError(error.TerminalTooSmall, layoutFromSize(4, 80, 4));
}
