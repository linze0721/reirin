const std = @import("std");
const io_mod = @import("../core/shared/io.zig");
const host = @import("../core/hosts/host.zig");
const display_width = @import("../core/shared/display_width.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const types = @import("../core/shared/types.zig");
const assistant_presentation = @import("../core/agent/assistant_presentation.zig");
const build_options = @import("build_options");
const theme_detection = @import("terminal/theme_detection.zig");
const theme_protocol = @import("terminal/theme_protocol.zig");
const shared_theme = @import("../core/shared/theme.zig");
const i18n = @import("../core/i18n/i18n.zig");
const ColorCapability = @import("motion/spec.zig").ColorCapability;

pub const TerminalRgb = user_message_card.Rgb;
pub const reset_style = "\x1b[0m";
pub const bold_style = "\x1b[1m";

pub fn askActivityLabel(locale: i18n.Locale) []const u8 {
    return i18n.ui_misc.text(locale, .ask_activity);
}

const user_message_card = @import("assistant/user_message_card.zig");

pub const welcome_message_reserved_rows: u16 = 11;

pub var is_light: bool = false;
pub var divider_style: []const u8 = shared_theme.reirin_dark.divider_style;
pub var hint_style: []const u8 = shared_theme.reirin_dark.hint_style;
pub var statusline_style: []const u8 = shared_theme.reirin_dark.statusline_style;
pub var tag_style: []const u8 = shared_theme.reirin_dark.tag_style;
pub var subtitle_style: []const u8 = shared_theme.reirin_dark.subtitle_style;
pub var system_notice_label_style: []const u8 = shared_theme.reirin_dark.system_notice_label_style;
pub var system_notice_text_style: []const u8 = shared_theme.reirin_dark.system_notice_text_style;
pub var dim_style: []const u8 = shared_theme.reirin_dark.dim_style;
pub var warning_style: []const u8 = shared_theme.reirin_dark.warning_style;
pub var green_style: []const u8 = shared_theme.reirin_dark.green_style;
pub var red_style: []const u8 = shared_theme.reirin_dark.red_style;
pub var diff_added_style: []const u8 = shared_theme.reirin_dark.diff_added_style;
pub var diff_removed_style: []const u8 = shared_theme.reirin_dark.diff_removed_style;
pub var diff_added_marker_style: []const u8 = shared_theme.reirin_dark.diff_added_marker_fallback;
pub var diff_removed_marker_style: []const u8 = shared_theme.reirin_dark.diff_removed_marker_fallback;
pub var approval_button_active_style: []const u8 = shared_theme.reirin_dark.approval_button_active_style;
pub var approval_button_inactive_style: []const u8 = shared_theme.reirin_dark.approval_button_inactive_style;
pub var selected_completion_style: []const u8 = shared_theme.reirin_dark.selected_completion_style;
// Statusbar permissions "auto": a step brighter than the statusline gray.
pub var permission_auto_style: []const u8 = shared_theme.reirin_dark.permission_auto_style;
pub var surface_subtle_bg: []const u8 = shared_theme.reirin_dark.surface_subtle_bg;
pub var surface_code_bg: []const u8 = shared_theme.reirin_dark.surface_code_bg;
var active_terminal_background: ?TerminalRgb = null;

/// Last OSC 11 background observation used by the active theme.
pub fn terminalBackground() ?TerminalRgb {
    return active_terminal_background;
}

var truecolor_enabled: bool = true;

pub fn setTruecolorSupport(enabled: bool) void {
    truecolor_enabled = enabled;
}

/// Records the terminal's color capability before any theme resolves: 16-color
/// terminals take the builtin ANSI16 palettes, and NO_COLOR or TERM=dumb
/// (`none`) removes every color escape where output reaches the terminal.
pub fn applyColorCapability(color: ColorCapability) void {
    setTruecolorSupport(color == .truecolor);
    shared_theme.setColorSupport(switch (color) {
        .none => .none,
        .ansi16 => .ansi16,
        .ansi256 => .ansi256,
        .truecolor => .full,
    });
}

// A configured light/dark pin locks the variant. Custom themes keep the
// live monitor so terminal mode flips re-resolve the theme pair.
pub fn themeInputLocked() bool {
    return shared_theme.variantPinned();
}

pub fn truecolorIsEnabled() bool {
    return truecolor_enabled;
}

pub fn initTheme(light: bool, terminal_bg: ?TerminalRgb) void {
    applyTheme(shared_theme.builtin(light), terminal_bg);
}

pub fn applyTheme(theme: shared_theme.Theme, terminal_bg: ?TerminalRgb) void {
    shared_theme.activate(theme);
    is_light = theme.light;
    active_terminal_background = terminal_bg;
    assistant_presentation.applyTheme(theme);
    divider_style = theme.divider_style;
    hint_style = theme.hint_style;
    statusline_style = theme.statusline_style;
    tag_style = theme.tag_style;
    subtitle_style = theme.subtitle_style;
    system_notice_label_style = theme.system_notice_label_style;
    system_notice_text_style = theme.system_notice_text_style;
    dim_style = theme.dim_style;
    warning_style = theme.warning_style;
    green_style = theme.green_style;
    red_style = theme.red_style;
    diff_added_style = theme.diff_added_style;
    diff_removed_style = theme.diff_removed_style;
    approval_button_active_style = theme.approval_button_active_style;
    approval_button_inactive_style = theme.approval_button_inactive_style;
    selected_completion_style = theme.selected_completion_style;
    permission_auto_style = theme.permission_auto_style;
    surface_subtle_bg = theme.surface_subtle_bg;
    surface_code_bg = theme.surface_code_bg;

    // The diff marker green/red reads the same on light and dark, so both
    // capability variants ship in every theme; the terminal picks which applies.
    if (truecolor_enabled) {
        diff_added_marker_style = theme.diff_added_marker_truecolor;
        diff_removed_marker_style = theme.diff_removed_marker_truecolor;
    } else {
        diff_added_marker_style = theme.diff_added_marker_fallback;
        diff_removed_marker_style = theme.diff_removed_marker_fallback;
    }

    user_message_card.applyTheme(theme, terminal_bg);
}

pub fn themeNeedsUpdate(light: bool, terminal_bg: ?TerminalRgb) bool {
    if (light != is_light) return true;
    const background = terminal_bg orelse return false;
    const current = active_terminal_background orelse return true;
    return current.r != background.r or current.g != background.g or current.b != background.b;
}

pub const detectTheme = theme_detection.detectTheme;
pub const truecolorSupportedForValues = theme_protocol.truecolorSupportedForValues;

/// A compact title and a quieter invitation on its own line.
pub fn welcomeMessage(alloc: std.mem.Allocator, locale: i18n.Locale) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "{s}reirin {s}" ++ reset_style ++ "\n{s}{s}" ++ reset_style ++ "\n\n",
        .{
            tag_style,
            build_options.version,
            system_notice_text_style,
            i18n.composer.text(locale, .welcome_action),
        },
    );
}

pub const StatuslineItems = struct {
    workspace_label: []const u8 = "",
    git_branch: ?[]const u8 = null,
    context_used: u64 = 0,
    context_total: ?u32 = null,
    /// Presentation locale for fixed status labels; model and path text stay verbatim.
    locale: i18n.Locale = .en,
};

fn compactModelLabel(model: []const u8, out: []u8) []const u8 {
    var start: usize = 0;
    for (model, 0..) |byte, i| {
        if (byte == '/') start = i + 1;
    }
    const bare = model[start..];

    const claude_prefix = "claude-";
    if (!std.mem.startsWith(u8, bare, claude_prefix)) return bare;
    const claude_name = bare[claude_prefix.len..];

    inline for (&.{
        .{ "opus-", "opus " },
        .{ "sonnet-", "sonnet " },
        .{ "haiku-", "haiku " },
    }) |mapping| {
        const prefix = mapping[0];
        const label = mapping[1];
        if (std.mem.startsWith(u8, claude_name, prefix)) {
            return std.fmt.bufPrint(out, "{s}{s}", .{ label, claude_name[prefix.len..] }) catch bare;
        }
    }

    return claude_name;
}

/// Whether a segment uses the elevated-mode grey (`permission_auto_style`), a
/// step brighter than the status grey, as auto and full access always have.
const StatusEmphasis = enum { plain, elevated };

const status_segment_max_variants = 2;
const status_segment_capacity = 16;

/// One status line segment: plain-text variants, longest first. Every value
/// is atomic: it shortens to a later variant or drops whole.
const StatusSegment = struct {
    variants: [status_segment_max_variants][]const u8 = @splat(""),
    variant_count: u8 = 1,
    /// `step_priority[i]` is the priority of leaving variant `i`: shortening
    /// to variant `i + 1`, or dropping the segment after its last variant.
    /// The fitter applies the globally lowest pending step first.
    step_priority: [status_segment_max_variants]u8 = @splat(0),
    emphasis: StatusEmphasis = .plain,
};

const StatusSegments = struct {
    items: [status_segment_capacity]StatusSegment = undefined,
    len: u8 = 0,

    fn push(self: *StatusSegments, segment: StatusSegment) void {
        if (segment.variants[0].len == 0) return;
        self.items[self.len] = segment;
        self.len += 1;
    }
};

/// Status segment priorities. The workspace identity is not ranked because
/// it only fills the width left after fitting.
const status_priority = struct {
    const context_detail: u8 = 30;
    const fast: u8 = 55;
    const effort: u8 = 60;
    const context: u8 = 70;
    const permission: u8 = 90;
    const model: u8 = 95;
    const login: u8 = 100;
};

fn fixedStatusSegment(text: []const u8, priority: u8, emphasis: StatusEmphasis) StatusSegment {
    var segment: StatusSegment = .{ .emphasis = emphasis };
    segment.variants[0] = text;
    segment.step_priority[0] = priority;
    return segment;
}

fn permissionModeSegment(mode: types.PermissionMode, locale: i18n.Locale) StatusSegment {
    const messages = i18n.ui_misc;
    return switch (mode) {
        .ask => fixedStatusSegment(messages.text(locale, .permission_ask), status_priority.permission, .plain),
        .auto => fixedStatusSegment(messages.text(locale, .permission_auto), status_priority.permission, .elevated),
        .full_access => fixedStatusSegment(messages.text(locale, .permission_full_access), status_priority.permission, .elevated),
    };
}

fn contextStatusSegment(statusline: StatuslineItems, detail_buf: []u8, short_buf: []u8) StatusSegment {
    const used_k = statusline.context_used / 1000;
    const total = statusline.context_total orelse
        return fixedStatusSegment(std.fmt.bufPrint(short_buf, "{d}k", .{used_k}) catch unreachable, status_priority.context, .plain);
    const pct = if (total > 0) (statusline.context_used * 100) / @as(u64, total) else 0;
    var segment: StatusSegment = .{ .variant_count = 2 };
    segment.variants[0] = std.fmt.bufPrint(detail_buf, "{d}k/{d}k {d}%", .{ used_k, @as(u64, total) / 1000, pct }) catch unreachable;
    segment.variants[1] = std.fmt.bufPrint(short_buf, "{d}%", .{pct}) catch unreachable;
    segment.step_priority[0] = status_priority.context_detail;
    segment.step_priority[1] = status_priority.context;
    return segment;
}

fn statusSegmentsWidth(segments: *const StatusSegments, choice: []const u8) usize {
    var width: usize = 0;
    var shown: usize = 0;
    for (segments.items[0..segments.len], choice) |segment, pick| {
        if (pick >= segment.variant_count) continue;
        if (shown > 0) width += display_width.visibleWidth(statusline_separator);
        width += display_width.visibleWidth(segment.variants[pick]);
        shown += 1;
    }
    return width;
}

/// Picks variants by ascending drop priority; atomic values, including the
/// last one, drop whole.
fn fitStatusSegments(segments: *StatusSegments, limit: usize) [status_segment_capacity]u8 {
    var choice: [status_segment_capacity]u8 = @splat(0);
    const picks = choice[0..segments.len];
    // A value that cannot fit even by itself must not evict a lower-priority
    // value that can. At eight cells a long model ID gives way to the
    // complete permission mode rather than leaving a blank row.
    for (segments.items[0..segments.len], picks) |segment, *pick| {
        const shortest = segment.variants[segment.variant_count - 1];
        if (display_width.visibleWidth(shortest) > limit) pick.* = segment.variant_count;
    }
    while (statusSegmentsWidth(segments, picks) > limit) {
        var best: ?usize = null;
        for (segments.items[0..segments.len], picks, 0..) |segment, pick, index| {
            if (pick >= segment.variant_count) continue;
            const candidate = segment.step_priority[pick];
            if (best) |current| {
                if (candidate > segments.items[current].step_priority[picks[current]]) continue;
            }
            best = index;
        }
        picks[best.?] += 1;
    }
    return choice;
}

fn writeStatusSegments(out: []u8, end: *usize, segments: *const StatusSegments, choice: []const u8) void {
    for (segments.items[0..segments.len], choice[0..segments.len]) |segment, pick| {
        if (pick >= segment.variant_count) continue;
        const text = segment.variants[pick];
        switch (segment.emphasis) {
            .plain => appendStatusSegment(out, end, &.{text}),
            .elevated => appendStatusSegment(out, end, &.{ permission_auto_style, text, statusline_style }),
        }
    }
}

fn appendStatusSegment(out: []u8, end: *usize, parts: []const []const u8) void {
    var len: usize = 0;
    for (parts) |part| len += part.len;
    if (len == 0) return;
    const sep_len = if (end.* > 0) statusline_separator.len else 0;
    if (end.* + sep_len + len > out.len) return;

    if (sep_len > 0) {
        @memcpy(out[end.* .. end.* + sep_len], statusline_separator);
        end.* += sep_len;
    }
    for (parts) |part| {
        @memcpy(out[end.* .. end.* + part.len], part);
        end.* += part.len;
    }
}

/// Independent status values are grouped by two cells, without punctuation.
pub const statusline_separator = "  ";

fn appendIdentityBytes(out: []u8, end: *usize, bytes: []const u8) bool {
    if (end.* + bytes.len > out.len) return false;
    @memcpy(out[end.* .. end.* + bytes.len], bytes);
    end.* += bytes.len;
    return true;
}

fn composeWorkspaceIdentity(
    statusline: StatuslineItems,
    max_width: usize,
    out: []u8,
) ?[]const u8 {
    const path = statusline.workspace_label;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    const component_start = if (std.mem.findLast(u8, trimmed, "/")) |at| at + 1 else 0;
    const component = if (trimmed.len > 0) trimmed[component_start..] else path;
    const branch = statusline.git_branch orelse "";
    // Keep the complete branch and final component, or drop the branch whole.
    const candidates = [_]struct { label: []const u8, prefix: []const u8, branch: []const u8 }{
        .{ .label = path, .prefix = "", .branch = branch },
        .{ .label = component, .prefix = if (component_start > 0) "…/" else "", .branch = branch },
        .{ .label = component, .prefix = "", .branch = "" },
    };
    for (candidates) |candidate| {
        const cells = display_width.visibleWidth(candidate.prefix) + display_width.visibleWidth(candidate.label) +
            if (candidate.branch.len > 0) display_width.visibleWidth(candidate.branch) + 3 else 0;
        if (cells > max_width) continue;
        var end: usize = 0;
        if (!appendIdentityBytes(out, &end, candidate.prefix) or
            !appendIdentityBytes(out, &end, candidate.label)) continue;
        if (candidate.branch.len > 0) {
            if (!appendIdentityBytes(out, &end, " (") or
                !appendIdentityBytes(out, &end, candidate.branch) or
                !appendIdentityBytes(out, &end, ")")) continue;
        }
        return out[0..end];
    }
    return null;
}

fn appendWorkspaceIdentity(
    out: []u8,
    end: *usize,
    status_limit: usize,
    statusline: StatuslineItems,
) void {
    if (statusline.workspace_label.len == 0) return;
    const used_width = display_width.visibleWidthIgnoringAnsi(out[0..end.*]);
    const separator_width = if (end.* > 0)
        display_width.visibleWidth(statusline_separator)
    else
        0;
    if (used_width + separator_width >= status_limit) return;

    const separator_bytes = if (end.* > 0) statusline_separator.len else 0;
    if (end.* + separator_bytes >= out.len) return;
    const available_width = status_limit - used_width - separator_width;
    // A fragment narrower than this reads as noise rather than a location.
    const min_workspace_cells = 10;
    if (available_width < min_workspace_cells and end.* > 0) return;
    const available_bytes = out.len - end.* - separator_bytes;
    var identity_buf: [512]u8 = undefined;
    const identity = composeWorkspaceIdentity(
        statusline,
        available_width,
        identity_buf[0..@min(identity_buf.len, available_bytes)],
    ) orelse return;
    appendStatusSegment(out, end, &.{identity});
}

const StatusScratch = struct {
    model: [96]u8 = undefined,
    context_detail: [48]u8 = undefined,
    context_short: [32]u8 = undefined,
};

fn appendSessionStatusSegments(
    segments: *StatusSegments,
    scratch: *StatusScratch,
    model: []const u8,
    // By pointer: a named effort's label lives inline in the value, and the
    // segment slices must outlive this call.
    effort: *const types.ReasoningEffort,
    model_supports_effort: bool,
    fast_indicator_active: bool,
    statusline: StatuslineItems,
) void {
    segments.push(fixedStatusSegment(compactModelLabel(model, &scratch.model), status_priority.model, .plain));
    if (model_supports_effort and !effort.isDefault()) {
        segments.push(fixedStatusSegment(effort.displayLabel(), status_priority.effort, .plain));
    }
    if (fast_indicator_active) {
        segments.push(fixedStatusSegment("⚡︎", status_priority.fast, .plain));
    }
    // Known capacity keeps the share visible at idle, before any usage.
    if (statusline.context_used > 0 or statusline.context_total != null) {
        segments.push(contextStatusSegment(statusline, &scratch.context_detail, &scratch.context_short));
    }
}

/// Fits the ranked segments to `width`, then lets the workspace identity
/// fill whatever width remains.
fn finishStatusLine(segments: *StatusSegments, statusline: StatuslineItems, width: u16, out: []u8) []const u8 {
    if (width == 0) return "";
    const status_limit = @min(@as(usize, width), out.len);
    const choice = fitStatusSegments(segments, status_limit);
    var end: usize = 0;
    writeStatusSegments(out, &end, segments, &choice);
    appendWorkspaceIdentity(out, &end, status_limit, statusline);
    return out[0..end];
}

/// The footer status line. Segments give way by priority at narrow widths:
/// the context detail, fast, effort, context share, permission mode, model,
/// and the missing-provider hint. The workspace and branch fill what remains.
pub fn buildHintLine(
    awaiting_permission: bool,
    has_api_key: bool,
    model: []const u8,
    permission_mode: types.PermissionMode,
    fast_indicator_active: bool,
    effort: types.ReasoningEffort,
    model_supports_effort: bool,
    statusline: StatuslineItems,
    width: u16,
    out: []u8,
) []const u8 {
    var segments: StatusSegments = .{};
    var scratch: StatusScratch = .{};
    // No usable credential for the selected provider: `/provider` connects
    // one. The gateway sign-in (`/login`) is a separate credential store.
    if (!awaiting_permission and !has_api_key) {
        segments.push(fixedStatusSegment(i18n.ui_misc.text(statusline.locale, .connect_provider), status_priority.login, .plain));
    }
    segments.push(permissionModeSegment(permission_mode, statusline.locale));
    appendSessionStatusSegments(&segments, &scratch, model, &effort, model_supports_effort, fast_indicator_active, statusline);
    return finishStatusLine(&segments, statusline, width, out);
}

/// Writes the title to the same file the transcript renders to, so a host
/// that redirects its output keeps the escape sequence out of the real
/// stdout. `out` must outlive every call.
pub fn terminalTitleFor(out: *const std.Io.File) host.TerminalTitle {
    return .{
        .context = @constCast(out),
        .set_fn = setTerminalTitleLabel,
        .clear_fn = clearTerminalTitleProvider,
    };
}

fn titleOutput(raw: ?*anyopaque) std.Io.File {
    const out: *const std.Io.File = @ptrCast(@alignCast(raw.?));
    return out.*;
}

const terminal_title_osc_prefix = "\x1b]2;";
const terminal_title_max_content_bytes: usize = 128;
const terminal_title_max_label_bytes = terminal_title_max_content_bytes;

fn sanitizedTerminalTitleLabel(raw: []const u8, buffer: *[terminal_title_max_label_bytes]u8) []const u8 {
    const marker = "...";
    var source_index: usize = 0;
    var written: usize = 0;
    while (source_index < raw.len) {
        const sequence_len: usize = std.unicode.utf8ByteSequenceLength(raw[source_index]) catch {
            source_index += 1;
            continue;
        };
        if (raw.len - source_index < sequence_len) break;
        const sequence = raw[source_index .. source_index + sequence_len];
        const codepoint = std.unicode.utf8Decode(sequence) catch {
            source_index += 1;
            continue;
        };
        source_index += sequence_len;
        if (codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f)) continue;
        if (written + sequence_len > buffer.len) {
            written = text_utils.utf8BackwardBoundary(buffer[0..written], buffer.len - marker.len);
            @memcpy(buffer[written .. written + marker.len], marker);
            written += marker.len;
            break;
        }
        @memcpy(buffer[written .. written + sequence_len], sequence);
        written += sequence_len;
    }
    return buffer[0..written];
}

fn setTerminalTitleLabel(raw: ?*anyopaque, label: []const u8) void {
    const out = titleOutput(raw);
    var label_buffer: [terminal_title_max_label_bytes]u8 = undefined;
    const sanitized = sanitizedTerminalTitleLabel(label, &label_buffer);
    var sequence_buffer: [terminal_title_osc_prefix.len + terminal_title_max_content_bytes + 1]u8 = undefined;
    var sequence: std.Io.Writer = .fixed(&sequence_buffer);
    sequence.writeAll(terminal_title_osc_prefix) catch unreachable;
    sequence.writeAll(sanitized) catch unreachable;
    sequence.writeByte('\x07') catch unreachable;
    out.writeStreamingAll(io_mod.getIo(), sequence.buffered()) catch return;
}

fn clearTerminalTitleProvider(raw: ?*anyopaque) void {
    const out = titleOutput(raw);
    out.writeStreamingAll(io_mod.getIo(), "\x1b]2;\x07") catch return;
}

test "terminal title sanitizes and bounds untrusted labels" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sink = try tmp.dir.createFile(std.testing.io, "terminal-title-hostile.log", .{});
    defer sink.close(io_mod.getIo());

    terminalTitleFor(&sink).set("safe\x07\x1b]2;owned\xc2\x9b" ++ ("é" ** 80));

    var written_file = try tmp.dir.openFile(io_mod.getIo(), "terminal-title-hostile.log", .{});
    defer written_file.close(io_mod.getIo());
    const written = try io_mod.readFileToEnd(alloc, &written_file, 512);
    defer alloc.free(written);
    try std.testing.expect(written.len <= terminal_title_osc_prefix.len + terminal_title_max_content_bytes + 1);
    try std.testing.expect(std.mem.startsWith(u8, written, "\x1b]2;safe]2;owned"));
    try std.testing.expect(std.mem.endsWith(u8, written, "...\x07"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, "\x07"));
    try std.testing.expect(std.mem.find(u8, written[terminal_title_osc_prefix.len..], "\x1b") == null);
    try std.testing.expect(std.mem.find(u8, written, "\xc2\x9b") == null);
}

pub fn formatResumeHandoff(
    buffer: []u8,
    locale: i18n.Locale,
    session_id: []const u8,
    terminal_cols: u16,
) ![]const u8 {
    const label = i18n.ui_misc.text(locale, .resume_handoff);
    const command = "reirin --resume ";
    const single_row_width = display_width.visibleWidth(label) + 1 + command.len + display_width.visibleWidth(session_id);
    const separator = if (single_row_width <= terminal_cols) " " else "\n  ";
    // Printed after the terminal is restored, outside the frame sink, so
    // NO_COLOR keeps only the dim attribute here.
    const open = if (shared_theme.colorEnabled()) dim_style else "\x1b[2m";
    const close = if (shared_theme.colorEnabled()) reset_style else "\x1b[22m";
    return std.fmt.bufPrint(
        buffer,
        "{s}{s}{s}{s}{s}{s}\n",
        .{ open, label, separator, command, session_id, close },
    );
}

test "buildHintLine skips an over-capacity segment without a dangling separator and keeps a whole permission when the model cannot fit alone" {
    var buf: [16]u8 = undefined;
    const line = buildHintLine(false, true, "anthropic/claude-opus-4.7", .ask, true, .auto, true, .{}, 80, &buf);
    try std.testing.expectEqualStrings("ask  opus 4.7", line);
    var wide_buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("ask", buildHintLine(false, true, "test-model", .ask, false, .auto, false, .{}, 8, &wide_buf));
    try std.testing.expectEqualStrings("test-model", buildHintLine(false, true, "test-model", .ask, false, .auto, false, .{}, 10, &wide_buf));
    try std.testing.expectEqualStrings("ask", buildHintLine(false, true, "test-model", .ask, false, .auto, false, .{}, 9, &wide_buf));
}

test "buildHintLine sheds segments by priority as the width shrinks" {
    initTheme(false, null);
    const items: StatuslineItems = .{
        .context_used = 43_000,
        .context_total = 1_000_000,
        .workspace_label = "/data/reirin-zig",
        .git_branch = "main",
    };
    const cases = [_]struct { width: u16, expected: []const u8 }{
        .{ .width = 120, .expected = "auto  opus 4.8  high  ⚡︎  43k/1000k 4%  /data/reirin-zig (main)" },
        // Context shortens to its share before fast and effort drop, and a
        // workspace fragment narrower than ten cells is omitted.
        .{ .width = 40, .expected = "auto  opus 4.8  high  ⚡︎  43k/1000k 4%" },
        .{ .width = 30, .expected = "auto  opus 4.8  high  ⚡︎  4%" },
        .{ .width = 26, .expected = "auto  opus 4.8  high  4%" },
        .{ .width = 22, .expected = "auto  opus 4.8  4%" },
        .{ .width = 12, .expected = "opus 4.8" },
    };
    for (cases) |case| {
        var buf: [512]u8 = undefined;
        const line = buildHintLine(false, true, "anthropic/claude-opus-4.8", .auto, true, types.ReasoningEffort.literal("high"), true, items, case.width, &buf);
        var plain_buf: [512]u8 = undefined;
        const plain = display_width_test_plain(line, &plain_buf);
        try std.testing.expect(display_width.visibleWidth(plain) <= case.width);
        try std.testing.expectEqualStrings(case.expected, plain);
    }
}

test "status line fits localized permission labels by display width" {
    initTheme(false, null);
    defer initTheme(false, null);

    // The permission label drops by display width: 12 cells + 2 + 5 cells.
    var narrow_buf: [256]u8 = undefined;
    const narrow = buildHintLine(false, true, "openai/gpt-5", .full_access, false, .auto, false, .{ .locale = .ja }, 18, &narrow_buf);
    try std.testing.expectEqualStrings("gpt-5", narrow);
    var fits_buf: [256]u8 = undefined;
    const fits = buildHintLine(false, true, "openai/gpt-5", .full_access, false, .auto, false, .{ .locale = .ja }, 19, &fits_buf);
    try std.testing.expectEqual(@as(usize, 19), display_width.visibleWidthIgnoringAnsi(fits));
}

fn display_width_test_plain(styled: []const u8, out: []u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < styled.len) {
        if (styled[index] == 0x1b) {
            index = display_width.ansiSequenceEnd(styled, index);
            continue;
        }
        out[len] = styled[index];
        len += 1;
        index += 1;
    }
    return out[0..len];
}

test "resume handoff wraps localized instructions by display width" {
    initTheme(false, null);
    defer initTheme(false, null);
    const muted = shared_theme.current().dim_style;
    var expected_buffer: [128]u8 = undefined;

    // "继续会话：" is 10 cells but 15 bytes; one row needs 10 + 1 + 16 + 11 = 38 cells.
    var exact_buffer: [128]u8 = undefined;
    const exact = try formatResumeHandoff(&exact_buffer, .zh, "session-123", 38);
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_buffer, "{s}继续会话： reirin --resume session-123\x1b[0m\n", .{muted}), exact);
    var narrow_buffer: [128]u8 = undefined;
    const narrow = try formatResumeHandoff(&narrow_buffer, .ja, "session-123", 37);
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_buffer, "{s}セッションを再開:\n  reirin --resume session-123\x1b[0m\n", .{muted}), narrow);
}

test "status line shows known context capacity before any usage" {
    initTheme(false, null);
    defer initTheme(false, null);
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "ask  gpt-5  0k/200k 0%",
        buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{ .context_total = 200_000 }, 120, &buf),
    );
    try std.testing.expectEqualStrings("ask  gpt-5", buildHintLine(false, true, "openai/gpt-5", .ask, false, .auto, false, .{}, 120, &buf));
}

test "metadata footer atomic values cross exact fitting boundaries" {
    var buf: [512]u8 = undefined;
    const atomic: StatuslineItems = .{ .context_used = 15_000, .context_total = 1_000_000 };
    try std.testing.expectEqualStrings("ask  model  15k/1000k 1%", buildHintLine(false, true, "model", .ask, false, .auto, false, atomic, 24, &buf));
    try std.testing.expectEqualStrings("ask  model  1%", buildHintLine(false, true, "model", .ask, false, .auto, false, atomic, 23, &buf));
    try std.testing.expectEqualStrings("ask  model  1%", buildHintLine(false, true, "model", .ask, false, .auto, false, atomic, 14, &buf));
    try std.testing.expectEqualStrings("ask  model", buildHintLine(false, true, "model", .ask, false, .auto, false, atomic, 13, &buf));
}

test "metadata workspace identity retains whole directory and branch or drops them" {
    const items: StatuslineItems = .{ .workspace_label = "/tmp/rz-layout", .git_branch = "master" };
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("/tmp/rz-layout (master)", composeWorkspaceIdentity(items, 23, &buf).?);
    try std.testing.expectEqualStrings("…/rz-layout (master)", composeWorkspaceIdentity(items, 22, &buf).?);
    try std.testing.expectEqualStrings("…/rz-layout (master)", composeWorkspaceIdentity(items, 20, &buf).?);
    try std.testing.expectEqualStrings("rz-layout", composeWorkspaceIdentity(items, 19, &buf).?);
    try std.testing.expectEqualStrings("rz-layout", composeWorkspaceIdentity(items, 9, &buf).?);
    try std.testing.expect(composeWorkspaceIdentity(items, 8, &buf) == null);
}

test "metadata captured Chinese footer never clips workspace at both ends" {
    var buf: [1024]u8 = undefined;
    const line = buildHintLine(false, true, "deepseek-v4.1-flash-1017", .full_access, false, types.ReasoningEffort.literal("max"), true, .{
        .workspace_label = "/tmp/rz-layout",
        .git_branch = "master",
        .context_used = 15_000,
        .context_total = 1_000_000,
        .locale = .zh,
    }, 110, &buf);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 110);
    try std.testing.expect(std.mem.find(u8, line, "mast…") == null);
    try std.testing.expect(std.mem.find(u8, line, "…t (") == null);
    try std.testing.expect(std.mem.find(u8, line, "rz-layout") != null);
}
