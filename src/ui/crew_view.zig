//! Read-only RPG fortress composition over crew facts. World-space objects
//! share a depth-sorted quadrant pixel canvas (two sub-pixels per terminal
//! column and row); text and dialogs are screen-space overlays.
const std = @import("std");
const model = @import("../core/crew/model.zig");
const presence = @import("../core/crew/presence.zig");
const rules = @import("../core/crew/rules.zig");
const memorial = @import("../core/crew/memorial.zig");
const i18n = @import("../core/i18n/i18n.zig");
const io_mod = @import("../core/shared/io.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const display_width = @import("../core/shared/display_width.zig");
const motion = @import("motion.zig");
const turn_outline = @import("render_engine/turn_outline_presentation.zig");
const activity_status = @import("../core/output/activity_status.zig");
const pixel = @import("crew/pixel.zig");
const art = @import("crew/art.zig");
const world = @import("crew/world.zig");
const ambience = @import("crew/ambience.zig");
const Allocator = std.mem.Allocator;
const msgs = i18n.ui_crew;

pub const Page = enum { fortress, party, quests, hall, cemetery };
pub const Direction = enum { left, right, up, down };
pub const Camera = struct {
    follow: bool = true,
    x: i32 = 0,
    y: i32 = 0,
    pan_from_x: i32 = 0,
    pan_from_y: i32 = 0,
    pan_start_ms: ?i64 = null,
    target_x: i32 = 0,
    target_y: i32 = 0,
    initialized: bool = false,
    selection: u8 = 0,
    scale: ?art.Scale = null,
    view_w: i32 = 0,
    view_h: i32 = 0,
    recenter_requested: bool = false,
    focus_x: i32 = 0,
    focus_y: i32 = 0,
    walk_key: u64 = 0,
    walk_start_ms: ?i64 = null,
    walk_recentered: bool = false,
    walk_fits: bool = false,
    walk_target_x: i32 = 0,
    walk_target_y: i32 = 0,
};
/// Borrowed typed store page. The runtime owns entries; painting never loads or
/// changes product state. Absolute indices are independent of the crew roster.
pub const Cemetery = struct {
    entries: []const memorial.Entry = &.{},
    offset: usize = 0,
    total: usize = 0,
    error_name: ?[]const u8 = null,
    /// Readable records may be partial when an upstream publication failed.
    incomplete: bool = false,

    pub fn entry(self: Cemetery, selected: usize) ?*const memorial.Entry {
        if (selected < self.offset or selected - self.offset >= self.entries.len) return null;
        return &self.entries[selected - self.offset];
    }
};
const CemeteryView = struct {
    selected: usize = 0,
    detail: bool = false,
    scroll: u16 = 0,
};
pub const View = struct {
    page: Page = .fortress,
    selected: u8 = 0,
    detail: bool = false,
    help: bool = false,
    scroll: u16 = 0,
    camera: Camera = .{},
    cemetery: CemeteryView = .{},
};

/// Keep Party and history selections intact; Fortress cannot focus a ghost.
pub fn normalizeSelection(view: *View, roster: *const model.Roster) void {
    if (view.page != .fortress) return;
    if (view.selected < roster.len and presence.mapVisible(&roster.items[view.selected])) return;
    view.selected = 0;
    for (roster.slice(), 0..) |*employee, index| {
        if (!presence.mapVisible(employee)) continue;
        view.selected = @intCast(index);
        return;
    }
}

const LayoutKind = enum { scene_wide, scene, outpost, text, too_small };
const min_cols: u16 = 40;
const min_rows: u16 = 10;
fn layoutFor(cols: u16, rows: u16, plain: bool) LayoutKind {
    if (cols < min_cols or rows < min_rows) return .too_small;
    if (plain) return .text;
    if (cols >= 120 and rows >= 34) return .scene_wide;
    if (cols >= 86 and rows >= 24) return .scene;
    return .outpost;
}
pub const Options = struct {
    locale: i18n.Locale = .en,
    cols: u16,
    rows: u16,
    sample: motion.Sample = .{},
    clear: bool = false,
    plain: bool = false,
    theme: pixel.Theme = .{ .light = false, .background = null },
    local: ?io_mod.LocalClock = null,
    workspace_name: []const u8 = "",
    cemetery: Cemetery = .{},
};
pub const FrameCache = struct {
    pixels: pixel.FrameCache = .{},
    text_hashes: std.ArrayList(u64) = .empty,
    text_cols: u16 = 0,
    pose_keys: [model.max_employees]u64 = @splat(0),
    done_ms: [model.max_employees]?i64 = @splat(null),
    pub fn invalidate(self: *FrameCache) void {
        self.pixels.invalidate();
        self.text_hashes.clearRetainingCapacity();
    }
    pub fn deinit(self: *FrameCache, alloc: Allocator) void {
        self.pixels.deinit(alloc);
        self.text_hashes.deinit(alloc);
        self.* = .{};
    }
};
const Paint = struct {
    bytes: []u8,
    deadline: motion.clock.Deadline = .{},
    scroll: u16 = 0,
    selected: u8 = 0,
    camera: Camera = .{},
    cemetery_scroll: u16 = 0,
    pub fn deinit(self: Paint, alloc: Allocator) void {
        alloc.free(self.bytes);
    }
};
const Ctx = struct {
    a: Allocator,
    picture: *const model.Picture,
    view: View,
    options: Options,
    deadline: *motion.clock.Deadline,
    done_ms: *const [model.max_employees]?i64,
    fn text(self: *const Ctx, comptime key: msgs.Msg) []const u8 {
        return msgs.text(self.options.locale, key);
    }
    fn fmt(self: *const Ctx, comptime key: msgs.Msg, args: anytype) ![]const u8 {
        var w: std.Io.Writer.Allocating = .init(self.a);
        try msgs.format(&w.writer, self.options.locale, key, args);
        return w.written();
    }
    fn print(self: *const Ctx, comptime f: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.a, f, args);
    }
    fn safe(self: *const Ctx, raw: []const u8) ![]const u8 {
        if (text_utils.isTerminalSafe(raw)) return raw;
        const encoded = try text_utils.encodeTerminalSafeInline(self.a, raw, raw.len *| 12 +| 3);
        return encoded.bytes;
    }
    fn poseFrame(self: *const Ctx) u16 {
        return if (self.options.sample.runs(.crew_pose)) self.options.sample.loopFrame(.crew_pose) else 0;
    }
    fn ambientFrame(self: *const Ctx) u16 {
        return if (self.options.sample.runs(.crew_ambient)) self.options.sample.loopFrame(.crew_ambient) else 0;
    }
    /// Localized word for an enum value; the message key is `prefix ++ tag`.
    fn word(self: *const Ctx, comptime prefix: []const u8, value: anytype) []const u8 {
        return switch (value) {
            inline else => |tag| msgs.text(self.options.locale, @field(msgs.Msg, prefix ++ @tagName(tag))),
        };
    }
};
fn stateColor(state: model.State) pixel.Slot {
    return switch (state) {
        .awaiting => .ui_warn,
        .failed => .ui_bad,
        .done => .ui_good,
        .off => .ui_text_dim,
        else => .ui_accent,
    };
}
/// State glyph shown beside the state word so state never relies on color.
fn stateGlyph(state: model.State) []const u8 {
    return switch (state) {
        .thinking, .tool => "●",
        .awaiting => "!",
        .failed => "✗",
        .done => "✓",
        .idle, .off => "○",
    };
}
fn stateText(ctx: *const Ctx, state: model.State) ![]const u8 {
    return ctx.print("{s} {s}", .{ stateGlyph(state), ctx.word("state_", state) });
}
fn outcomeGlyph(outcome: memorial.Outcome) []const u8 {
    return switch (outcome) {
        .completed => "✓",
        .failed => "✗",
        .cancelled, .interrupted => "⊘",
    };
}
fn outcomeText(ctx: *const Ctx, outcome: memorial.Outcome) ![]const u8 {
    return ctx.print("{s} {s}", .{ outcomeGlyph(outcome), ctx.word("cemetery_", outcome) });
}
fn cells(text: []const u8) u16 {
    return @intCast(@min(display_width.visibleWidth(text), std.math.maxInt(u16)));
}
/// Primary text that does not fit ends with `…` instead of a silent cut.
fn fitEnd(ctx: *const Ctx, text: []const u8, width: u16) ![]const u8 {
    if (display_width.visibleWidth(text) <= width) return text;
    if (width == 0) return "";
    return ctx.print("{s}…", .{display_width.prefixByWidth(text, width - 1)});
}
/// Pads `text` with spaces to `width` display cells.
fn padded(ctx: *const Ctx, text: []const u8, width: u16) ![]const u8 {
    const used = cells(text);
    if (used >= width) return text;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(ctx.a, text);
    try out.appendNTimes(ctx.a, ' ', width - used);
    return out.items;
}
const value_gap = "  ";
const gap_cells: u16 = value_gap.len;
const Segment = struct { text: []const u8, priority: u8 };
/// Joins whole segments with two spaces in display order, keeping the
/// lowest-priority-number segments that fit in `width`.
fn joinFitting(ctx: *const Ctx, segments: []const Segment, width: u16) ![]const u8 {
    var keep: [8]bool = @splat(false);
    var used: usize = 0;
    var priority: u8 = 0;
    while (priority < 8) : (priority += 1) {
        for (segments, 0..) |segment, index| {
            if (segment.priority != priority or segment.text.len == 0) continue;
            const cost = display_width.visibleWidth(segment.text) + @as(usize, if (used == 0) 0 else value_gap.len);
            if (used + cost > width) continue;
            keep[index] = true;
            used += cost;
        }
    }
    var out: std.ArrayList(u8) = .empty;
    for (segments, 0..) |segment, index| {
        if (!keep[index]) continue;
        if (out.items.len > 0) try out.appendSlice(ctx.a, value_gap);
        try out.appendSlice(ctx.a, segment.text);
    }
    return out.items;
}
fn elapsedText(ctx: *const Ctx, employee: *const model.Employee) ![]const u8 {
    const ms = presence.elapsedMs(employee, ctx.picture.now_wall_ms) orelse return "";
    var buf: [24]u8 = undefined;
    return ctx.print("{s}", .{turn_outline.formatDuration(&buf, ms)});
}
/// `● state  facility  elapsed  steps  tokens`; state and elapsed survive
/// narrow widths first, then steps, tokens, and the facility.
fn statsLine(ctx: *const Ctx, employee: *const model.Employee, width: u16, with_room: bool) ![]const u8 {
    const steps: []const u8 = if (employee.steps == 0) "" else if (employee.failed_steps > 0)
        (if (employee.steps == 1) ctx.text(.steps_one_failed) else try ctx.fmt(.steps_failed_value, .{ employee.steps, employee.failed_steps }))
    else if (employee.steps == 1) ctx.text(.steps_one) else try ctx.fmt(.steps_value, .{employee.steps});
    var tokens: []const u8 = "";
    if (employee.tokens > 0) {
        var buf: [24]u8 = undefined;
        tokens = try ctx.fmt(.tokens_value, .{activity_status.formatTokenCountCompact(&buf, employee.tokens)});
    }
    const segments = [_]Segment{
        .{ .text = try stateText(ctx, employee.state), .priority = 0 },
        .{ .text = if (with_room) ctx.word("room_", employee.room) else "", .priority = 4 },
        .{ .text = try elapsedText(ctx, employee), .priority = 1 },
        .{ .text = steps, .priority = 2 },
        .{ .text = tokens, .priority = 3 },
    };
    return try joinFitting(ctx, &segments, width);
}
/// Current action: the live tool call, else the latest self-reported line,
/// else the delegated task.
fn actionText(ctx: *const Ctx, employee: *const model.Employee) ![]const u8 {
    if (employee.activity.len > 0) return try ctx.safe(employee.activity.slice());
    if (employee.latest.len > 0) return try ctx.safe(employee.latest.slice());
    return try ctx.safe(employee.task.slice());
}
/// The latest output line when it adds something beyond the current action.
fn latestText(ctx: *const Ctx, employee: *const model.Employee) ![]const u8 {
    if (employee.latest.len == 0 or employee.activity.len == 0) return "";
    if (std.mem.eql(u8, employee.latest.slice(), employee.activity.slice())) return "";
    return try ctx.safe(employee.latest.slice());
}
fn classFor(kind: model.Kind) art.Class {
    return switch (kind) {
        .main => .knight,
        .planner => .strategist,
        .subagent_named, .subagent_run => .mercenary,
    };
}
fn className(ctx: *const Ctx, kind: model.Kind) []const u8 {
    return ctx.word("class_", classFor(kind));
}
fn pageName(ctx: *const Ctx, page: Page) []const u8 {
    return switch (page) {
        .fortress => ctx.text(.tab_office),
        .party => ctx.text(.tab_roster),
        .quests => ctx.text(.tab_mission),
        .hall => ctx.text(.tab_trophies),
        .cemetery => ctx.text(.tab_cemetery),
    };
}
fn cemeteryColumns(cols: u16) usize {
    return @max(1, @min(6, (cols -| 4) / 26));
}

/// Number of stones in one viewport, not the historical Party roster bound.
pub fn cemeteryCapacity(cols: u16, rows: u16, plain: bool) usize {
    const kind = layoutFor(cols, rows, plain);
    if (kind != .scene and kind != .scene_wide) return @min(64, @max(1, (rows -| 5) / 2));
    const columns = cemeteryColumns(cols);
    return columns * @min(64 / columns, @max(1, (rows -| 9) / 6));
}

pub fn cemeteryMove(view: View, direction: Direction, cols: u16, rows: u16, plain: bool, total: usize) usize {
    if (total == 0) return 0;
    const current = @min(view.cemetery.selected, total - 1);
    const kind = layoutFor(cols, rows, plain);
    const step = if (kind == .scene or kind == .scene_wide) cemeteryColumns(cols) else 1;
    return switch (direction) {
        .left => current -| 1,
        .right => @min(current +| 1, total - 1),
        .up => current -| step,
        .down => @min(current +| step, total - 1),
    };
}

fn cemeteryCount(ctx: *const Ctx) ![]const u8 {
    const c = ctx.options.cemetery;
    return try ctx.fmt(.cemetery_count, .{ if (c.entries.len == 0) @as(usize, 0) else c.offset + 1, c.offset + c.entries.len, c.total });
}

fn memorialName(entry: *const memorial.Entry) []const u8 {
    return if (entry.name.len > 0) entry.name.slice() else entry.child_id.slice();
}

fn cemeteryDetails(ctx: *const Ctx, lines: *std.ArrayList(Line), width: u16) !void {
    const entry = ctx.options.cemetery.entry(ctx.view.cemetery.selected) orelse return;
    try appendWrapped(ctx, lines, try ctx.safe(memorialName(entry)), width);
    const label_cells = labelCells(&.{ ctx.text(.cemetery_outcome), ctx.text(.cemetery_identity), ctx.text(.cemetery_cause), ctx.text(.cemetery_bio), ctx.text(.cemetery_last_words) });
    try appendField(ctx, lines, ctx.text(.cemetery_outcome), label_cells, try outcomeText(ctx, entry.outcome), width);
    try appendField(ctx, lines, ctx.text(.cemetery_identity), label_cells, try ctx.print("{s} / {s}", .{ entry.parent_id.slice(), entry.child_id.slice() }), width);
    if (entry.report) |*report| {
        try appendField(ctx, lines, ctx.text(.cemetery_cause), label_cells, report.cause.slice(), width);
        try appendField(ctx, lines, ctx.text(.cemetery_bio), label_cells, report.bio.slice(), width);
        try appendField(ctx, lines, ctx.text(.cemetery_last_words), label_cells, report.last_words.slice(), width);
    } else try appendWrapped(ctx, lines, ctx.text(.cemetery_missing), width);
}

/// Warning shown above readable stones when an upstream publication failed.
fn cemeteryWarning(ctx: *const Ctx) !?[]const u8 {
    const c = ctx.options.cemetery;
    const err = c.error_name orelse return null;
    if (!c.incomplete) return null;
    return try ctx.fmt(.cemetery_incomplete, .{try ctx.safe(err)});
}
/// The failure or empty notice that replaces the stone list, if any.
fn cemeteryNotice(ctx: *const Ctx) !?Line {
    const c = ctx.options.cemetery;
    if (c.error_name) |err| {
        if (!c.incomplete) return .{ .text = try ctx.fmt(.cemetery_error, .{try ctx.safe(err)}), .color = .ui_bad };
    }
    if (c.total != 0) return null;
    if (try cemeteryWarning(ctx)) |warning| return .{ .text = warning, .color = .ui_warn };
    return .{ .text = ctx.text(.cemetery_empty), .color = .ui_text_dim };
}

fn drawCemetery(ctx: *const Ctx, canvas: *pixel.Canvas) !u16 {
    // A separate courtyard reuses fortress materials, not its facility roads.
    canvas.fill(0, 0, canvas.width(), canvas.height(), .grass_dark);
    var y_px: i32 = 0;
    while (y_px < canvas.height()) : (y_px += 1) {
        var x_px: i32 = @mod(y_px * 7, 13);
        while (x_px < canvas.width()) : (x_px += 13) canvas.set(x_px, y_px, .grass);
    }
    try drawHud(ctx, canvas);
    _ = put(canvas, 3, 3, try fitEnd(ctx, try ctx.print("{s}  {s}", .{ ctx.text(.tab_cemetery), try cemeteryCount(ctx) }), canvas.cols -| 6), .ui_accent, canvas.cols -| 6);
    const c = ctx.options.cemetery;
    if (try cemeteryWarning(ctx)) |warning| _ = put(canvas, 2, 3, try fitEnd(ctx, warning, canvas.cols -| 6), .ui_warn, canvas.cols -| 6);
    if (try cemeteryNotice(ctx)) |notice| {
        dialog(canvas, 5, 2, canvas.cols -| 4, 4);
        _ = try wrap(ctx, canvas, notice.text, 6, 4, canvas.cols -| 8, 3, notice.color);
    } else if (ctx.view.cemetery.detail) {
        dialog(canvas, 5, 2, canvas.cols -| 4, canvas.rows -| 9);
        var lines: std.ArrayList(Line) = .empty;
        try cemeteryDetails(ctx, &lines, canvas.cols -| 8);
        const height = canvas.rows -| 10;
        const scroll = @min(ctx.view.cemetery.scroll, @as(u16, @intCast(lines.items.len)) -| height);
        for (lines.items[scroll..], 0..) |line, index| {
            if (index >= height) break;
            _ = put(canvas, 6 + @as(u16, @intCast(index)), 4, try fitEnd(ctx, line.text, canvas.cols -| 8), line.color, canvas.cols -| 8);
        }
        if (ctx.view.help) {
            const help = try drawHelp(ctx, canvas, ctx.view.cemetery.scroll);
            try drawBottom(ctx, canvas, help.overflow);
            return help.scroll;
        }
        try drawBottom(ctx, canvas, lines.items.len > height);
        return scroll;
    } else {
        const columns = cemeteryColumns(canvas.cols);
        const width: u16 = @intCast((canvas.cols -| 4) / columns);
        const capacity = cemeteryCapacity(canvas.cols, canvas.rows, false);
        for (c.entries[0..@min(capacity, c.entries.len)], 0..) |*entry, index| {
            const top: u16 = @intCast(5 + (index / columns) * 6);
            const left: u16 = @intCast(2 + (index % columns) * width);
            // Sub-pixel stone geometry: two per column, two per row.
            const x: i32 = @as(i32, left) * 2;
            const y: i32 = @as(i32, top) * 2;
            const w: i32 = @as(i32, width -| 2) * 2;
            const selected = c.offset + index == ctx.view.cemetery.selected;
            canvas.fill(x + 4, y + 2, w - 4, 9, .shadow);
            canvas.fill(x + 6, y, w - 12, 1, .stone_top);
            canvas.fill(x + 4, y + 1, w - 8, 1, .stone_top);
            canvas.fill(x + 2, y + 2, w - 4, 7, .stone_front);
            canvas.fill(x + 2, y + 2, 1, 7, .stone_top);
            canvas.fill(x, y + 9, w, 1, .stone_dark);
            canvas.fill(x + 2, y + 10, w - 4, 1, if (entry.outcome == .completed) .grass_light else .dirt_dark);
            if (selected) {
                const marker = art.selectionMarker(.full, ctx.poseFrame());
                canvas.blit(marker, x + @divTrunc(w - marker.w, 2), y - 2, .{});
                ctx.deadline.loop(ctx.options.sample, .crew_pose);
            }
            const text_width = width -| 7;
            _ = put(canvas, top + 1, left + 2, try fitEnd(ctx, try ctx.safe(memorialName(entry)), text_width), if (selected) .ui_select else .ui_text, text_width);
            _ = put(canvas, top + 2, left + 2, try fitEnd(ctx, try outcomeText(ctx, entry.outcome), text_width), if (entry.outcome == .completed) .ui_good else .ui_text_dim, text_width);
            if (selected) {
                if (entry.report) |*report| {
                    _ = put(canvas, top + 3, left + 2, try fitEnd(ctx, ctx.text(.cemetery_cause), text_width), .ui_text_dim, text_width);
                    _ = put(canvas, top + 4, left + 2, try fitEnd(ctx, try ctx.safe(report.cause.slice()), text_width), .ui_text, text_width);
                } else _ = put(canvas, top + 3, left + 2, try fitEnd(ctx, ctx.text(.cemetery_missing), text_width), .ui_text_dim, text_width);
            }
        }
    }
    if (ctx.view.help) {
        const help = try drawHelp(ctx, canvas, ctx.view.cemetery.scroll);
        try drawBottom(ctx, canvas, help.overflow);
        return help.scroll;
    }
    try drawBottom(ctx, canvas, false);
    return 0;
}

/// Resets the row-hash cache when the whole text frame must be rewritten.
fn textFrameFull(ctx: *const Ctx, alloc: Allocator, cache: *FrameCache) !bool {
    const cols = ctx.options.cols;
    const rows = ctx.options.rows;
    const full = ctx.options.clear or cache.text_cols != cols or cache.text_hashes.items.len != rows;
    if (full) {
        cache.text_hashes.clearRetainingCapacity();
        try cache.text_hashes.appendNTimes(alloc, 0, rows);
        cache.text_cols = cols;
    }
    return full;
}
/// Writes row `r` unless its hashed content matches the previous frame.
/// Rows wider than the terminal end with `…`.
fn emitTextRow(ctx: *const Ctx, out: *std.ArrayList(u8), alloc: Allocator, cache: *FrameCache, full: bool, r: usize, text: []const u8) !void {
    const shown = try fitEnd(ctx, try ctx.safe(text), ctx.options.cols);
    const hash = std.hash.Wyhash.hash(r, shown);
    if (!full and cache.text_hashes.items[r] == hash) return;
    cache.text_hashes.items[r] = hash;
    try out.print(alloc, "\x1b[{d};1H\x1b[2K", .{r + 1});
    try out.appendSlice(alloc, shown);
}
fn caret(selected: bool) []const u8 {
    return if (selected) "> " else "  ";
}
/// Text-mode title shared by every page: workspace, level, and page name.
fn textTitle(ctx: *const Ctx) ![]const u8 {
    return ctx.print("{s}{s}{s}  {s}", .{ try ctx.safe(ctx.options.workspace_name), if (ctx.options.workspace_name.len > 0) value_gap else "", try ctx.fmt(.level, .{rules.levelFor(ctx.picture.standing.xp)}), pageName(ctx, ctx.view.page) });
}
fn awaitingText(ctx: *const Ctx) ![]const u8 {
    return ctx.print("! {s}", .{ctx.text(.awaiting_banner)});
}
fn paintCemeteryText(ctx: *const Ctx, out: *std.ArrayList(u8), alloc: Allocator, cache: *FrameCache) !u16 {
    const cols = ctx.options.cols;
    const rows = ctx.options.rows;
    if (cols == 0 or rows == 0) return 0;
    var content: std.ArrayList(Line) = .empty;
    const c = ctx.options.cemetery;
    if (ctx.view.help) {
        for (cemeteryHelpItems(ctx)) |item| try appendWrapped(ctx, &content, item, cols);
    } else if (try cemeteryNotice(ctx)) |notice| {
        try appendWrapped(ctx, &content, notice.text, cols);
    } else if (ctx.view.cemetery.detail) {
        try cemeteryDetails(ctx, &content, cols);
    } else {
        const shown = c.entries[0..@min(c.entries.len, cemeteryCapacity(cols, rows, true))];
        // Outcome words align in one column; long names end with `…` first.
        var outcome_width: u16 = 0;
        var name_width: u16 = 0;
        for (shown) |*entry| {
            outcome_width = @max(outcome_width, cells(try outcomeText(ctx, entry.outcome)));
            name_width = @max(name_width, cells(try ctx.safe(memorialName(entry))));
        }
        name_width = @min(name_width, cols -| outcome_width -| 4);
        for (shown, 0..) |*entry, index| {
            const name = try padded(ctx, try fitEnd(ctx, try ctx.safe(memorialName(entry)), name_width), name_width);
            try content.append(ctx.a, .{ .text = try ctx.print("{s}{s}  {s}", .{ caret(c.offset + index == ctx.view.cemetery.selected), name, try outcomeText(ctx, entry.outcome) }) });
            try content.append(ctx.a, .{ .text = try ctx.print("  {s}", .{if (entry.report) |*report| try ctx.safe(report.cause.slice()) else ctx.text(.cemetery_missing)}) });
        }
    }
    const body_top: u16 = if (c.incomplete) 3 else 2;
    const height = rows -| body_top -| 2;
    const scroll = @min(ctx.view.cemetery.scroll, @as(u16, @intCast(content.items.len)) -| height);
    const full = try textFrameFull(ctx, alloc, cache);
    const warning = try cemeteryWarning(ctx);
    for (0..rows) |r| {
        const text = if (r == 0) try textTitle(ctx) else if (r == 1) try cemeteryCount(ctx) else if (r == rows - 1) try hintLine(ctx, cols, content.items.len > height) else if (r == rows -| 2) (if (ctx.picture.awaiting_user) try awaitingText(ctx) else "") else if (r == 2 and warning != null) warning.? else if (r >= body_top and r - body_top + scroll < content.items.len) content.items[r - body_top + scroll].text else "";
        try emitTextRow(ctx, out, alloc, cache, full, r, text);
    }
    return scroll;
}
const Plan = struct {
    places: [model.max_employees]world.Point = undefined,
    slots: [model.max_employees]u8 = @splat(0),
    overflow: [std.enums.values(model.Room).len]u16 = @splat(0),
};
fn planSlots(picture: *const model.Picture, scale: art.Scale) Plan {
    var result: Plan = .{};
    var used: [std.enums.values(model.Room).len]u8 = @splat(0);
    var extra: u8 = 0;
    for (picture.roster.slice(), 0..) |employee, index| {
        const r = @intFromEnum(employee.room);
        result.slots[index] = used[r];
        if (!presence.mapVisible(&employee)) {
            result.places[index] = world.door(scale, employee.room);
            continue;
        }
        result.places[index] = world.slot(scale, employee.room, used[r]) orelse blk: {
            result.overflow[r] += 1;
            const at = world.overflow(scale, extra);
            extra += 1;
            break :blk at;
        };
        used[r] +|= 1;
    }
    return result;
}
const Bounds = struct { min_x: i32, max_x: i32, min_y: i32, max_y: i32 };
const WalkFocus = struct { key: u64, start_ms: i64, bounds: Bounds, destination: world.Point, plate_width: i32 };
const Placement = struct { at: world.Point, facing: art.Facing = .down, walking: bool = false, bounds: ?Bounds = null };
fn placement(ctx: *const Ctx, scale: art.Scale, employee: *const model.Employee, target: world.Point, slot: u8, need_bounds: bool) Placement {
    const sample = ctx.options.sample;
    if (employee.from_room == employee.room or employee.moved_ms == 0 or !sample.runs(.crew_walk) or sample.tweenDone(.crew_walk, employee.moved_ms)) return .{ .at = target };
    ctx.deadline.tween(sample, .crew_walk, employee.moved_ms);
    var points: [12]world.Point = undefined;
    const from = world.slot(scale, employee.from_room, @min(slot, world.capacity(employee.from_room) - 1)) orelse world.door(scale, employee.from_room);
    const route = world.path(scale, employee.from_room, from, employee.room, target, &points);
    const along = world.pointAlong(route, sample.tweenProgress(.crew_walk, employee.moved_ms));
    var bounds: ?Bounds = null;
    if (need_bounds) {
        var b: Bounds = .{ .min_x = from.x, .max_x = from.x, .min_y = from.y, .max_y = from.y };
        for (route) |p| {
            b.min_x = @min(b.min_x, p.x);
            b.max_x = @max(b.max_x, p.x);
            b.min_y = @min(b.min_y, p.y);
            b.max_y = @max(b.max_y, p.y);
        }
        bounds = b;
    }
    return .{ .at = along.at, .facing = along.facing, .walking = true, .bounds = bounds };
}
fn poseFor(ctx: *const Ctx, employee: *const model.Employee, index: usize, walking: bool) art.Pose {
    const second = ctx.poseFrame() % 2 == 1;
    if (walking) return switch (ctx.poseFrame() % 4) {
        0 => .walk0,
        1 => .walk1,
        2 => .walk2,
        else => .walk3,
    };
    if (employee.state == .done) {
        if (ctx.done_ms[index]) |start| {
            if (ctx.options.sample.runs(.crew_cheer) and !ctx.options.sample.tweenDone(.crew_cheer, start)) {
                ctx.deadline.tween(ctx.options.sample, .crew_cheer, start);
                return .cheer;
            }
            if (!ctx.options.sample.runs(.crew_cheer) and ctx.options.sample.runs(.marker_hold) and !ctx.options.sample.tweenDone(.marker_hold, start)) {
                ctx.deadline.tween(ctx.options.sample, .marker_hold, start);
                return .cheer;
            }
        }
        return if (second) .idle1 else .idle0;
    }
    return switch (employee.state) {
        .idle, .off => if (second) .idle1 else .idle0,
        .thinking => .think,
        .tool => if (second) .work1 else .work0,
        .awaiting => .raise,
        .failed => .slump,
        .done => unreachable,
    };
}
fn scaleFor(kind: LayoutKind) art.Scale {
    return if (kind == .outpost) .outpost else .full;
}
fn sceneWidth(kind: LayoutKind, cols: u16) u16 {
    return if (kind == .scene_wide) cols -| 33 else cols;
}
fn cameraTarget(scale: art.Scale, focus: world.Point, width: i32, height: i32) world.Point {
    var target = world.cameraOver(scale, focus, width, height);
    // A smaller world stays exactly centered; scrolling uses whole terminal cells.
    if (world.size(scale).h > height) target.y = @divFloor(target.y, 2) * 2;
    return target;
}
fn fitWalkCamera(scale: art.Scale, walk: WalkFocus, current: Camera, width: i32, height: i32, detail: bool) ?world.Point {
    const half_w: i32 = if (scale == .full) 4 else 2;
    const sprite_h: i32 = if (scale == .full) 12 else 6;
    const bounds: Bounds = .{
        .min_x = walk.bounds.min_x - @max(half_w, 3),
        .max_x = walk.bounds.max_x + @max(half_w - 1, walk.plate_width - 4),
        .min_y = walk.bounds.min_y - sprite_h - 4,
        .max_y = walk.bounds.max_y + 1,
    };
    const size = world.size(scale);
    const lower = world.clampCameraOver(scale, .{ .x = 0, .y = 0 }, width, height);
    const upper = world.clampCameraOver(scale, .{ .x = size.w, .y = size.h }, width, height);
    const min_x = @max(lower.x, bounds.max_x - width + 1);
    const max_x = @min(upper.x, bounds.min_x);
    // Keep the entire sprite and plate outside the HUD and selected dialog.
    const bottom: i32 = if (detail) 16 else 12;
    var min_y = @max(lower.y, bounds.max_y - (height - bottom - 1));
    var max_y = @min(upper.y, bounds.min_y - 4);
    if (size.h > height) {
        min_y = @divFloor(min_y + 1, 2) * 2;
        max_y = @divFloor(max_y, 2) * 2;
    }
    if (min_x > max_x or min_y > max_y) return null;
    const y = std.math.clamp(current.y, min_y, max_y);
    return .{ .x = std.math.clamp(current.x, min_x, max_x), .y = if (size.h > height) @divFloor(y, 2) * 2 else y };
}
fn startCameraPan(ctx: *const Ctx, cam: *Camera, target: world.Point) void {
    cam.target_x = target.x;
    cam.target_y = target.y;
    if (ctx.options.sample.runs(.crew_pan)) {
        cam.pan_from_x = cam.x;
        cam.pan_from_y = cam.y;
        cam.pan_start_ms = ctx.options.sample.now_ms;
        ctx.deadline.tween(ctx.options.sample, .crew_pan, ctx.options.sample.now_ms);
    } else {
        cam.x = target.x;
        cam.y = target.y;
    }
}
fn cameraFor(ctx: *const Ctx, scale: art.Scale, width: i32, height: i32, focus: world.Point, walk: ?WalkFocus) Camera {
    var cam = ctx.view.camera;
    const selection_changed = cam.selection != ctx.view.selected;
    const focus_changed = cam.focus_x != focus.x or cam.focus_y != focus.y;
    if (cam.scale != scale or cam.view_w != width or cam.view_h != height) {
        cam.initialized = false;
        cam.pan_start_ms = null;
        cam.walk_start_ms = null;
    }
    cam.scale = scale;
    cam.view_w = width;
    cam.view_h = height;
    cam.selection = ctx.view.selected;
    cam.focus_x = focus.x;
    cam.focus_y = focus.y;
    if (!cam.follow) {
        const at = world.clampCameraOver(scale, .{ .x = cam.x, .y = cam.y }, width, height);
        cam.x = at.x;
        cam.y = at.y;
        cam.pan_start_ms = null;
        return cam;
    }
    if (!cam.initialized) {
        const target = cameraTarget(scale, focus, width, height);
        cam.x = target.x;
        cam.y = target.y;
        cam.target_x = target.x;
        cam.target_y = target.y;
        cam.initialized = true;
        cam.recenter_requested = false;
    }
    if (walk) |w| {
        if (cam.walk_start_ms != w.start_ms or cam.walk_key != w.key) {
            cam.walk_start_ms = w.start_ms;
            cam.walk_key = w.key;
            cam.walk_recentered = false;
            const fitted = fitWalkCamera(scale, w, cam, width, height, ctx.view.detail);
            const target = fitted orelse cameraTarget(scale, w.destination, width, height);
            cam.walk_fits = fitted != null;
            cam.walk_target_x = target.x;
            cam.walk_target_y = target.y;
        }
        cam.recenter_requested = false;
    } else cam.walk_start_ms = null;
    if (cam.pan_start_ms) |start| {
        if (!ctx.options.sample.runs(.crew_pan)) {
            cam.x = cam.target_x;
            cam.y = cam.target_y;
            cam.pan_start_ms = null;
        } else {
            // Four visible positions, sampled by the motion engine's 40 ms cadence.
            const step: i64 = ctx.options.sample.tweenProgress(.crew_pan, start) / 250;
            cam.x = cam.pan_from_x + @as(i32, @intCast(@divTrunc((@as(i64, cam.target_x) - cam.pan_from_x) * step, 4)));
            const y = cam.pan_from_y + @as(i32, @intCast(@divTrunc((@as(i64, cam.target_y) - cam.pan_from_y) * step, 4)));
            cam.y = if (world.size(scale).h > height) @divFloor(y, 2) * 2 else cam.target_y;
            ctx.deadline.tween(ctx.options.sample, .crew_pan, start);
            if (ctx.options.sample.tweenDone(.crew_pan, start)) cam.pan_start_ms = null;
        }
        // Never chase a moving target or restart a pan in its settle frame.
        return cam;
    }
    const relative_x = focus.x - cam.x;
    const relative_y = focus.y - cam.y;
    const inside = relative_x >= @divFloor(width, 4) and relative_x <= @divFloor(width * 3, 4) and
        relative_y >= @divFloor(height, 4) and relative_y <= @divFloor(height * 3, 4);
    if (walk != null) {
        if (cam.walk_recentered or (!cam.walk_fits and inside)) return cam;
        cam.walk_recentered = true;
        const target: world.Point = .{ .x = cam.walk_target_x, .y = cam.walk_target_y };
        if (target.x != cam.x or target.y != cam.y) startCameraPan(ctx, &cam, target);
        return cam;
    }
    // A finished walk keeps its chosen camera. Only a new selection, explicit
    // follow, or a snapped (subtle/off) room transition can move it again.
    const snapped_move = focus_changed and !ctx.options.sample.runs(.crew_walk);
    if (!selection_changed and !cam.recenter_requested and !snapped_move) return cam;
    if (inside and !cam.recenter_requested) return cam;
    cam.recenter_requested = false;
    const target = cameraTarget(scale, focus, width, height);
    if (target.x != cam.x or target.y != cam.y) startCameraPan(ctx, &cam, target);
    return cam;
}
pub fn pan(view: *View, direction: Direction, cols: u16, rows: u16, sample: motion.Sample) void {
    _ = sample;
    const kind = layoutFor(cols, rows, false);
    const dx: i32 = @max(1, sceneWidth(kind, cols) / 4);
    const dy: i32 = @max(1, rows / 2);
    switch (direction) {
        .left => view.camera.x -= dx,
        .right => view.camera.x += dx,
        .up => view.camera.y -= dy,
        .down => view.camera.y += dy,
    }
    const p = world.clampCameraOver(scaleFor(kind), .{ .x = view.camera.x, .y = view.camera.y }, sceneWidth(kind, cols), @as(i32, rows) * 2);
    view.camera.x = p.x;
    view.camera.y = p.y;
    view.camera.follow = false;
    view.camera.pan_start_ms = null;
    view.camera.recenter_requested = false;
    view.camera.walk_start_ms = null;
}
pub fn follow(view: *View) void {
    view.camera.follow = true;
    view.camera.recenter_requested = true;
}
fn put(canvas: *pixel.Canvas, row: u16, col: u16, bytes: []const u8, color: pixel.Slot, max: u16) u16 {
    return col + canvas.text(row, col, bytes, .{ .fg = color }, max);
}
/// Rounded panel in sub-pixels: one-column drop shadow, quarter-cell corners.
fn dialog(canvas: *pixel.Canvas, top: u16, left: u16, width: u16, height: u16) void {
    if (width < 4 or height == 0) return;
    canvas.clearText(left, top, width +| 1, height +| 1);
    const x: i32 = @as(i32, left) * 2;
    const y: i32 = @as(i32, top) * 2;
    const w: i32 = @as(i32, width) * 2;
    const h: i32 = @as(i32, height) * 2;
    canvas.fill(x + 2, y + 2, w, h, .ui_shadow);
    canvas.fill(x + 1, y, w - 2, h, .ui_panel);
    canvas.fill(x, y + 1, w, h - 2, .ui_panel);
}
/// Pops the next display-width row off `rest`, breaking at the last space when one exists.
fn nextWrapped(rest: *[]const u8, width: u16) ?[]const u8 {
    if (rest.len == 0 or width == 0) return null;
    const prefix = display_width.prefixByWidth(rest.*, width);
    if (prefix.len == 0) return null;
    var end = prefix.len;
    if (end < rest.len) {
        if (std.mem.findScalarLast(u8, prefix, ' ')) |space| {
            if (space > 0) end = space;
        }
    }
    const line = rest.*[0..end];
    rest.* = std.mem.trimStart(u8, rest.*[end..], " \n\r\t");
    return line;
}
/// Wraps into at most `height` rows; text left over ends the last row with `…`.
fn wrap(ctx: *const Ctx, canvas: *pixel.Canvas, raw: []const u8, top: u16, col: u16, width: u16, height: u16, color: pixel.Slot) !u16 {
    var rest = std.mem.trim(u8, try ctx.safe(raw), " \n\r\t");
    var row: u16 = 0;
    while (row < height) : (row += 1) {
        const remaining = rest;
        const line = nextWrapped(&rest, width) orelse break;
        const shown = if (row + 1 == height and rest.len > 0) try fitEnd(ctx, remaining, width) else line;
        _ = put(canvas, top + row, col, shown, color, width);
    }
    return row;
}
/// Page tabs: every name, else only the current page's name, else digits.
fn drawTabs(ctx: *const Ctx, canvas: *pixel.Canvas) !void {
    const pages = std.enums.values(Page);
    var labels: [pages.len][]const u8 = undefined;
    for (0..3) |mode| {
        var total: usize = 0;
        for (pages, 1..) |page, index| {
            const named = mode == 0 or (mode == 1 and ctx.view.page == page);
            labels[index - 1] = if (named) try ctx.print("{d} {s}", .{ index, pageName(ctx, page) }) else try ctx.print("{d}", .{index});
            total += display_width.visibleWidth(labels[index - 1]) + value_gap.len;
        }
        if (total <= canvas.cols -| 1) break;
    }
    var c: u16 = 1;
    for (pages, labels) |page, label| {
        const current = ctx.view.page == page;
        c += canvas.text(1, c, label, .{ .fg = if (current) .ui_select else .ui_text_dim, .bold = current }, canvas.cols -| c);
        // The gap stays a text cell so the tab row keeps one halo band.
        c += canvas.text(1, c, value_gap, .{ .fg = .ui_text_dim }, canvas.cols -| c);
    }
}
fn drawHud(ctx: *const Ctx, canvas: *pixel.Canvas) !void {
    canvas.shade(0, 0, canvas.cols, 2, 2);
    const p = rules.progress(ctx.picture.standing.xp);
    const name_cells = @min(22, canvas.cols / 4);
    var c = put(canvas, 0, 1, try fitEnd(ctx, try ctx.safe(ctx.options.workspace_name), name_cells), .ui_text, name_cells);
    if (c > 1) c += gap_cells;
    c = put(canvas, 0, c, try ctx.fmt(.level, .{p.level}), .ui_accent, 8);
    const bar: u16 = if (canvas.cols >= 86) 12 else 6;
    // Sub-pixel fill: the bar advances in half-column steps.
    const filled: i32 = if (p.span == 0) bar * 2 else @intCast(p.into * bar * 2 / p.span);
    canvas.fill((c + 1) * 2, 0, bar * 2, 2, .ui_panel_light);
    canvas.fill((c + 1) * 2, 0, filled, 2, .ui_accent);
    c += bar + 2;
    // XP and the next unlock are optional: shown whole or not at all.
    const xp = try ctx.print("{d}/{d} XP", .{ p.into, p.span });
    if (c + cells(xp) > canvas.cols -| 1) return drawTabs(ctx, canvas);
    c = put(canvas, 0, c, xp, .ui_text, cells(xp));
    if (world.nextUnlock(@intCast(p.level))) |item| {
        const next = try ctx.fmt(.next_unlock, .{ ctx.word("unlock_", item.id), item.level });
        if (c + gap_cells + cells(next) <= canvas.cols -| 1) _ = put(canvas, 0, c + gap_cells, next, .ui_text_dim, cells(next));
    }
    try drawTabs(ctx, canvas);
}
/// Rows the approval or recovery banner takes above the footer.
fn bannerText(ctx: *const Ctx) !?[]const u8 {
    if (ctx.picture.awaiting_user) return try awaitingText(ctx);
    if (ctx.picture.standing.recovered_from.len > 0) return try ctx.print("! {s}", .{try ctx.fmt(.recovered, .{try ctx.safe(ctx.picture.standing.recovered_from.slice())})});
    return null;
}
fn bannerRows(ctx: *const Ctx, cols: u16) !u16 {
    const text = try bannerText(ctx) orelse return 0;
    return if (display_width.visibleWidth(text) <= cols -| 6) 1 else 2;
}
/// Selected-agent card: name and class, then `● state  facility  elapsed
/// steps  tokens` fitted by priority, then the current action and the latest
/// output line. Details add the delegated task and more wrapped rows.
fn drawSelected(ctx: *const Ctx, canvas: *pixel.Canvas, scale: art.Scale, width: u16) !void {
    const height: u16 = if (ctx.view.detail) 6 else 4;
    // A waiting banner sits below the card instead of covering its action.
    const top = canvas.rows -| height -| 2 -| try bannerRows(ctx, canvas.cols);
    dialog(canvas, top, 1, width -| 2, height);
    const roster = ctx.picture.roster.slice();
    if (roster.len == 0 or !presence.mapVisible(&roster[ctx.view.selected])) {
        _ = put(canvas, top + 1, 3, try fitEnd(ctx, ctx.text(.nobody), width -| 6), .ui_text_dim, width -| 6);
        return;
    }
    const employee = &roster[ctx.view.selected];
    var col: u16 = 3;
    if (scale == .full) {
        // Portrait rises above the dialog rather than losing its lower half.
        const portrait = art.portrait(classFor(employee.kind));
        const portrait_cols = portrait.w / 2;
        canvas.clearText(3, @intCast(@divFloor(@as(i32, top + height) * 2 - portrait.h, 2)), portrait_cols, (portrait.h + 1) / 2);
        canvas.blit(portrait, 6, @as(i32, top + height) * 2 - portrait.h, .{ .remap = art.clothRemap(classFor(employee.kind), employee.color_slot) });
        col = 3 + portrait_cols + 2;
    }
    const avail = width -| col -| 3;
    const class = className(ctx, employee.kind);
    const name = try fitEnd(ctx, try ctx.safe(employee.name.slice()), avail -| gap_cells -| cells(class));
    _ = canvas.text(top, col, try ctx.print("{s}{s}{s}", .{ name, value_gap, class }), .{ .fg = .ui_select, .bold = true }, avail);
    _ = put(canvas, top + 1, col, try statsLine(ctx, employee, avail, true), stateColor(employee.state), avail);
    var row = top + 2;
    const bottom = top + height;
    if (ctx.view.detail and employee.task.len > 0 and employee.activity.len + employee.latest.len > 0) {
        row += try wrap(ctx, canvas, try ctx.print("{s}  {s}", .{ ctx.text(.field_task), try ctx.safe(employee.task.slice()) }), row, col, avail, 1, .ui_text_dim);
    }
    const latest = try latestText(ctx, employee);
    const reserve: u16 = @intFromBool(latest.len > 0);
    row += try wrap(ctx, canvas, try actionText(ctx, employee), row, col, avail, bottom -| row -| reserve, .ui_text);
    if (latest.len > 0 and row < bottom) _ = try wrap(ctx, canvas, latest, row, col, avail, bottom - row, .ui_text_dim);
}
/// Floating overview: one row per employee with aligned name and state
/// columns, plus the current action under every working one while room remains.
fn drawParty(ctx: *const Ctx, canvas: *pixel.Canvas, left: u16) !void {
    const height = canvas.rows -| 5;
    canvas.shade(left, 2, canvas.cols -| left, height, 3);
    _ = put(canvas, 2, left + 1, ctx.text(.tab_roster), .ui_accent, canvas.cols -| left -| 2);
    const roster = ctx.picture.roster.slice();
    const width = canvas.cols -| left -| 2;
    const last_row = canvas.rows -| 4;
    var spare = (last_row -| 3) -| @as(u16, @intCast(roster.len));
    const visible = height -| 2;
    const scroll: usize = if (ctx.view.selected >= visible and visible > 0) ctx.view.selected - visible + 1 else 0;
    var name_cells: u16 = 0;
    var state_cells: u16 = 0;
    for (roster) |*employee| {
        name_cells = @max(name_cells, cells(try ctx.safe(employee.name.slice())));
        state_cells = @max(state_cells, cells(try stateText(ctx, employee.state)));
    }
    // The state column stays whole; long names end with `…` first.
    name_cells = @min(name_cells, width -| 2 -| gap_cells -| state_cells);
    var row: u16 = 3;
    var shown: usize = 0;
    for (roster[scroll..], scroll..) |*employee, index| {
        if (row > last_row) break;
        const selected = index == ctx.view.selected;
        const head = try ctx.print("{s}{s}", .{ caret(selected), try padded(ctx, try fitEnd(ctx, try ctx.safe(employee.name.slice()), name_cells), name_cells) });
        const c = left + 1 + canvas.text(row, left + 1, head, .{ .fg = if (selected) .ui_select else .ui_text, .bold = selected }, width);
        const stats_width = width -| cells(head) -| gap_cells;
        if (stats_width > 0) _ = put(canvas, row, c + gap_cells, try statsLine(ctx, employee, stats_width, false), if (selected) .ui_select else stateColor(employee.state), stats_width);
        row += 1;
        shown += 1;
        const action = try actionText(ctx, employee);
        if (presence.isWorking(employee.state) and action.len > 0 and spare > 0 and row <= last_row) {
            _ = put(canvas, row, left + 3, try fitEnd(ctx, action, width -| 2), .ui_text_dim, width -| 2);
            row += 1;
            spare -= 1;
        }
    }
    const hidden = ctx.picture.roster.hidden +| @as(u16, @intCast(roster.len -| scroll -| shown));
    if (hidden > 0) _ = put(canvas, canvas.rows - 3, left + 1, try ctx.fmt(.more, .{hidden}), .ui_text_dim, canvas.cols -| left -| 2);
}
/// `label  value` with the value wrapping under its own column.
fn appendField(ctx: *const Ctx, lines: *std.ArrayList(Line), label: []const u8, label_cells: u16, raw: []const u8, width: u16) !void {
    const head = try padded(ctx, label, label_cells);
    const indent = label_cells + gap_cells;
    var rest = std.mem.trim(u8, try ctx.safe(raw), " \n\r\t");
    // Too narrow for a value column: the value wraps below its label.
    if (width < indent + 12) {
        try lines.append(ctx.a, .{ .text = label });
        return appendWrapped(ctx, lines, rest, width);
    }
    const blank = try padded(ctx, "", label_cells);
    var first = true;
    while (nextWrapped(&rest, width - indent)) |part| {
        try lines.append(ctx.a, .{ .text = try ctx.print("{s}{s}{s}", .{ if (first) head else blank, value_gap, part }) });
        first = false;
    }
    if (first) try lines.append(ctx.a, .{ .text = head });
}
fn labelCells(labels: []const []const u8) u16 {
    var widest: u16 = 0;
    for (labels) |label| widest = @max(widest, cells(label));
    return widest;
}
/// Full facts of one employee, shared by text detail and the Party detail.
fn detailLines(ctx: *const Ctx, employee: *const model.Employee, lines: *std.ArrayList(Line), width: u16) !void {
    try appendWrapped(ctx, lines, try ctx.print("{s}{s}{s}", .{ try ctx.safe(employee.name.slice()), value_gap, className(ctx, employee.kind) }), width);
    const label_cells = labelCells(&.{ ctx.text(.field_state), ctx.text(.field_room), ctx.text(.field_task), ctx.text(.field_activity), ctx.text(.field_latest) });
    const value_width = width -| label_cells -| gap_cells;
    try appendField(ctx, lines, ctx.text(.field_state), label_cells, try statsLine(ctx, employee, @max(value_width, 12), false), width);
    try appendField(ctx, lines, ctx.text(.field_room), label_cells, ctx.word("room_", employee.room), width);
    if (employee.task.len > 0) try appendField(ctx, lines, ctx.text(.field_task), label_cells, employee.task.slice(), width);
    if (employee.activity.len > 0) try appendField(ctx, lines, ctx.text(.field_activity), label_cells, employee.activity.slice(), width);
    if (employee.latest.len > 0) try appendField(ctx, lines, ctx.text(.field_latest), label_cells, employee.latest.slice(), width);
}
const Line = struct { text: []const u8, color: pixel.Slot = .ui_text };
fn pageLines(ctx: *const Ctx, out: *std.ArrayList(Line), width: u16) !void {
    const a = ctx.a;
    switch (ctx.view.page) {
        .fortress, .party => {
            const start = out.items.len;
            var name_cells: u16 = 0;
            var state_cells: u16 = 0;
            for (ctx.picture.roster.slice()) |*employee| {
                if (ctx.view.page == .fortress and !presence.mapVisible(employee)) continue;
                name_cells = @max(name_cells, cells(try ctx.safe(employee.name.slice())));
                state_cells = @max(state_cells, cells(try stateText(ctx, employee.state)));
            }
            name_cells = @min(name_cells, width -| 2 -| gap_cells -| state_cells);
            for (ctx.picture.roster.slice(), 0..) |employee, index| {
                if (ctx.view.page == .fortress and !presence.mapVisible(&employee)) continue;
                const selected = index == ctx.view.selected;
                const color: pixel.Slot = if (selected) .ui_select else if (employee.state == .off) .ui_text_dim else .ui_text;
                const name = try fitEnd(ctx, try ctx.safe(employee.name.slice()), name_cells);
                if (ctx.view.page == .party) {
                    try out.append(a, .{ .text = try ctx.print("{s}{s}{s}{s}", .{ caret(selected), name, value_gap, className(ctx, employee.kind) }), .color = color });
                    try out.append(a, .{ .text = try ctx.print("  {s}", .{try statsLine(ctx, &employee, width -| 2, true)}), .color = if (selected) color else stateColor(employee.state) });
                    try out.append(a, .{ .text = try ctx.print("  {s}", .{try fitEnd(ctx, try actionText(ctx, &employee), width -| 2)}), .color = .ui_text_dim });
                } else {
                    // Name and state columns align; the facility and action are optional.
                    const head = try ctx.print("{s}{s}{s}{s}", .{ caret(selected), try padded(ctx, name, name_cells), value_gap, try padded(ctx, try stateText(ctx, employee.state), state_cells) });
                    const room = ctx.word("room_", employee.room);
                    var line = head;
                    if (cells(head) + value_gap.len + cells(room) <= width) {
                        line = try ctx.print("{s}{s}{s}", .{ head, value_gap, room });
                        const action = try actionText(ctx, &employee);
                        const left = width -| cells(line) -| gap_cells;
                        if (action.len > 0 and left >= 8) line = try ctx.print("{s}{s}{s}", .{ line, value_gap, try fitEnd(ctx, action, left) });
                    }
                    try out.append(a, .{ .text = line, .color = color });
                }
            }
            if (out.items.len == start) try out.append(a, .{ .text = ctx.text(.nobody) });
            if (ctx.picture.roster.hidden > 0) try out.append(a, .{ .text = try ctx.fmt(.more, .{ctx.picture.roster.hidden}) });
        },
        .quests => {
            const m = &ctx.picture.mission;
            try out.append(a, .{ .text = if (m.goal.len > 0) try fitEnd(ctx, try ctx.safe(m.goal.slice()), width) else ctx.text(.no_checklist), .color = .ui_accent });
            if (m.stage_count > 0) try out.append(a, .{ .text = ctx.text(.objectives), .color = .ui_text_dim });
            for (m.stageSlice()) |stage| {
                const glyph = switch (stage.state) {
                    .cleared => "✓",
                    .in_progress => "●",
                    .pending => "○",
                    .blocked => "⊘",
                };
                const tail = try ctx.print("{s}{s}", .{ value_gap, ctx.word("stage_", stage.state) });
                const label = try fitEnd(ctx, try ctx.safe(stage.label.slice()), width -| 2 -| cells(tail));
                try out.append(a, .{ .text = try ctx.print("{s} {s}{s}", .{ glyph, label, tail }), .color = if (stage.state == .cleared) .ui_good else .ui_text });
            }
            try out.append(a, .{ .text = try ctx.fmt(.facts, .{ m.tests_fixed, m.stages_cleared, m.files_committed, m.approvals }), .color = .ui_text_dim });
            try out.append(a, .{ .text = try ctx.fmt(.tool_calls, .{ m.tool_calls, m.failed_tools, m.xp }), .color = .ui_text_dim });
            try out.append(a, .{ .text = ctx.text(.completed_deeds), .color = .ui_accent });
            // XP and the fact kind form right-aligned and left-aligned columns.
            var xp_cells: u16 = 0;
            var kind_cells: u16 = 0;
            for (ctx.picture.standing.awardSlice()) |award| {
                xp_cells = @max(xp_cells, cells(try ctx.print("+{d}", .{award.xp})));
                kind_cells = @max(kind_cells, cells(ctx.word("fact_", award.kind)));
            }
            for (ctx.picture.standing.awardSlice()) |award| {
                const xp = try ctx.print("+{d}", .{award.xp});
                const head = try ctx.print("{s}{s}{s}{s}", .{ try padded(ctx, "", xp_cells - cells(xp)), xp, value_gap, try padded(ctx, ctx.word("fact_", award.kind), kind_cells) });
                const label = try ctx.safe(award.label.slice());
                const room = width -| cells(head) -| gap_cells;
                try out.append(a, .{ .text = if (label.len == 0) head else try ctx.print("{s}{s}{s}", .{ head, value_gap, try fitEnd(ctx, label, room) }) });
            }
            if (ctx.picture.standing.award_count == 0) try out.append(a, .{ .text = ctx.text(.no_awards), .color = .ui_text_dim });
        },
        .hall => {
            try out.append(a, .{ .text = ctx.text(.achievements), .color = .ui_accent });
            var name_cells: u16 = 0;
            for (rules.achievements) |item| name_cells = @max(name_cells, cells(ctx.word("ach_", item.id)));
            for (rules.achievements, 0..) |item, index| {
                const reached = ctx.picture.standing.unlocked[index] != null;
                const head = try ctx.print("{s} {s}", .{ if (reached) "★" else "☆", try padded(ctx, ctx.word("ach_", item.id), name_cells) });
                const detail = if (reached) ctx.text(.unlocked) else ctx.word("ach_condition_", item.id);
                try out.append(a, .{ .text = try ctx.print("{s}{s}{s}", .{ head, value_gap, try fitEnd(ctx, detail, width -| cells(head) -| gap_cells) }), .color = if (reached) .ui_good else .ui_text_dim });
            }
            const c = ctx.picture.standing.counters;
            const values = [_]u64{ c.tests_fixed, c.stages_cleared, c.files_committed, c.turns_completed, c.approvals_granted, ctx.picture.standing.streak };
            const counters = [_]msgs.Msg{ .counter_tests_fixed, .counter_stages_cleared, .counter_files_committed, .counter_turns_completed, .counter_approvals_granted, .counter_streak };
            var counter_cells: u16 = 0;
            inline for (counters) |key| counter_cells = @max(counter_cells, cells(ctx.text(key)));
            inline for (counters, 0..) |key, index| try out.append(a, .{ .text = try ctx.print("{s}{s}{d}", .{ try padded(ctx, ctx.text(key), counter_cells), value_gap, values[index] }) });
            try out.append(a, .{ .text = ctx.text(.fortress_unlocks), .color = .ui_accent });
            const level = rules.levelFor(ctx.picture.standing.xp);
            for (world.unlocks) |item| {
                const reached = level >= item.level;
                const lv = try ctx.fmt(.level, .{item.level});
                try out.append(a, .{ .text = try ctx.print("{s} {s}{s}{s}", .{ if (reached) "✓" else "○", try padded(ctx, lv, cells("Lv 10")), value_gap, ctx.word("unlock_", item.id) }), .color = if (reached) .ui_good else .ui_text_dim });
            }
        },
        .cemetery => {},
    }
}
pub fn pageRows(cols: u16, rows: u16, plain: bool) u16 {
    const kind = layoutFor(cols, rows, plain);
    return @max(1, rows -| @as(u16, if (kind == .text or kind == .too_small) 2 else 8));
}
const PageFrame = struct { scroll: u16, overflow: bool };
fn drawPage(ctx: *const Ctx, canvas: *pixel.Canvas) !PageFrame {
    canvas.shade(0, 2, canvas.cols, canvas.rows -| 3, 2);
    dialog(canvas, 3, 2, canvas.cols -| 4, canvas.rows -| 6);
    _ = put(canvas, 3, 4, pageName(ctx, ctx.view.page), .ui_accent, canvas.cols -| 8);
    var lines: std.ArrayList(Line) = .empty;
    const roster = ctx.picture.roster.slice();
    const party_detail = ctx.view.page == .party and ctx.view.detail and roster.len > 0;
    const width = canvas.cols -| 8;
    if (party_detail) {
        try detailLines(ctx, &roster[@min(ctx.view.selected, roster.len - 1)], &lines, width);
    } else try pageLines(ctx, &lines, width);
    const height = pageRows(canvas.cols, canvas.rows, false);
    var scroll = @min(ctx.view.scroll, @as(u16, @intCast(lines.items.len)) -| height);
    if (ctx.view.page == .party and !party_detail and roster.len > 0) {
        const selected: u16 = @as(u16, @min(ctx.view.selected, roster.len - 1)) * 3;
        if (selected < scroll) scroll = selected;
        if (selected + 2 >= scroll + height) scroll = selected + 3 -| height;
    }
    for (lines.items[scroll..], 0..) |line, index| {
        if (index >= height) break;
        _ = put(canvas, 4 + @as(u16, @intCast(index)), 4, try fitEnd(ctx, line.text, width), line.color, width);
    }
    return .{ .scroll = scroll, .overflow = lines.items.len > height };
}
fn helpItems(ctx: *const Ctx) [11][]const u8 {
    return .{ ctx.text(.help_select), ctx.text(.help_detail), ctx.text(.help_next), ctx.text(.help_pages), ctx.text(.help_pan), ctx.text(.help_follow), ctx.text(.help_scroll), ctx.text(.help_help), ctx.text(.help_back), ctx.text(.help_close), ctx.text(.help_readonly) };
}
fn cemeteryHelpItems(ctx: *const Ctx) [7][]const u8 {
    return .{ ctx.text(.cemetery_help_select), ctx.text(.help_detail), ctx.text(.help_pages), ctx.text(.cemetery_help_scroll), ctx.text(.help_back), ctx.text(.help_close), ctx.text(.help_readonly) };
}
/// Help over the scene; long help scrolls with PgUp/PgDn instead of being cut.
fn drawHelp(ctx: *const Ctx, canvas: *pixel.Canvas, requested: u16) !PageFrame {
    canvas.shade(0, 2, canvas.cols, canvas.rows -| 3, 3);
    dialog(canvas, 2, 2, canvas.cols -| 4, canvas.rows -| 4);
    _ = put(canvas, 2, 4, ctx.text(.help_title), .ui_accent, canvas.cols -| 8);
    const general = helpItems(ctx);
    const cemetery = cemeteryHelpItems(ctx);
    const items: []const []const u8 = if (ctx.view.page == .cemetery) &cemetery else &general;
    const width = canvas.cols -| 8;
    var lines: std.ArrayList(Line) = .empty;
    for (items) |item| try appendWrapped(ctx, &lines, item, width);
    const height = canvas.rows -| 6;
    const scroll = @min(requested, @as(u16, @intCast(lines.items.len)) -| height);
    for (lines.items[scroll..], 0..) |line, index| {
        if (index >= height) break;
        _ = put(canvas, 4 + @as(u16, @intCast(index)), 4, line.text, .ui_text, width);
    }
    return .{ .scroll = scroll, .overflow = lines.items.len > height };
}
/// Footer key groups for the current state, most important first: only keys
/// whose handler can act now are listed.
fn hintGroups(ctx: *const Ctx, buf: *[8][]const u8, overflow: bool) [][]const u8 {
    var count: usize = 0;
    const add = struct {
        fn add(groups: *[8][]const u8, n: *usize, text: []const u8) void {
            groups[n.*] = text;
            n.* += 1;
        }
    }.add;
    // While a decision waits, Enter, q, and Esc close the view; nothing else acts.
    if (ctx.picture.awaiting_user) {
        add(buf, &count, ctx.text(.answer_hint));
        return buf[0..count];
    }
    add(buf, &count, ctx.text(.close_hint));
    if (ctx.view.help) {
        add(buf, &count, ctx.text(.hint_back));
        if (overflow) add(buf, &count, ctx.text(.hint_scroll));
        return buf[0..count];
    }
    add(buf, &count, ctx.text(.hint_help));
    const roster = ctx.picture.roster.slice();
    switch (ctx.view.page) {
        .fortress, .party => {
            const fortress = ctx.view.page == .fortress;
            var visible: usize = 0;
            var working: usize = 0;
            for (roster) |*employee| {
                if (fortress and !presence.mapVisible(employee)) continue;
                visible += 1;
                working += @intFromBool(presence.isWorking(employee.state));
            }
            // Arrows keep selecting while details are open; Esc returns.
            if (ctx.view.detail and visible > 0) add(buf, &count, ctx.text(.hint_back));
            if (visible > 1) add(buf, &count, if (fortress) ctx.text(.hint_select) else ctx.text(.hint_select_list));
            if (visible > 0 and !ctx.view.detail) add(buf, &count, ctx.text(.hint_details));
            if (working > 1 or (working == 1 and !(ctx.view.selected < roster.len and presence.isWorking(roster[ctx.view.selected].state)))) add(buf, &count, ctx.text(.hint_next));
            if (!fortress and overflow) add(buf, &count, ctx.text(.hint_scroll));
        },
        .quests, .hall => if (overflow) {
            add(buf, &count, ctx.text(.hint_scroll));
            add(buf, &count, ctx.text(.hint_ends));
        },
        .cemetery => {
            const c = ctx.options.cemetery;
            const readable = c.total > 0 and !(c.error_name != null and !c.incomplete);
            if (ctx.view.cemetery.detail and readable) {
                add(buf, &count, ctx.text(.hint_back));
                if (overflow) add(buf, &count, ctx.text(.hint_scroll));
            } else if (readable) {
                if (c.total > 1) add(buf, &count, ctx.text(.hint_select));
                add(buf, &count, ctx.text(.hint_details));
                if (c.total > c.entries.len) add(buf, &count, ctx.text(.hint_stones));
            }
        },
    }
    add(buf, &count, ctx.text(.hint_pages));
    // Camera keys only move a visible scene.
    if (ctx.view.page == .fortress and sceneShown(ctx)) {
        add(buf, &count, ctx.text(.hint_pan));
        add(buf, &count, ctx.text(.hint_follow));
    }
    return buf[0..count];
}
fn sceneShown(ctx: *const Ctx) bool {
    return switch (layoutFor(ctx.options.cols, ctx.options.rows, ctx.options.plain or ctx.options.sample.color == .none)) {
        .scene, .scene_wide, .outpost => true,
        .text, .too_small => false,
    };
}
/// Key groups five cells apart, two when narrow; then every group but the
/// first (close) shortens to its key alone; then whole groups drop from the end.
fn hintLine(ctx: *const Ctx, width: u16, overflow: bool) ![]const u8 {
    var buf: [8][]const u8 = undefined;
    const groups = hintGroups(ctx, &buf, overflow);
    var keys: [8][]const u8 = undefined;
    for (groups, 0..) |group, index| keys[index] = if (index == 0) group else group[0 .. std.mem.findScalar(u8, group, ' ') orelse group.len];
    var shown: []const []const u8 = groups;
    var keep = groups.len;
    var gap: usize = 5;
    while (true) {
        var total: usize = 0;
        for (shown[0..keep], 0..) |group, index| total += display_width.visibleWidth(group) + @as(usize, if (index == 0) 0 else gap);
        if (total <= width or keep <= 1) break;
        if (gap == 5) gap = 2 else if (shown.ptr == groups.ptr) shown = keys[0..groups.len] else keep -= 1;
    }
    var out: std.ArrayList(u8) = .empty;
    for (shown[0..keep], 0..) |group, index| {
        if (index > 0) try out.appendNTimes(ctx.a, ' ', gap);
        try out.appendSlice(ctx.a, group);
    }
    return out.items;
}
fn drawBottom(ctx: *const Ctx, canvas: *pixel.Canvas, overflow: bool) !void {
    if (canvas.rows == 0) return;
    const banner_rows = try bannerRows(ctx, canvas.cols);
    if (try bannerText(ctx)) |label| {
        const top = canvas.rows -| 2 -| banner_rows;
        dialog(canvas, top, 1, canvas.cols -| 2, banner_rows + 1);
        _ = try wrap(ctx, canvas, label, top + 1, 3, canvas.cols -| 6, banner_rows, .ui_warn);
    }
    canvas.shade(0, canvas.rows - 1, canvas.cols, 1, 3);
    _ = put(canvas, canvas.rows - 1, 1, try hintLine(ctx, canvas.cols -| 2, overflow), .ui_text_dim, canvas.cols -| 2);
}
fn drawCheer(ctx: *const Ctx, canvas: *pixel.Canvas, scale: art.Scale, cam: world.Point) !void {
    const start = ctx.picture.standing.celebrated_ms orelse return;
    const sample = ctx.options.sample;
    const full = sample.runs(.crew_cheer) and !sample.tweenDone(.crew_cheer, start);
    const subtle = !sample.runs(.crew_cheer) and sample.runs(.marker_hold) and !sample.tweenDone(.marker_hold, start);
    if (!full and !subtle) return;
    if (full) ctx.deadline.tween(sample, .crew_cheer, start) else ctx.deadline.tween(sample, .marker_hold, start);
    const progress = if (full) sample.tweenProgress(.crew_cheer, start) else 500;
    const x: i32 = if (full) @intCast(@as(u32, progress) * (canvas.cols + 24) / 1000) else 25;
    const ribbon_left: u16 = @intCast(@max(0, x - 24));
    const ribbon_width: u16 = @intCast(@min(24, @max(0, @min(@as(i32, canvas.cols), x) - ribbon_left)));
    canvas.clearText(ribbon_left, 0, ribbon_width, 1);
    canvas.shade(ribbon_left, 0, ribbon_width, 1, 0);
    canvas.fill((x - 24) * 2, 0, 48, 2, .gold);
    var ribbon = try ctx.fmt(.level, .{rules.levelFor(ctx.picture.standing.xp)});
    // A later XP award is a new level event, not a replay of an old plaque.
    var latest: i64 = if (ctx.picture.standing.award_count > 0) ctx.picture.standing.awards[0].at_ms else 0;
    for (rules.achievements, 0..) |item, index| {
        if (ctx.picture.standing.unlocked[index]) |at| {
            if (at >= latest) {
                latest = at;
                ribbon = try ctx.fmt(.unlocked_line, .{ctx.word("ach_", item.id)});
            }
        }
    }
    const text_left: u16 = @intCast(@max(1, x - 22));
    const text_width: u16 = @intCast(@min(20, @max(0, @min(@as(i32, canvas.cols), x) - text_left - 1)));
    _ = canvas.text(0, text_left, ribbon, .{ .fg = .ink, .bg = .gold }, text_width);
    if (full) {
        const origin = world.size(scale);
        const cx = @divTrunc(origin.w, 2) - cam.x;
        const cy = @divTrunc(origin.h, 3) - cam.y;
        const radius: i32 = @intCast(progress / 70);
        const directions = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 }, .{ 1, 1 }, .{ -1, 1 }, .{ 1, -1 }, .{ -1, -1 } };
        for (directions, 0..) |d, index| canvas.set((cx + d[0] * radius) * 2, cy + d[1] * radius, if (index % 2 == 0) .spark else .magic);
    }
}
/// Reserve whole display cells before writing; wide glyph continuations count
/// as occupied, and a spare cell separates labels on the same row.
fn placeSceneLabel(ctx: *const Ctx, canvas: *pixel.Canvas, row: i32, col: i32, text: []const u8, color: pixel.Slot, right: u16, bottom: u16, shift_rows: bool) !void {
    if (col < 0 or col >= right) return;
    const column: u16 = @intCast(col);
    const shown = try fitEnd(ctx, text, right - column);
    const width: u16 = @intCast(display_width.visibleWidth(shown));
    if (width == 0) return;
    const left = column -| 1;
    const span = width + @intFromBool(column > 0) + @intFromBool(column + width < right);
    const offsets = [_]i32{ 0, -1, -2, 1, 2 };
    for (offsets[0..@as(usize, if (shift_rows) offsets.len else 1)]) |offset| {
        const candidate = row + offset;
        if (candidate < 2 or candidate >= bottom) continue;
        const r: u16 = @intCast(candidate);
        if (!canvas.textVacant(r, left, span)) continue;
        _ = put(canvas, r, column, shown, color, width);
        return;
    }
    // Crowded nonselected labels remain available in Party and details.
}
fn drawNameplate(ctx: *const Ctx, canvas: *pixel.Canvas, scale: art.Scale, cam: world.Point, at: world.Point, label: []const u8, color: pixel.Slot, right: u16, bottom: u16, shift_rows: bool) !void {
    const sprite_h: i32 = if (scale == .full) 12 else 6;
    try placeSceneLabel(ctx, canvas, @divFloor(at.y - cam.y - sprite_h - 3, 2), at.x - cam.x - 3, try fitEnd(ctx, label, max_plate_cells), color, right, bottom, shift_rows);
}
const max_plate_cells = 28;
fn sceneLabel(ctx: *const Ctx, employee: *const model.Employee, level: u16) ![]const u8 {
    return ctx.print("{s} {s}  {s}", .{ try ctx.safe(employee.name.slice()), if (employee.kind == .main) try ctx.fmt(.level, .{level}) else className(ctx, employee.kind), try stateText(ctx, employee.state) });
}
fn paintScene(ctx: *const Ctx, canvas: *pixel.Canvas, kind: LayoutKind) !struct { camera: Camera, scroll: u16 } {
    const scale = scaleFor(kind);
    const plan = planSlots(ctx.picture, scale);
    const roster = ctx.picture.roster.slice();
    var map_view = ctx.view;
    map_view.page = .fortress;
    normalizeSelection(&map_view, &ctx.picture.roster);
    const selected = map_view.selected;
    const has_selected = selected < roster.len and presence.mapVisible(&roster[selected]);
    const level: u16 = @intCast(rules.levelFor(ctx.picture.standing.xp));
    const selected_label = if (has_selected) try sceneLabel(ctx, &roster[selected], level) else "";
    var places: [model.max_employees]Placement = undefined;
    for (roster, 0..) |*employee, index| {
        if (!presence.mapVisible(employee)) continue;
        places[index] = placement(ctx, scale, employee, plan.places[index], plan.slots[index], index == selected);
    }
    const size = world.size(scale);
    const focus = if (has_selected) places[selected].at else world.Point{ .x = @divTrunc(size.w, 2), .y = @divTrunc(size.h, 2) };
    const walk: ?WalkFocus = if (has_selected and places[selected].bounds != null) .{
        .key = std.hash.Wyhash.hash(@intFromEnum(roster[selected].kind), roster[selected].key.slice()),
        .start_ms = roster[selected].moved_ms,
        .bounds = places[selected].bounds.?,
        .destination = plan.places[selected],
        .plate_width = @intCast(@min(28, display_width.visibleWidth(selected_label))),
    } else null;
    var map_ctx = ctx.*;
    map_ctx.view = map_view;
    const cam_state = cameraFor(&map_ctx, scale, sceneWidth(kind, canvas.cols), @as(i32, canvas.rows) * 2, focus, walk);
    const cam: world.Point = .{ .x = cam_state.x, .y = cam_state.y };
    const light = ambience.light(ctx.options.local, ctx.options.theme.light);
    world.paintGround(canvas, scale, cam, ctx.ambientFrame());
    var list = pixel.DrawList.init(ctx.a);
    defer list.deinit(ctx.a);
    var working: std.EnumSet(model.Room) = .initEmpty();
    for (presence.facilities(&ctx.picture.roster)) |facility| {
        if (facility.working) working.insert(facility.id);
    }
    try world.collect(&list, scale, level, light.night >= 500, ctx.ambientFrame(), working);
    for (std.enums.values(model.Room)) |room| {
        if (!working.contains(room)) continue;
        const effect = art.workEffect(scale, room, ctx.ambientFrame());
        const anchor = world.effectAnchor(scale, room);
        try list.add(.{ .base_y = anchor.y + effect.h, .x = anchor.x * 2, .y = anchor.y, .sprite = effect, .order = 200 });
    }
    for (roster, 0..) |*employee, index| {
        if (!presence.mapVisible(employee)) continue;
        const place = places[index];
        if (index == selected) {
            const marker = art.selectionMarker(scale, ctx.poseFrame());
            try list.add(.{ .base_y = place.at.y - 1, .x = place.at.x * 2 - @as(i32, marker.w / 2), .y = place.at.y - 1, .sprite = marker });
        }
        const sprite = art.character(scale, classFor(employee.kind), poseFor(ctx, employee, index, place.walking), place.facing);
        try list.add(.{ .base_y = place.at.y, .x = place.at.x * 2 - @as(i32, sprite.w / 2), .y = place.at.y - sprite.h + 1, .sprite = sprite, .options = .{ .remap = art.clothRemap(classFor(employee.kind), employee.color_slot) }, .order = @intCast(index + 1) });
        const bubble_kind: ?art.Bubble = switch (employee.state) {
            .thinking => .think,
            .awaiting => .alert,
            .failed => .storm,
            else => null,
        };
        if (bubble_kind) |b| {
            const bubble = art.bubble(scale, b, ctx.poseFrame());
            try list.add(.{ .base_y = place.at.y, .x = place.at.x * 2 - @as(i32, bubble.w / 2), .y = place.at.y - sprite.h - bubble.h, .sprite = bubble, .order = 100 });
        }
    }
    list.draw(canvas, cam.x, cam.y);
    if (ctx.options.sample.level == .full and ctx.options.sample.runs(.crew_ambient)) ambience.paintWeather(canvas, ambience.weather(ctx.options.local), ctx.ambientFrame(), if (scale == .full) 48 else 16);
    const label_right = sceneWidth(kind, canvas.cols);
    // Labels belong to the open scene: other pages cover it, and the card
    // and any waiting banner own the rows below it.
    const label_bottom = if (ctx.view.page == .fortress) canvas.rows -| @as(u16, if (ctx.view.detail) 8 else 6) -| try bannerRows(ctx, canvas.cols) else 0;
    // Selected text claims its unchanged anchor before any facility or peer.
    if (has_selected) {
        try drawNameplate(ctx, canvas, scale, cam, places[selected].at, selected_label, .ui_select, label_right, label_bottom, false);
    }
    for (std.enums.values(model.Room)) |room| {
        const at = world.labelAnchor(scale, room);
        const x = at.x - cam.x;
        const y = @divFloor(at.y - cam.y, 2);
        const count = plan.overflow[@intFromEnum(room)];
        const label = if (count > 0) try ctx.print("{s} +{d}", .{ ctx.word("room_", room), count }) else ctx.word("room_", room);
        try placeSceneLabel(ctx, canvas, y, x, label, .ui_text_dim, label_right, label_bottom, false);
    }
    for (roster, 0..) |employee, index| {
        if (!presence.mapVisible(&employee) or index == selected) continue;
        const label = try sceneLabel(ctx, &employee, level);
        const remap = art.clothRemap(classFor(employee.kind), employee.color_slot);
        const color: pixel.Slot = if (remap.len > 0) remap[0].to else .ui_text;
        try drawNameplate(ctx, canvas, scale, cam, places[index].at, label, color, label_right, label_bottom, true);
    }
    ctx.deadline.loop(ctx.options.sample, .crew_ambient);
    for (roster) |employee| {
        if (presence.mapVisible(&employee)) {
            ctx.deadline.loop(ctx.options.sample, .crew_pose);
            break;
        }
    }
    try drawHud(ctx, canvas);
    var frame: PageFrame = .{ .scroll = 0, .overflow = false };
    if (ctx.view.page == .fortress) {
        try drawSelected(ctx, canvas, scale, sceneWidth(kind, canvas.cols));
        if (kind == .scene_wide) try drawParty(ctx, canvas, sceneWidth(kind, canvas.cols));
    } else frame = try drawPage(ctx, canvas);
    try drawCheer(ctx, canvas, scale, cam);
    // Help shares the page scroll, as in the text view.
    if (ctx.view.help) frame = try drawHelp(ctx, canvas, ctx.view.scroll);
    try drawBottom(ctx, canvas, frame.overflow);
    return .{ .camera = cam_state, .scroll = frame.scroll };
}
fn appendWrapped(ctx: *const Ctx, lines: *std.ArrayList(Line), raw: []const u8, width: u16) !void {
    var rest = std.mem.trim(u8, try ctx.safe(raw), " \n\r\t");
    while (nextWrapped(&rest, width)) |line| try lines.append(ctx.a, .{ .text = line });
}
/// Below the minimum size: what is needed, what there is, and the one key.
fn paintTooSmall(ctx: *const Ctx, out: *std.ArrayList(u8), alloc: Allocator, cache: *FrameCache) !void {
    const cols = ctx.options.cols;
    const rows = ctx.options.rows;
    var lines: std.ArrayList(Line) = .empty;
    try appendWrapped(ctx, &lines, try ctx.fmt(.too_small, .{ min_cols, min_rows, cols, rows }), cols);
    try lines.append(ctx.a, .{ .text = try ctx.fmt(.level, .{rules.levelFor(ctx.picture.standing.xp)}) });
    if (ctx.picture.awaiting_user) try lines.append(ctx.a, .{ .text = try awaitingText(ctx) });
    const hint = if (ctx.picture.awaiting_user) ctx.text(.answer_hint) else ctx.text(.close_hint);
    const full = try textFrameFull(ctx, alloc, cache);
    for (0..rows) |r| {
        // The close key outranks the notice only when there is a second row for it.
        const text = if (r == rows - 1 and rows > 1) hint else if (r < lines.items.len) lines.items[r].text else "";
        try emitTextRow(ctx, out, alloc, cache, full, r, text);
    }
}
fn paintText(ctx: *const Ctx, out: *std.ArrayList(u8), alloc: Allocator, cache: *FrameCache) !u16 {
    const cols = ctx.options.cols;
    const rows = ctx.options.rows;
    if (cols == 0 or rows == 0) return ctx.view.scroll;
    var lines: std.ArrayList(Line) = .empty;
    try lines.append(ctx.a, .{ .text = try textTitle(ctx) });
    if (ctx.view.help) {
        try lines.append(ctx.a, .{ .text = ctx.text(.help_title) });
        for (helpItems(ctx)) |item| try appendWrapped(ctx, &lines, item, cols);
    } else if (ctx.view.detail and (ctx.view.page == .fortress or ctx.view.page == .party) and ctx.picture.roster.len > 0 and (ctx.view.page != .fortress or presence.mapVisible(&ctx.picture.roster.items[ctx.view.selected]))) {
        try detailLines(ctx, &ctx.picture.roster.items[@min(ctx.view.selected, ctx.picture.roster.len - 1)], &lines, cols);
    } else try pageLines(ctx, &lines, cols);
    const banner = try bannerText(ctx);
    const height = rows -| 1 -| @intFromBool(banner != null);
    var scroll: u16 = @min(ctx.view.scroll, @as(u16, @intCast(lines.items.len)) -| height);
    if (!ctx.view.help and !ctx.view.detail and (ctx.view.page == .party or ctx.view.page == .fortress) and height > 0 and ctx.picture.roster.len > 0) {
        var selected: u16 = 1;
        for (ctx.picture.roster.slice()[0..@min(ctx.view.selected, ctx.picture.roster.len - 1)]) |*employee| {
            if (ctx.view.page == .fortress and !presence.mapVisible(employee)) continue;
            selected += if (ctx.view.page == .party) @as(u16, 3) else 1;
        }
        if (selected < scroll) scroll = selected;
        if (selected >= scroll + height) scroll = selected + 1 - height;
    }
    const full = try textFrameFull(ctx, alloc, cache);
    var r: u16 = 0;
    while (r < rows) : (r += 1) {
        var text: []const u8 = "";
        if (r == rows - 1) text = try hintLine(ctx, cols, lines.items.len > height) else if (r == rows -| 2 and banner != null) text = banner.? else if (@as(usize, scroll) + r < lines.items.len) text = lines.items[@as(usize, scroll) + r].text;
        try emitTextRow(ctx, out, alloc, cache, full, r, text);
    }
    return scroll;
}
fn emitCanvas(alloc: Allocator, out: *std.ArrayList(u8), canvas: *const pixel.Canvas, options: Options, cache: *FrameCache) !void {
    const pal = pixel.palette(options.theme, ambience.light(options.local, options.theme.light).tint);
    try pixel.emit(alloc, out, canvas, &pal, options.sample.color, &cache.pixels, options.clear, 1);
}
pub fn paint(alloc: Allocator, picture: *const model.Picture, view: View, options: Options, cache: *FrameCache) !Paint {
    var normalized = view;
    normalizeSelection(&normalized, &picture.roster);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var deadline: motion.clock.Deadline = .{};
    for (picture.roster.slice(), 0..) |employee, index| {
        const key = std.hash.Wyhash.hash(@intFromEnum(employee.kind), employee.key.slice());
        if (employee.state != .done) cache.done_ms[index] = null else if (cache.done_ms[index] == null or cache.pose_keys[index] != key) cache.done_ms[index] = options.sample.now_ms;
        cache.pose_keys[index] = key;
    }
    for (picture.roster.len..model.max_employees) |index| cache.done_ms[index] = null;
    const ctx: Ctx = .{ .a = a, .picture = picture, .view = normalized, .options = options, .deadline = &deadline, .done_ms = &cache.done_ms };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "\x1b[?25l");
    const kind = layoutFor(options.cols, options.rows, options.plain or options.sample.color == .none);
    if (options.clear) try out.appendSlice(alloc, "\x1b[H\x1b[2J");
    var scroll = normalized.scroll;
    var camera = normalized.camera;
    var cemetery_scroll = normalized.cemetery.scroll;
    if (normalized.page == .cemetery and kind != .too_small) {
        if (kind == .text or kind == .outpost) {
            cache.pixels.invalidate();
            cemetery_scroll = try paintCemeteryText(&ctx, &out, alloc, cache);
        } else {
            cache.text_hashes.clearRetainingCapacity();
            var canvas = try pixel.Canvas.init(a, options.cols, options.rows);
            defer canvas.deinit(a);
            cemetery_scroll = try drawCemetery(&ctx, &canvas);
            try emitCanvas(alloc, &out, &canvas, options, cache);
        }
    } else if (kind == .too_small) {
        cache.pixels.invalidate();
        try paintTooSmall(&ctx, &out, alloc, cache);
    } else if (kind == .text) {
        cache.pixels.invalidate();
        scroll = try paintText(&ctx, &out, alloc, cache);
    } else {
        cache.text_hashes.clearRetainingCapacity();
        var canvas = try pixel.Canvas.init(a, options.cols, options.rows);
        defer canvas.deinit(a);
        const state = try paintScene(&ctx, &canvas, kind);
        scroll = state.scroll;
        camera = state.camera;
        try emitCanvas(alloc, &out, &canvas, options, cache);
    }
    return .{ .bytes = try out.toOwnedSlice(alloc), .deadline = deadline, .scroll = scroll, .camera = camera, .selected = normalized.selected, .cemetery_scroll = cemetery_scroll };
}
/// Cycles to the next working employee (thinking, tool, or awaiting) in
/// roster order, wrapping; keeps the current selection when nobody else works.
pub fn nextActive(picture: *const model.Picture, selected: u8) u8 {
    const len = picture.roster.len;
    if (len == 0) return 0;
    const current = @min(selected, len - 1);
    var step: usize = 1;
    while (step <= len) : (step += 1) {
        const candidate = (current + step) % len;
        if (presence.isWorking(picture.roster.items[candidate].state)) return @intCast(candidate);
    }
    return current;
}
pub fn move(picture: *const model.Picture, view: View, direction: Direction, cols: u16, rows: u16, plain: bool) u8 {
    const len = picture.roster.len;
    if (len == 0) return 0;
    var normalized = view;
    normalizeSelection(&normalized, &picture.roster);
    const current = @min(normalized.selected, len - 1);
    const kind = layoutFor(cols, rows, plain);
    if (view.page != .fortress) return switch (direction) {
        .up, .left => current -| 1,
        .down, .right => @min(current + 1, len - 1),
    };
    if (!presence.mapVisible(&picture.roster.items[current])) return current;
    if (kind == .text or kind == .too_small) {
        switch (direction) {
            .up, .left => {
                var candidate = current;
                while (candidate > 0) {
                    candidate -= 1;
                    if (presence.mapVisible(&picture.roster.items[candidate])) return candidate;
                }
            },
            .down, .right => {
                var candidate = current + 1;
                while (candidate < len) : (candidate += 1) {
                    if (presence.mapVisible(&picture.roster.items[candidate])) return candidate;
                }
            },
        }
        return current;
    }
    const plan = planSlots(picture, scaleFor(kind));
    const here = plan.places[current];
    var best = current;
    var best_score: i64 = std.math.maxInt(i64);
    for (picture.roster.slice(), 0..) |employee, index| {
        if (index == current or !presence.mapVisible(&employee)) continue;
        const there = plan.places[index];
        const dx: i64 = there.x - here.x;
        const dy: i64 = there.y - here.y;
        const forward = switch (direction) {
            .left => -dx,
            .right => dx,
            .up => -dy,
            .down => dy,
        };
        if (forward <= 0) continue;
        const lateral = switch (direction) {
            .left, .right => @abs(dy),
            .up, .down => @abs(dx),
        };
        const score = forward + 2 * @as(i64, @intCast(lateral));
        if (score < best_score) {
            best_score = score;
            best = @intCast(index);
        }
    }
    return best;
}
