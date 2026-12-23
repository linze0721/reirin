const std = @import("std");
const shared_theme = @import("../../shared/theme.zig");
const Allocator = std.mem.Allocator;

pub const bold_open = "\x1b[1m";
pub const bold_close = "\x1b[22m";
pub const italic_open = "\x1b[3m";
pub const italic_close = "\x1b[23m";
pub const dim_open = "\x1b[2m";
pub const dim_close = "\x1b[22m";
pub const underline_open = "\x1b[4m";
pub const underline_close = "\x1b[24m";
pub var task_completed_open: []const u8 = shared_theme.reirin_dark.task_completed_open;
pub var task_completed_close: []const u8 = "\x1b[39m";
pub const strike_open = "\x1b[9m";
pub const strike_close = "\x1b[29m";
pub var inline_code_open: []const u8 = shared_theme.reirin_dark.inline_code_open;
pub var inline_code_close: []const u8 = "\x1b[39m";

pub fn setInlineCodeTheme(light: bool) void {
    applyTheme(shared_theme.builtin(light));
}

pub fn applyTheme(theme: shared_theme.Theme) void {
    inline_code_open = theme.inline_code_open;
    task_completed_open = theme.task_completed_open;
    // Themed slots may carry bold/italic/background; the close must reset
    // everything the open sets or attributes bleed into following text.
    inline_code_close = shared_theme.closingFor(theme.inline_code_open);
    task_completed_close = shared_theme.closingFor(theme.task_completed_open);
}

/// Table columns are separated by whitespace, not vertical rules.
pub const table_column_sep = "  ";
pub const table_horiz = "─";
pub const vertical_rule_prefix = "\xe2\x94\x82 ";
pub const bullet_marker = "\xe2\x80\xa2 ";
pub const task_pending_marker = "\xe2\x98\x90";
pub const task_completed_marker = "\xe2\x9c\x93";

pub const max_pipe_buffer_bytes: usize = 32 * 1024;
pub const horizontal_rule_width: usize = 24;
pub const horizontal_rule_inset: usize = 2;
/// OSC 8 links longer than this fall back to literal rendering.
pub const max_link_url_bytes: usize = 2083;

pub fn writeDim(alloc: Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    try out.appendSlice(alloc, dim_open);
    try out.appendSlice(alloc, bytes);
    try out.appendSlice(alloc, dim_close);
}

/// Quote and literal-code rails and horizontal rules: structural glyphs in
/// the theme's border role. Only the foreground opens, so the close leaves
/// any surrounding attributes intact; an unstyled theme writes bare glyphs.
pub fn writeRule(alloc: Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    const open = shared_theme.roleStyle(.border);
    if (open.len > 0) try out.appendSlice(alloc, open);
    try out.appendSlice(alloc, bytes);
    if (open.len > 0) try out.appendSlice(alloc, shared_theme.closingFor(open));
}

pub fn writeHorizontalRule(alloc: Allocator, out: *std.ArrayList(u8)) !void {
    try out.appendNTimes(alloc, ' ', horizontal_rule_inset);
    try writeRule(alloc, out, table_horiz ** horizontal_rule_width);
}

pub fn writeTableHeaderRule(alloc: Allocator, out: *std.ArrayList(u8), widths: []const usize) !void {
    const open = shared_theme.roleStyle(.border);
    try out.appendSlice(alloc, open);
    for (widths, 0..) |width, col| {
        if (col > 0) try out.appendSlice(alloc, table_column_sep);
        try out.ensureUnusedCapacity(alloc, width * table_horiz.len);
        for (0..width) |_| out.appendSliceAssumeCapacity(table_horiz);
    }
    if (open.len > 0) try out.appendSlice(alloc, shared_theme.closingFor(open));
    try out.append(alloc, '\n');
}
