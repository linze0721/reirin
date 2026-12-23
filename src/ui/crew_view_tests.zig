//! `/crew` composition tests exercise terminal output, semantic content,
//! motion scheduling, spatial navigation, camera control, and cell budgets.
//! Pixel-art shapes and decorative title strings are deliberately not pinned.
const std = @import("std");
const test_tier = @import("test_tier");
const view_mod = @import("crew_view.zig");
const model = @import("../core/crew/model.zig");
const memorial = @import("../core/crew/memorial.zig");
const rules = @import("../core/crew/rules.zig");
const i18n = @import("../core/i18n/i18n.zig");
const display_width = @import("../core/shared/display_width.zig");
const motion = @import("motion.zig");
const terminal = @import("../core/terminal/engine.zig");
const io_mod = @import("../core/shared/io.zig");
const art = @import("crew/art.zig");
const world = @import("crew/world.zig");
const ambience = @import("crew/ambience.zig");
const pixel = @import("crew/pixel.zig");

const testing = std.testing;
const Picture = model.Picture;

const Mode = struct { plain: bool, color: motion.ColorCapability };
const Layout = struct { cols: u16, rows: u16, plain: bool, color: motion.ColorCapability };
const text_modes = [_]Mode{
    .{ .plain = false, .color = .truecolor },
    .{ .plain = true, .color = .truecolor },
    .{ .plain = false, .color = .none },
};

fn employee(kind: model.Kind, key: []const u8, name: []const u8, state: model.State, room: model.Room, tool: model.ToolFamily, activity: []const u8) model.Employee {
    return .{
        .kind = kind,
        .key = .init(key),
        .name = .init(name),
        .state = state,
        .room = room,
        .from_room = room,
        .tool = tool,
        .activity = .init(activity),
    };
}

fn fixture() Picture {
    var picture: Picture = .{ .now_wall_ms = 72_000 };
    picture.roster.append(employee(.main, "main", "main", .tool, .terminal_lab, .command, "shell make test"));
    picture.roster.append(employee(.planner, "planner", "planner", .thinking, .planning_board, .none, ""));
    var reviewer = employee(.subagent_named, "agent:reviewer", "reviewer", .tool, .library, .read, "read src/lexer.zig");
    reviewer.color_slot = 1;
    picture.roster.append(reviewer);
    var run = employee(.subagent_run, "run:2", "run #2", .tool, .workshop, .edit, "edit README.md");
    run.color_slot = 2;
    picture.roster.append(run);
    picture.mission = .{ .active = true, .goal = .init("Fix parser crash"), .started_ms = 0, .xp = 67, .tool_calls = 9, .failed_tools = 1, .tests_fixed = 1, .stages_cleared = 2, .files_committed = 1 };
    const stages = [_]struct { []const u8, model.StageState }{
        .{ "Reproduce", .cleared }, .{ "Locate", .cleared }, .{ "Patch", .in_progress }, .{ "Run tests", .pending }, .{ "Update docs", .blocked },
    };
    for (stages, 0..) |stage, index| picture.mission.stages[index] = .{ .key = .init(stage[0]), .label = .init(stage[0]), .state = stage[1] };
    picture.mission.stage_count = stages.len;
    picture.standing.xp = 1240;
    picture.standing.counters = .{ .tests_fixed = 3, .stages_cleared = 21, .files_committed = 64, .turns_completed = 40, .approvals_granted = 12 };
    picture.standing.streak = 4;
    picture.standing.awards[0] = .{ .kind = .test_fixed, .xp = 50, .label = .init("make test"), .at_ms = 100 };
    picture.standing.awards[1] = .{ .kind = .stage_cleared, .xp = 15, .label = .init("Locate"), .at_ms = 90 };
    picture.standing.awards[2] = .{ .kind = .turn_completed, .xp = 10, .at_ms = 80 };
    picture.standing.award_count = 3;
    picture.standing.unlocked[@intFromEnum(rules.AchievementId.first_green)] = 100;
    picture.services = .{ .turn_running = true, .planner = .thinking };
    return picture;
}

fn cemeteryEntry(child_id: []const u8, name: []const u8, outcome: memorial.Outcome, report: ?memorial.Report) memorial.Entry {
    return .{
        .parent_id = .init("crew-parent"),
        .child_id = .init(child_id),
        .name = .init(name),
        .root_turn_id = 1,
        .work_id = .init(child_id),
        .work_generation = 1,
        .ended_at_ms = 60_000,
        .outcome = outcome,
        .report = report,
    };
}

fn cemeteryEntries(alloc: std.mem.Allocator, count: usize) ![]memorial.Entry {
    const entries = try alloc.alloc(memorial.Entry, count);
    for (entries, 0..) |*entry, index| {
        const id = try std.fmt.allocPrint(alloc, "child-{d:0>3}", .{index});
        const name = try std.fmt.allocPrint(alloc, "Stone-{d:0>3}", .{index});
        const cause = try std.fmt.allocPrint(alloc, "cause-{d:0>3}", .{index});
        const bio = try std.fmt.allocPrint(alloc, "biography-{d:0>3}", .{index});
        const last_words = try std.fmt.allocPrint(alloc, "farewell-{d:0>3}", .{index});
        entry.* = cemeteryEntry(id, name, .completed, try memorial.Report.init(cause, bio, last_words));
    }
    return entries;
}

/// The production VT engine interprets CUP columns, SGR, erasures, wide
/// characters, and overwrites. Check addresses before feeding them because a
/// real VT clamps invalid CUP coordinates instead of reporting overflow.
const Decoder = struct {
    grid: terminal.Grid,

    fn init(alloc: std.mem.Allocator, cols: u16, rows: u16) !Decoder {
        return .{ .grid = try terminal.Grid.init(alloc, cols, rows) };
    }

    fn deinit(self: *Decoder) void {
        self.grid.deinit();
    }

    fn apply(self: *Decoder, bytes: []const u8) !void {
        var stats: terminal.FeedStats = .{};
        var i: usize = 0;
        while (i < bytes.len) {
            if (bytes[i] == 0x1b) {
                const end = display_width.ansiSequenceEnd(bytes, i);
                if (end <= i + 2 or bytes[i + 1] != '[') return error.UnexpectedTerminalSequence;
                const sequence = bytes[i..end];
                const final = sequence[sequence.len - 1];
                if (final == 'H' or final == 'f') {
                    var params = std.mem.splitScalar(u8, sequence[2 .. sequence.len - 1], ';');
                    const row = try coordinate(params.next());
                    const col = try coordinate(params.next());
                    if (params.next() != null or row > self.grid.rows or col > self.grid.cols) return error.DrawOutsideViewport;
                }
                try self.grid.feedWithStats(sequence, &stats);
                i = end;
                continue;
            }
            const unit = display_width.displayUnitAt(bytes, i);
            if (unit.byte_len == 0) return error.InvalidDisplayUnit;
            const text = bytes[i .. i + unit.byte_len];
            var utf8 = (try std.unicode.Utf8View.init(text)).iterator();
            while (utf8.nextCodepoint()) |cp| {
                if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return error.UnsafeTerminalText;
                if (cp >= 0x2500 and cp <= 0x257f) return error.LineFrameGlyph;
            }
            if (unit.cell_width > 0 and (self.grid.pending_wrap or
                unit.cell_width > @as(usize, self.grid.cols) + 1 - self.grid.cursor_col)) return error.DrawOutsideViewport;
            try self.grid.feedWithStats(text, &stats);
            i += unit.byte_len;
        }
        if (stats.scrolled or stats.max_row_touched > self.grid.rows) return error.DrawOutsideViewport;
    }

    fn coordinate(raw: ?[]const u8) !u16 {
        const value = raw orelse return 1;
        if (value.len == 0) return 1;
        return @max(1, try std.fmt.parseInt(u16, value, 10));
    }

    fn screen(self: *const Decoder, alloc: std.mem.Allocator) !Screen {
        const lines = try alloc.alloc([]const u8, self.grid.rows);
        for (lines, 1..) |*line, row| {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(self.grid.alloc);
            try self.grid.rowText(@intCast(row), &text);
            try testing.expectEqual(@as(usize, self.grid.cols), display_width.visibleWidth(text.items));
            line.* = try alloc.dupe(u8, text.items);
        }
        return .{ .lines = lines };
    }

    fn expectWideCells(self: *const Decoder) !void {
        for (1..@as(usize, self.grid.rows) + 1) |row| {
            for (1..@as(usize, self.grid.cols) + 1) |col| {
                const cell = self.grid.cellAt(@intCast(row), @intCast(col)).?;
                switch (cell.width) {
                    0 => {
                        try testing.expect(col > 1);
                        const lead = self.grid.cellAt(@intCast(row), @intCast(col - 1)).?;
                        try testing.expectEqual(@as(u8, 2), lead.width);
                        try testing.expectEqual(@as(u21, 0), cell.codepoint);
                        try testing.expectEqual(@as(u32, 0), cell.combining_suffix_id);
                        try testing.expect(cell.style.eql(lead.style));
                    },
                    1 => {},
                    2 => {
                        try testing.expect(col < self.grid.cols);
                        const continuation = self.grid.cellAt(@intCast(row), @intCast(col + 1)).?;
                        try testing.expectEqual(@as(u8, 0), continuation.width);
                        try testing.expectEqual(@as(u21, 0), continuation.codepoint);
                        try testing.expect(continuation.style.eql(cell.style));
                    },
                    else => return error.InvalidWideCell,
                }
            }
        }
    }
};

const Screen = struct {
    lines: []const []const u8,

    fn contains(self: Screen, needle: []const u8) bool {
        for (self.lines) |line| if (std.mem.find(u8, line, needle) != null) return true;
        return false;
    }

    /// A space-free identity may wrap anywhere; terminal padding is not part
    /// of the token, and no particular wrap column is part of the contract.
    fn containsWrappedToken(self: Screen, alloc: std.mem.Allocator, token: []const u8) !bool {
        try testing.expect(std.mem.findScalar(u8, token, ' ') == null);
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(alloc);
        for (self.lines) |line| try joined.appendSlice(alloc, std.mem.trim(u8, line, " "));
        return std.mem.find(u8, joined.items, token) != null;
    }
};

fn render(arena: std.mem.Allocator, picture: *const Picture, view: view_mod.View, options: view_mod.Options) !struct { screen: Screen, bytes: []const u8, deadline: motion.clock.Deadline, camera: view_mod.Camera, selected: u8, cemetery_scroll: u16 } {
    var cache: view_mod.FrameCache = .{};
    defer cache.deinit(testing.allocator);
    var clear_options = options;
    clear_options.clear = true;
    const frame = try view_mod.paint(testing.allocator, picture, view, clear_options, &cache);
    defer frame.deinit(testing.allocator);
    var decoder = try Decoder.init(testing.allocator, options.cols, options.rows);
    defer decoder.deinit();
    try decoder.apply(frame.bytes);
    return .{ .screen = try decoder.screen(arena), .bytes = try arena.dupe(u8, frame.bytes), .deadline = frame.deadline, .camera = frame.camera, .selected = frame.selected, .cemetery_scroll = frame.cemetery_scroll };
}

/// Paints exactly like `render` for frames whose screen and bytes are never
/// inspected, skipping terminal decoding and copies of the frame bytes.
fn paintMeta(picture: *const Picture, view: view_mod.View, options: view_mod.Options) !struct { deadline: motion.clock.Deadline, camera: view_mod.Camera } {
    var cache: view_mod.FrameCache = .{};
    defer cache.deinit(testing.allocator);
    var clear_options = options;
    clear_options.clear = true;
    const frame = try view_mod.paint(testing.allocator, picture, view, clear_options, &cache);
    defer frame.deinit(testing.allocator);
    return .{ .deadline = frame.deadline, .camera = frame.camera };
}

/// Any glyph of the quadrant block set (U+2580..U+259F) is a scene pixel.
fn isPixelGlyph(cp: u21) bool {
    return cp >= 0x2580 and cp <= 0x259f;
}

const TextPosition = struct { row: u16, col: u16 };

fn findText(screen: Screen, needle: []const u8, first_row: u16, last_row: u16, last_col: u16) ?TextPosition {
    for (first_row..@as(usize, last_row) + 1) |row| {
        const line = display_width.prefixByWidth(screen.lines[row - 1], last_col);
        if (std.mem.find(u8, line, needle)) |offset| return .{ .row = @intCast(row), .col = @intCast(display_width.visibleWidth(line[0..offset]) + 1) };
    }
    return null;
}

fn expectTextAt(screen: Screen, position: TextPosition, text: []const u8) !void {
    const line = screen.lines[position.row - 1];
    const before = display_width.prefixByWidth(line, position.col - 1);
    try testing.expectEqual(@as(usize, position.col - 1), display_width.visibleWidth(before));
    try testing.expectEqualStrings(text, display_width.prefixByWidth(line[before.len..], display_width.visibleWidth(text)));
}
/// The view's end truncation: text wider than `width` keeps `width - 1` cells and `…`.
fn fitted(arena: std.mem.Allocator, text: []const u8, width: usize) ![]const u8 {
    if (display_width.visibleWidth(text) <= width) return text;
    return std.fmt.allocPrint(arena, "{s}…", .{display_width.prefixByWidth(text, width - 1)});
}

fn terminalColor(rgb: anytype) terminal.Color {
    return .{ .rgb = .{ .r = rgb.r, .g = rgb.g, .b = rgb.b } };
}

fn expectTextForeground(grid: terminal.Grid, position: TextPosition, text: []const u8, color: terminal.Color) !void {
    try testing.expect(color == .rgb);
    for (0..display_width.visibleWidth(text)) |offset| {
        const cell = grid.cellAt(position.row, @intCast(position.col + offset)).?;
        try testing.expect(cell.style.fg.eql(color));
    }
}

/// Nameplate colors identify text, not half-block sprite pixels. Every visible
/// fragment must belong to one intact prefix at its original column; a missing
/// nonselected plate is valid, but a suffix left by an overwrite is not.
fn expectSceneNameplate(decoder: *const Decoder, screen: Screen, label: []const u8, color: terminal.Color, col: u16, scene_cols: u16, last_row: u16) !?u16 {
    const width = display_width.visibleWidth(label);
    try testing.expect(width > 0 and width <= 28);
    var label_row: ?u16 = null;
    for (3..@as(usize, last_row) + 1) |row| {
        for (1..@as(usize, scene_cols) + 1) |column| {
            const cell = decoder.grid.cellAt(@intCast(row), @intCast(column)).?;
            if (!cell.style.fg.eql(color) or cell.width == 0 or cell.codepoint == ' ' or isPixelGlyph(cell.codepoint)) continue;
            if (label_row) |previous| try testing.expectEqual(previous, @as(u16, @intCast(row)));
            label_row = @intCast(row);
            try testing.expect(column >= col and column < col + width);
        }
    }
    if (label_row) |row| {
        const position: TextPosition = .{ .row = row, .col = col };
        try expectTextAt(screen, position, label);
        try expectTextForeground(decoder.grid, position, label, color);
    }
    return label_row;
}

fn expectScenePixelTint(day: terminal.Grid, night: terminal.Grid, scene_cols: u16, last_row: u16, day_color: terminal.Color, night_color: terminal.Color) !void {
    try testing.expect(!day_color.eql(night_color));
    for (3..@as(usize, last_row) + 1) |row| {
        for (1..@as(usize, scene_cols) + 1) |col| {
            const before = day.cellAt(@intCast(row), @intCast(col)).?;
            const after = night.cellAt(@intCast(row), @intCast(col)).?;
            if (before.codepoint != after.codepoint or before.width != after.width) continue;
            if ((before.style.fg.eql(day_color) and after.style.fg.eql(night_color)) or
                (before.style.bg.eql(day_color) and after.style.bg.eql(night_color))) return;
        }
    }
    return error.ScenePixelTintMissing;
}

fn expectTextOnly(bytes: []const u8) !void {
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(bytes, i);
            try testing.expect(bytes[end - 1] != 'm');
            i = end;
        } else {
            const len = try std.unicode.utf8ByteSequenceLength(bytes[i]);
            const cp = try std.unicode.utf8Decode(bytes[i .. i + len]);
            try testing.expect(cp < 0x2580 or cp > 0x259f);
            i += len;
        }
    }
}

fn localFor(weather: ambience.Weather) !io_mod.LocalClock {
    // Search valid January dates, never the host's clock or timezone.
    for (2020..2030) |year| {
        for (0..31) |day| {
            const local: io_mod.LocalClock = .{ .minutes = 12 * 60, .year = @intCast(year), .yday = @intCast(day), .month = 1 };
            if (ambience.weather(local) == weather) return local;
        }
    }
    return error.WeatherFixtureUnavailable;
}

fn nearest(points: []const world.Point, selected: u8, direction: view_mod.Direction) u8 {
    const origin = points[selected];
    var best = selected;
    var score: u64 = std.math.maxInt(u64);
    for (points, 0..) |point, index| {
        const dx = point.x - origin.x;
        const dy = point.y - origin.y;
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
        const candidate = @as(u64, @intCast(forward)) + 2 * @as(u64, lateral);
        if (candidate < score) {
            best = @intCast(index);
            score = candidate;
        }
    }
    return best;
}

/// Independently intersect every route vertex's sprite/nameplate rectangle
/// with the unobscured scene. A long fixture name fills the 28-cell plate.
fn wholeWalkFitCamera(scale: art.Scale, route: []const world.Point, current: world.Point, width: i32, height: i32) ?world.Point {
    const sprite = art.character(scale, .knight, .walk0, .down);
    // Sprite widths are sub-pixels; the world half-width is in columns.
    const left = @max(@as(i32, sprite.w / 4), 3);
    var min_x = route[0].x - left;
    var max_x = route[0].x + 24;
    var min_y = route[0].y - sprite.h - 4;
    var max_y = route[0].y + 1;
    for (route[1..]) |point| {
        min_x = @min(min_x, point.x - left);
        max_x = @max(max_x, point.x + 24);
        min_y = @min(min_y, point.y - sprite.h - 4);
        max_y = @max(max_y, point.y + 1);
    }
    const size = world.size(scale);
    const first = world.clampCameraOver(scale, .{ .x = 0, .y = 0 }, width, height);
    const last = world.clampCameraOver(scale, .{ .x = size.w, .y = size.h }, width, height);
    const low_x = @max(first.x, max_x - (width - 1));
    const high_x = @min(last.x, min_x);
    // HUD occupies the top four pixels; the short selection dialog and footer
    // occupy the bottom twelve. Scrolling uses even world-pixel Y positions.
    var low_y = @max(first.y, max_y - (height - 13));
    var high_y = @min(last.y, min_y - 4);
    if (size.h > height) {
        low_y = @divFloor(low_y + 1, 2) * 2;
        high_y = @divFloor(high_y, 2) * 2;
    }
    if (low_x > high_x or low_y > high_y) return null;
    return .{ .x = std.math.clamp(current.x, low_x, high_x), .y = std.math.clamp(current.y, low_y, high_y) };
}

test "crew every page stays within its viewport without line frames" {
    try test_tier.requireSlow();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picture = fixture();
    picture.roster.items[3].name = .init("侦察员 e\xcc\x81");
    picture.roster.items[3].activity = .init("読む src/長い名前.zig and report findings");
    const sizes = [_][2]u16{ .{ 150, 44 }, .{ 120, 34 }, .{ 119, 34 }, .{ 86, 24 }, .{ 85, 24 }, .{ 60, 20 }, .{ 40, 10 }, .{ 39, 10 }, .{ 36, 8 }, .{ 20, 4 }, .{ 1, 1 } };
    for (sizes) |size| {
        for (std.enums.values(view_mod.Page)) |page| {
            for ([_]bool{ false, true }) |help| {
                _ = try render(arena, &picture, .{ .page = page, .help = help }, .{ .cols = size[0], .rows = size[1] });
                _ = try render(arena, &picture, .{ .page = page, .selected = 3, .detail = true, .scroll = std.math.maxInt(u16) }, .{ .cols = size[0], .rows = size[1], .plain = true, .sample = .{ .color = .none } });
            }
        }
    }
    for (std.enums.values(view_mod.Page)) |page| {
        _ = try render(arena, &picture, .{ .page = page, .selected = 3, .detail = true }, .{ .cols = 40, .rows = 10, .sample = .{ .level = .off } });
    }
}

test "crew every service class shows its localized name and a portrait with its cloth color" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picture = fixture();
    const classes = [_]art.Class{ .knight, .strategist, .mercenary };
    const labels = [_][]const u8{ "Knight", "Strategist", "Mercenary" };
    for (classes, labels, 0..) |class, label, index| {
        try testing.expect(std.mem.findScalar(pixel.Slot, art.portrait(class).px, art.clothRemap(class, 0)[0].to) != null);
        const result = try render(arena, &picture, .{ .page = .party, .selected = @intCast(index), .detail = true }, .{ .cols = 60, .rows = 20, .sample = .{ .level = .off } });
        try testing.expect(result.screen.contains(label));
    }
}

test "crew colliding nameplates preserve the selected prefix and whole wide characters" {
    try test_tier.requireSlow();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const names = [_][2][]const u8{
        .{ "main", "alpha" },
        .{ "主界 e\xcc\x81", "侦察员 alpha" },
        // Both final wide glyphs cross the 28-cell clipping boundary.
        .{ "main界ABCDEFGHIJKLMNOPQRSTU界", "alpha星ABCDEFGHIJKLMNOPQRST界" },
    };
    const layouts = [_]struct { cols: u16, rows: u16, scene_cols: u16, scale: art.Scale }{
        .{ .cols = 150, .rows = 44, .scene_cols = 117, .scale = .full },
        .{ .cols = 86, .rows = 24, .scene_cols = 86, .scale = .full },
        .{ .cols = 60, .rows = 20, .scene_cols = 60, .scale = .outpost },
    };
    for (names) |pair| {
        var picture: Picture = .{};
        picture.roster.append(employee(.main, "main", pair[0], .idle, .library, .none, "main detail proof"));
        var alpha = employee(.subagent_named, "agent:alpha", pair[1], .thinking, .library, .none, "alpha detail proof");
        alpha.color_slot = 2;
        picture.roster.append(alpha);
        const labels = [_][]const u8{
            try std.fmt.allocPrint(arena, "{s} Lv 1  ○ idle", .{pair[0]}),
            try std.fmt.allocPrint(arena, "{s} Mercenary  ● thinking", .{pair[1]}),
        };
        for (layouts) |layout| {
            const options: view_mod.Options = .{ .cols = layout.cols, .rows = layout.rows, .sample = .{ .level = .off, .color = .truecolor } };
            const pal = pixel.palette(options.theme, .{});
            for ([_]u8{ 0, 1 }) |selected| {
                for ([_]bool{ false, true }) |detail| {
                    const result = try render(arena, &picture, .{ .selected = selected, .detail = detail }, options);
                    var decoder = try Decoder.init(testing.allocator, layout.cols, layout.rows);
                    defer decoder.deinit();
                    try decoder.apply(result.bytes);
                    try decoder.expectWideCells();
                    // The HUD, Party column and selected details are not scene
                    // evidence: a surviving copy there cannot mask corruption.
                    const scene_last_row = layout.rows - @as(u16, if (detail) 8 else 6);
                    var plate_rows: [2]?u16 = .{ null, null };
                    for (picture.roster.slice(), 0..) |member, index| {
                        const at = world.slot(layout.scale, .library, @intCast(index)).?;
                        const col: u16 = @intCast(at.x - result.camera.x - 2);
                        const sprite_h: i32 = if (layout.scale == .full) 12 else 6;
                        const preferred_row: u16 = @intCast(@divFloor(at.y - result.camera.y - sprite_h - 3, 2) + 1);
                        const prefix = try fitted(arena, labels[index], @min(28, layout.scene_cols + 1 - col));
                        const class: art.Class = if (member.kind == .main) .knight else .mercenary;
                        const slot: pixel.Slot = if (index == selected) .ui_select else art.clothRemap(class, member.color_slot)[0].to;
                        plate_rows[index] = try expectSceneNameplate(&decoder, result.screen, prefix, terminalColor(pal.text_slots[@intFromEnum(slot)].rgb), col, layout.scene_cols, scene_last_row);
                        if (index == selected) {
                            try testing.expect(plate_rows[index] != null);
                            try testing.expectEqual(preferred_row, plate_rows[index].?);
                        } else if (plate_rows[index]) |row| {
                            try testing.expect(@abs(@as(i32, row) - preferred_row) <= 2);
                        }
                    }
                    if (plate_rows[1 - selected]) |row| try testing.expect(row != plate_rows[selected].?);
                    const member = picture.roster.items[selected];
                    const detail_label = try std.fmt.allocPrint(arena, "{s}  {s}", .{ member.name.slice(), if (selected == 0) "Knight" else "Mercenary" });
                    try testing.expect(findText(result.screen, detail_label, scene_last_row + 1, layout.rows - 2, layout.scene_cols) != null);
                    try testing.expect(findText(result.screen, member.activity.slice(), scene_last_row + 1, layout.rows - 2, layout.scene_cols) != null);
                    if (layout.scene_cols < layout.cols) {
                        for (picture.roster.slice(), 0..) |party_member, index| {
                            // Long names end with `…` so the state column stays whole.
                            try expectTextAt(result.screen, .{ .row = @intCast(4 + index), .col = layout.scene_cols + 4 }, display_width.prefixByWidth(party_member.name.slice(), 12));
                        }
                    }
                }
                const party = try render(arena, &picture, .{ .page = .party, .selected = selected }, options);
                for (picture.roster.slice(), 0..) |member, index| {
                    const party_label = try std.fmt.allocPrint(arena, "{s}  {s}", .{ member.name.slice(), if (index == 0) "Knight" else "Mercenary" });
                    try expectTextAt(party.screen, .{ .row = @intCast(5 + index * 3), .col = 7 }, party_label);
                    try expectTextAt(party.screen, .{ .row = @intCast(7 + index * 3), .col = 7 }, member.activity.slice());
                }
            }
        }
    }
}

test "crew plain and color none emit no SGR or block glyphs on any page" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picture = fixture();
    for (std.enums.values(view_mod.Page)) |page| {
        for (text_modes) |mode| {
            const result = try render(arena, &picture, .{ .page = page }, .{ .cols = 120, .rows = 34, .sample = .{ .color = mode.color }, .plain = mode.plain });
            if (mode.plain or mode.color == .none) try expectTextOnly(result.bytes);
        }
    }
    const text = try render(arena, &picture, .{ .page = .party }, .{ .cols = 120, .rows = 34, .sample = .{ .color = .none } });
    try testing.expect(text.screen.contains("main"));
    try testing.expect(text.screen.contains("Alchemy Lab"));
}

test "crew motion off is byte identical and never schedules a deadline" {
    try test_tier.requireSlow();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picture = fixture();
    picture.roster.items[0].from_room = .bullpen;
    picture.roster.items[0].moved_ms = 1_000;
    picture.standing.celebrated_ms = 1_000;
    const local = try localFor(.rain);
    for (std.enums.values(view_mod.Page)) |page| {
        const a = try render(arena, &picture, .{ .page = page }, .{ .cols = 150, .rows = 44, .sample = .{ .level = .off, .now_ms = 1_100 }, .local = local });
        const b = try render(arena, &picture, .{ .page = page }, .{ .cols = 150, .rows = 44, .sample = .{ .level = .off, .now_ms = 9_900 }, .local = local });
        try testing.expectEqualStrings(a.bytes, b.bytes);
        try testing.expectEqual(@as(?i64, null), a.deadline.at());
        try testing.expectEqual(@as(?i64, null), b.deadline.at());
    }
}

test "crew sanitizes untrusted text including ESC raw C1 and UTF8 C1" {
    try test_tier.requireSlow();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const payloads = [_][]const u8{ "Safe\x1b[999;999H\x1b]52;c;bad\x07", "Safe\xc2\x9b31m\xc2\x9dtitle\xc2\x9c", "Safe\x9b31m\x9dtitle\x9c\x00\x08\r\n\t" };
    for (payloads) |payload| {
        var picture = fixture();
        // Every page receives untrusted content, including the independently
        // paged cemetery rather than an empty cemetery that has nothing to show.
        const entries = [_]memorial.Entry{cemeteryEntry("unsafe-projection-child", payload, .failed, .{
            .cause = .init(payload),
            .bio = .init(payload),
            .last_words = .init(payload),
        })};
        for (picture.roster.items[0..picture.roster.len]) |*member| {
            member.name = .init(payload);
            member.activity = .init(payload);
        }
        picture.mission.goal = .init(payload);
        picture.mission.stages[0].label = .init(payload);
        picture.standing.awards[0].label = .init(payload);
        picture.standing.recovered_from = .init(payload);
        for (std.enums.values(view_mod.Page)) |page| {
            for ([_]motion.ColorCapability{ .truecolor, .none }) |color| {
                const result = try render(arena, &picture, .{ .page = page, .selected = 3, .detail = true, .cemetery = .{ .detail = true } }, .{ .cols = 150, .rows = 44, .sample = .{ .color = color }, .workspace_name = payload, .cemetery = .{ .entries = &entries, .total = entries.len } });
                try testing.expect(std.mem.find(u8, result.bytes, "\x1b[999;999H") == null);
                try testing.expect(std.mem.find(u8, result.bytes, "\x1b]") == null);
                try testing.expect(result.screen.contains("Safe"));
            }
        }
    }
}

test "crew scene selection uses world distance even outside the viewport" {
    var picture: Picture = .{};
    for (std.enums.values(model.Room)) |room| picture.roster.append(employee(.subagent_named, @tagName(room), @tagName(room), .thinking, room, .none, ""));
    // Off-duty employees are not scene candidates, although list navigation
    // still includes them.
    picture.roster.append(employee(.planner, "off", "off", .off, .library, .none, ""));
    for ([_]struct { scale: art.Scale, cols: u16, rows: u16 }{ .{ .scale = .full, .cols = 86, .rows = 24 }, .{ .scale = .full, .cols = 120, .rows = 34 }, .{ .scale = .outpost, .cols = 40, .rows = 10 } }) |layout| {
        var points: [std.enums.values(model.Room).len]world.Point = undefined;
        for (std.enums.values(model.Room), 0..) |room, index| points[index] = world.slot(layout.scale, room, 0).?;
        for (points, 0..) |_, selected| {
            for (std.enums.values(view_mod.Direction)) |direction| {
                const expected = nearest(&points, @intCast(selected), direction);
                const view: view_mod.View = .{ .selected = @intCast(selected), .camera = .{ .follow = false, .x = 0, .y = 0 } };
                try testing.expectEqual(expected, view_mod.move(&picture, view, direction, layout.cols, layout.rows, false));
            }
        }
        // Archive and Alchemy Lab cannot share the small/full viewport.
        const from: u8 = @intFromEnum(model.Room.library);
        const to: u8 = @intFromEnum(model.Room.terminal_lab);
        try testing.expect(points[to].x - points[from].x > layout.cols);
        var pair: Picture = .{};
        pair.roster.append(picture.roster.items[from]);
        pair.roster.append(picture.roster.items[to]);
        try testing.expectEqual(@as(u8, 1), view_mod.move(&pair, .{ .camera = .{ .follow = false } }, .right, layout.cols, layout.rows, false));
    }
    try testing.expectEqual(@as(u8, 1), view_mod.move(&picture, .{ .page = .party }, .down, 120, 34, false));
    try testing.expectEqual(@as(u8, 1), view_mod.move(&picture, .{}, .down, 120, 34, true));
    try testing.expectEqual(@as(u8, 0), view_mod.move(&picture, .{ .page = .party }, .up, 120, 34, false));
    try testing.expectEqual(@as(u8, 6), view_mod.move(&picture, .{ .page = .party, .selected = 5 }, .down, 120, 34, false));
    const empty: Picture = .{};
    try testing.expectEqual(@as(u8, 0), view_mod.move(&empty, .{}, .right, 86, 24, false));
}

test "crew overflow employees remain spatially selectable in the plaza" {
    var picture: Picture = .{};
    const count = world.capacity(.library) + 4;
    for (0..count) |_| picture.roster.append(employee(.subagent_run, "run", "run", .thinking, .library, .none, ""));
    for ([_]art.Scale{ .full, .outpost }) |scale| {
        var points: [model.max_employees]world.Point = undefined;
        for (0..count) |index| points[index] = world.slot(scale, .library, @intCast(index)) orelse world.overflow(scale, @intCast(index - world.capacity(.library)));
        const cols: u16 = if (scale == .full) 86 else 40;
        const rows: u16 = if (scale == .full) 24 else 10;
        for (0..count) |selected| {
            for (std.enums.values(view_mod.Direction)) |direction| try testing.expectEqual(nearest(points[0..count], @intCast(selected), direction), view_mod.move(&picture, .{ .selected = @intCast(selected) }, direction, cols, rows, false));
        }
    }
}

test "crew camera pan clamps and follow resumes selected tracking" {
    const still: motion.Sample = .{ .level = .off, .now_ms = 1_000 };
    var view: view_mod.View = .{ .camera = .{ .x = 40, .y = 32 } };
    view_mod.pan(&view, .right, 86, 24, still);
    try testing.expect(!view.camera.follow);
    try testing.expect(view.camera.x > 40);
    try testing.expectEqual(@as(i32, 32), view.camera.y);
    view_mod.pan(&view, .left, 86, 24, still);
    try testing.expectEqual(@as(i32, 40), view.camera.x);
    view_mod.pan(&view, .down, 86, 24, still);
    try testing.expect(view.camera.y > 32);
    view_mod.pan(&view, .up, 86, 24, still);
    try testing.expectEqual(@as(i32, 32), view.camera.y);
    for (0..100) |_| {
        view_mod.pan(&view, .right, 86, 24, still);
        view_mod.pan(&view, .down, 86, 24, still);
    }
    const edge = view.camera;
    view_mod.pan(&view, .right, 86, 24, still);
    view_mod.pan(&view, .down, 86, 24, still);
    try testing.expectEqual(edge.x, view.camera.x);
    try testing.expectEqual(edge.y, view.camera.y);
    view_mod.follow(&view);
    try testing.expect(view.camera.follow);
    try testing.expectEqual(@as(?i64, null), view.camera.pan_start_ms);
    view_mod.pan(&view, .left, 86, 24, .{ .level = .full, .now_ms = 2_000 });
    try testing.expect(!view.camera.follow);
    try testing.expectEqual(@as(?i64, null), view.camera.pan_start_ms);
    view_mod.follow(&view);
    try testing.expectEqual(@as(?i64, null), view.camera.pan_start_ms);
    view_mod.pan(&view, .right, 300, 100, still);
    // Wide layout reserves the floating Party column from the followed viewport.
    try testing.expectEqual(@divFloor(world.size(.full).w - (300 - 33), 2), view.camera.x);
    try testing.expect(view.camera.y < 0);
}

test "crew selection and refollow recenter within 160 milliseconds only at full motion" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picture = fixture();
    var options: view_mod.Options = .{ .cols = 86, .rows = 24, .sample = .{ .level = .full, .now_ms = 1_000 } };
    const initial = try render(arena, &picture, .{}, options);
    var view: view_mod.View = .{ .selected = 3, .camera = initial.camera };
    options.sample.now_ms = 1_100;
    const start = try render(arena, &picture, view, options);
    try testing.expectEqual(initial.camera.x, start.camera.x);
    try testing.expectEqual(initial.camera.y, start.camera.y);
    try testing.expectEqual(@as(?i64, 1_100), start.camera.pan_start_ms);
    try testing.expect(start.deadline.tweens_ms != null);
    view.camera = start.camera;
    options.sample.now_ms = 1_180;
    const middle = try render(arena, &picture, view, options);
    try testing.expect(middle.camera.x != start.camera.x or middle.camera.y != start.camera.y);
    try testing.expectEqual(start.camera.pan_start_ms, middle.camera.pan_start_ms);
    view.camera = middle.camera;
    options.sample.now_ms = 1_260;
    const settled = try render(arena, &picture, view, options);
    const target = world.cameraOver(.full, world.slot(.full, picture.roster.items[3].room, 0).?, 86, 48);
    try testing.expectEqual(target.x, settled.camera.x);
    try testing.expectEqual(target.y, settled.camera.y);
    try testing.expectEqual(@as(?i64, null), settled.camera.pan_start_ms);
    try testing.expectEqual(@as(?i64, null), settled.deadline.tweens_ms);
    for ([_]motion.spec.Level{ .subtle, .off }) |level| {
        var jump_options = options;
        jump_options.sample.level = level;
        const jumped = try render(arena, &picture, .{ .selected = 3, .camera = initial.camera }, jump_options);
        try testing.expectEqual(settled.camera.x, jumped.camera.x);
        try testing.expectEqual(settled.camera.y, jumped.camera.y);
        try testing.expectEqual(@as(?i64, null), jumped.camera.pan_start_ms);
        try testing.expectEqual(@as(?i64, null), jumped.deadline.tweens_ms);
    }
    view.camera = settled.camera;
    view_mod.pan(&view, .right, 86, 24, options.sample);
    const manual = try render(arena, &picture, view, options);
    try testing.expect(!manual.camera.follow);
    try testing.expectEqual(view.camera.x, manual.camera.x);
    try testing.expectEqual(view.camera.y, manual.camera.y);
    try testing.expectEqual(@as(?i64, null), manual.deadline.tweens_ms);
    view.camera = manual.camera;
    view_mod.follow(&view);
    options.sample.now_ms = 1_300;
    const refollow = try render(arena, &picture, view, options);
    try testing.expect(refollow.camera.follow);
    try testing.expectEqual(@as(?i64, 1_300), refollow.camera.pan_start_ms);
    try testing.expect(refollow.deadline.tweens_ms != null);
    view.camera = refollow.camera;
    options.sample.now_ms = 1_460;
    const followed = try render(arena, &picture, view, options);
    try testing.expectEqual(settled.camera.x, followed.camera.x);
    try testing.expectEqual(settled.camera.y, followed.camera.y);
    try testing.expectEqual(@as(?i64, null), followed.camera.pan_start_ms);
    try testing.expectEqual(@as(?i64, null), followed.deadline.tweens_ms);
}

test "crew selecting inside the deadzone holds the camera until follow forces recenter" {
    var picture = fixture();
    picture.roster.items[2].room = .planning_board;
    picture.roster.items[2].from_room = .planning_board;
    for ([_]motion.spec.Level{ .full, .subtle, .off }) |level| {
        var options: view_mod.Options = .{ .cols = 86, .rows = 24, .sample = .{ .level = level, .now_ms = 1_000 } };
        const initial = try paintMeta(&picture, .{ .selected = 1 }, options);
        var view: view_mod.View = .{ .selected = 2, .camera = initial.camera };
        const focus = world.slot(.full, picture.roster.items[2].room, 1).?;
        const target = world.cameraOver(.full, focus, 86, 48);
        try testing.expect(target.x != initial.camera.x);
        try testing.expect(focus.x - initial.camera.x >= 86 / 4 and focus.x - initial.camera.x <= 86 * 3 / 4);
        try testing.expect(focus.y - initial.camera.y >= 48 / 4 and focus.y - initial.camera.y <= 48 * 3 / 4);
        for ([_]i64{ 1_100, 1_260 }) |now| {
            options.sample.now_ms = now;
            const selected = try paintMeta(&picture, view, options);
            try testing.expect(selected.camera.follow);
            try testing.expectEqual(initial.camera.x, selected.camera.x);
            try testing.expectEqual(initial.camera.y, selected.camera.y);
            try testing.expectEqual(@as(?i64, null), selected.camera.pan_start_ms);
            try testing.expectEqual(@as(?i64, null), selected.deadline.tweens_ms);
            view.camera = selected.camera;
        }
        // `f` must center even while already following feet inside the zone.
        view_mod.follow(&view);
        options.sample.now_ms = 1_300;
        const forced = try paintMeta(&picture, view, options);
        try testing.expect(forced.camera.follow);
        if (level == .full) {
            try testing.expectEqual(initial.camera.x, forced.camera.x);
            try testing.expectEqual(initial.camera.y, forced.camera.y);
            try testing.expectEqual(@as(?i64, 1_300), forced.camera.pan_start_ms);
            try testing.expect(forced.deadline.tweens_ms != null);
        } else {
            try testing.expectEqual(target.x, forced.camera.x);
            try testing.expectEqual(target.y, forced.camera.y);
            try testing.expectEqual(@as(?i64, null), forced.camera.pan_start_ms);
            try testing.expectEqual(@as(?i64, null), forced.deadline.tweens_ms);
        }
        view.camera = forced.camera;
        options.sample.now_ms = 1_460;
        const centered = try paintMeta(&picture, view, options);
        try testing.expectEqual(target.x, centered.camera.x);
        try testing.expectEqual(target.y, centered.camera.y);
        try testing.expectEqual(@as(?i64, null), centered.camera.pan_start_ms);
        try testing.expectEqual(@as(?i64, null), centered.deadline.tweens_ms);
    }
}

test "crew destination recenter has at most four whole-column and two-pixel changes while focus moves" {
    try test_tier.requireSlow();
    var picture = fixture();
    picture.roster.items[3].from_room = .library;
    picture.roster.items[3].room = .workshop;
    picture.roster.items[3].moved_ms = 1_000;
    var points: [12]world.Point = undefined;
    const route = world.path(.full, .library, world.slot(.full, .library, 0).?, .workshop, world.slot(.full, .workshop, 0).?, &points);
    var cache: view_mod.FrameCache = .{};
    defer cache.deinit(testing.allocator);
    var options: view_mod.Options = .{ .cols = 86, .rows = 24, .sample = .{ .level = .full, .now_ms = 1_400 } };
    const initial = try view_mod.paint(testing.allocator, &picture, .{}, options, &cache);
    defer initial.deinit(testing.allocator);
    var view: view_mod.View = .{ .selected = 3, .camera = initial.camera };
    const start = try view_mod.paint(testing.allocator, &picture, view, options, &cache);
    defer start.deinit(testing.allocator);
    try testing.expectEqual(initial.camera.x, start.camera.x);
    try testing.expectEqual(initial.camera.y, start.camera.y);
    try testing.expectEqual(@as(?i64, 1_400), start.camera.pan_start_ms);
    const initial_focus = world.pointAlong(route, options.sample.tweenProgress(.crew_walk, 1_000)).at;
    const target = world.cameraOver(.full, world.slot(.full, .workshop, 0).?, 86, 48);
    try testing.expectEqual(target.x, start.camera.target_x);
    try testing.expectEqual(@divFloor(target.y, 2) * 2, start.camera.target_y);
    view.camera = start.camera;
    var changed_frames: usize = 0;
    var moved_focus = false;
    for (1..161) |elapsed| {
        options.sample.now_ms = 1_400 + @as(i64, @intCast(elapsed));
        const focus = world.pointAlong(route, options.sample.tweenProgress(.crew_walk, 1_000)).at;
        moved_focus = moved_focus or focus.x != initial_focus.x or focus.y != initial_focus.y;
        const frame = try view_mod.paint(testing.allocator, &picture, view, options, &cache);
        defer frame.deinit(testing.allocator);
        if (frame.camera.x != view.camera.x or frame.camera.y != view.camera.y) {
            changed_frames += 1;
            try testing.expectEqual(@as(usize, 0), elapsed % 40);
        }
        const step: i64 = @intCast(elapsed / 40);
        const expected_x = start.camera.x + @as(i32, @intCast(@divTrunc((@as(i64, start.camera.target_x) - start.camera.x) * step, 4)));
        const expected_y = start.camera.y + @as(i32, @intCast(@divTrunc((@as(i64, start.camera.target_y) - start.camera.y) * step, 4)));
        try testing.expectEqual(expected_x, frame.camera.x);
        try testing.expectEqual(@divFloor(expected_y, 2) * 2, frame.camera.y);
        try testing.expectEqual(@as(i32, 0), @mod(frame.camera.y, 2));
        try testing.expectEqual(start.camera.pan_from_x, frame.camera.pan_from_x);
        try testing.expectEqual(start.camera.pan_from_y, frame.camera.pan_from_y);
        try testing.expectEqual(start.camera.target_x, frame.camera.target_x);
        try testing.expectEqual(start.camera.target_y, frame.camera.target_y);
        try testing.expectEqual(if (elapsed < 160) start.camera.pan_start_ms else @as(?i64, null), frame.camera.pan_start_ms);
        try testing.expect(frame.camera.follow);
        view.camera = frame.camera;
    }
    try testing.expect(moved_focus);
    try testing.expect(changed_frames > 0 and changed_frames <= 4);
    try testing.expectEqual(start.camera.target_x, view.camera.x);
    try testing.expectEqual(start.camera.target_y, view.camera.y);
}

test "crew whole walks pan at most once for every room pair in full and outpost worlds" {
    try test_tier.requireSlow();
    const sizes = [_]struct { scale: art.Scale, cols: u16, rows: u16, scene_cols: i32, height: i32 }{
        .{ .scale = .full, .cols = 150, .rows = 44, .scene_cols = 117, .height = 88 },
        .{ .scale = .full, .cols = 90, .rows = 28, .scene_cols = 90, .height = 56 },
        .{ .scale = .outpost, .cols = 60, .rows = 20, .scene_cols = 60, .height = 40 },
    };
    var fitting_walks: usize = 0;
    var already_visible_walks: usize = 0;
    var fitting_pans: usize = 0;
    var oversized_walks: usize = 0;
    for (sizes) |size| {
        var cache: view_mod.FrameCache = .{};
        defer cache.deinit(testing.allocator);
        for (std.enums.values(model.Room)) |from| {
            for (std.enums.values(model.Room)) |to| {
                var picture: Picture = .{};
                picture.roster.append(employee(.main, "walker", "whole-walk-camera-boundary", .idle, from, .none, ""));
                var options: view_mod.Options = .{ .cols = size.cols, .rows = size.rows, .sample = .{ .level = .full, .now_ms = 960 } };
                const initial = try view_mod.paint(testing.allocator, &picture, .{}, options, &cache);
                defer initial.deinit(testing.allocator);
                try testing.expect(initial.camera.follow);
                try testing.expectEqual(@as(?i64, null), initial.camera.pan_start_ms);
                try testing.expectEqual(size.scene_cols, initial.camera.view_w);
                try testing.expectEqual(size.height, initial.camera.view_h);
                var view: view_mod.View = .{ .camera = initial.camera };
                const origin = world.slot(size.scale, from, 0).?;
                const destination = world.slot(size.scale, to, 0).?;
                var points: [12]world.Point = undefined;
                const route = world.path(size.scale, from, origin, to, destination, &points);
                const fit = if (from != to) wholeWalkFitCamera(size.scale, route, .{ .x = initial.camera.x, .y = initial.camera.y }, size.scene_cols, size.height) else null;
                var destination_camera = world.cameraOver(size.scale, destination, size.scene_cols, size.height);
                destination_camera.y = @divFloor(destination_camera.y, 2) * 2;
                if (from != to) {
                    if (fit) |target| {
                        fitting_walks += 1;
                        if (target.x == initial.camera.x and target.y == initial.camera.y) already_visible_walks += 1 else fitting_pans += 1;
                    } else oversized_walks += 1;
                }
                picture.roster.items[0].from_room = from;
                picture.roster.items[0].room = to;
                picture.roster.items[0].moved_ms = 1_000;
                var pan_count: usize = 0;
                var pan_start: ?i64 = null;
                var pan_from: world.Point = undefined;
                var pan_target: world.Point = undefined;
                // Adopt every Paint.camera through the 1600 ms walk and a
                // further 400 ms, including post-arrival deadzone processing.
                for (0..51) |step| {
                    options.sample.now_ms = 1_000 + @as(i64, @intCast(step)) * 40;
                    const focus = if (from == to) destination else world.pointAlong(route, options.sample.tweenProgress(.crew_walk, 1_000)).at;
                    const relative_x = focus.x - view.camera.x;
                    const relative_y = focus.y - view.camera.y;
                    const inside = relative_x >= @divFloor(size.scene_cols, 4) and relative_x <= @divFloor(size.scene_cols * 3, 4) and
                        relative_y >= @divFloor(size.height, 4) and relative_y <= @divFloor(size.height * 3, 4);
                    const frame = try view_mod.paint(testing.allocator, &picture, view, options, &cache);
                    defer frame.deinit(testing.allocator);
                    try testing.expect(frame.camera.follow);
                    if (from == to) {
                        try testing.expectEqual(initial.camera.x, frame.camera.x);
                        try testing.expectEqual(initial.camera.y, frame.camera.y);
                        try testing.expectEqual(@as(?i64, null), frame.camera.pan_start_ms);
                    } else if (fit) |target| {
                        try testing.expectEqual(target.x, frame.camera.target_x);
                        try testing.expectEqual(target.y, frame.camera.target_y);
                        if (step == 0) {
                            const moves = target.x != initial.camera.x or target.y != initial.camera.y;
                            try testing.expectEqual(if (moves) @as(?i64, 1_000) else null, frame.camera.pan_start_ms);
                        }
                    } else if (pan_count == 0) {
                        const moves = destination_camera.x != view.camera.x or destination_camera.y != view.camera.y;
                        try testing.expectEqual(if (!inside and moves) @as(?i64, options.sample.now_ms) else null, frame.camera.pan_start_ms);
                    }
                    if (frame.camera.pan_start_ms) |start| {
                        if (view.camera.pan_start_ms != start) {
                            pan_count += 1;
                            try testing.expect(pan_count <= 1);
                            pan_start = start;
                            pan_from = .{ .x = view.camera.x, .y = view.camera.y };
                            pan_target = .{ .x = frame.camera.target_x, .y = frame.camera.target_y };
                            const expected = fit orelse destination_camera;
                            try testing.expectEqual(expected.x, pan_target.x);
                            try testing.expectEqual(expected.y, pan_target.y);
                        }
                    }
                    if (pan_start) |start| {
                        try testing.expectEqual(pan_target.x, frame.camera.target_x);
                        try testing.expectEqual(pan_target.y, frame.camera.target_y);
                        const pan_step = std.math.clamp(@divFloor(options.sample.now_ms - start, 40), 0, 4);
                        const expected_x = pan_from.x + @as(i32, @intCast(@divTrunc((@as(i64, pan_target.x) - pan_from.x) * pan_step, 4)));
                        const expected_y = pan_from.y + @as(i32, @intCast(@divTrunc((@as(i64, pan_target.y) - pan_from.y) * pan_step, 4)));
                        try testing.expectEqual(expected_x, frame.camera.x);
                        try testing.expectEqual(@divFloor(expected_y, 2) * 2, frame.camera.y);
                        try testing.expectEqual(if (options.sample.now_ms - start < 160) @as(?i64, start) else null, frame.camera.pan_start_ms);
                    } else {
                        try testing.expectEqual(initial.camera.x, frame.camera.x);
                        try testing.expectEqual(initial.camera.y, frame.camera.y);
                    }
                    view.camera = frame.camera;
                }
                try testing.expect(pan_count <= 1);
                if (fit) |target| {
                    const moves = target.x != initial.camera.x or target.y != initial.camera.y;
                    try testing.expectEqual(@as(usize, if (moves) 1 else 0), pan_count);
                    try testing.expectEqual(target.x, view.camera.x);
                    try testing.expectEqual(target.y, view.camera.y);
                }
                try testing.expectEqual(@as(?i64, null), view.camera.pan_start_ms);
            }
        }
    }
    try testing.expect(fitting_walks > 0);
    try testing.expect(already_visible_walks > 0);
    try testing.expect(fitting_pans > 0);
    try testing.expect(oversized_walks > 0);
}

test "crew actual overlay foregrounds stay untinted while scene and cloth pixels change at night" {
    try test_tier.requireSlow();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picture: Picture = .{};
    picture.roster.append(employee(.main, "main", "main", .idle, .library, .none, "main detail proof"));
    var alpha = employee(.subagent_named, "agent:alpha", "侦察员 alpha", .thinking, .library, .none, "alpha detail proof");
    alpha.color_slot = 2;
    picture.roster.append(alpha);
    const labels = [_][]const u8{ "main Lv 1  ○ idle", "侦察员 alpha Mercenary  ● thinking" };
    const page_hint = try std.fmt.allocPrint(arena, "Tab/1-{d}", .{std.enums.values(view_mod.Page).len});
    const day = try localFor(.clear);
    var night = day;
    night.minutes = 23 * 60;
    for ([_]bool{ false, true }) |theme_light| {
        const options: view_mod.Options = .{
            .cols = 150,
            .rows = 44,
            .local = day,
            .sample = .{ .level = .off, .color = .truecolor },
            .theme = .{ .light = theme_light, .background = if (theme_light) .{ .r = 236, .g = 236, .b = 228 } else .{ .r = 16, .g = 24, .b = 32 } },
            .workspace_name = "crew-palette",
        };
        var night_options = options;
        night_options.local = night;
        const day_palette = pixel.palette(options.theme, ambience.light(day, theme_light).tint);
        const night_palette = pixel.palette(options.theme, ambience.light(night, theme_light).tint);
        const scene_cols: u16 = 117;
        const scene_last_row = options.rows - 6;
        for ([_]u8{ 0, 1 }) |selected| {
            const daytime = try render(arena, &picture, .{ .selected = selected }, options);
            const nighttime = try render(arena, &picture, .{ .selected = selected }, night_options);
            var day_decoder = try Decoder.init(testing.allocator, options.cols, options.rows);
            defer day_decoder.deinit();
            var night_decoder = try Decoder.init(testing.allocator, options.cols, options.rows);
            defer night_decoder.deinit();
            try day_decoder.apply(daytime.bytes);
            try night_decoder.apply(nighttime.bytes);
            try day_decoder.expectWideCells();
            try night_decoder.expectWideCells();
            // Search the actual HUD/footer rows, not duplicate wording in
            // nameplates, help text or the selected employee's details.
            const targets = [_]struct { text: []const u8, slot: pixel.Slot, row: u16 }{
                .{ .text = "crew-palette", .slot = .ui_text, .row = 1 },
                .{ .text = "Lv 1", .slot = .ui_accent, .row = 1 },
                .{ .text = "Enter", .slot = .ui_text_dim, .row = options.rows },
                .{ .text = page_hint, .slot = .ui_text_dim, .row = options.rows },
                .{ .text = "w/a/s/d", .slot = .ui_text_dim, .row = options.rows },
                .{ .text = "f follow", .slot = .ui_text_dim, .row = options.rows },
                .{ .text = "? help", .slot = .ui_text_dim, .row = options.rows },
                .{ .text = "q close", .slot = .ui_text_dim, .row = options.rows },
            };
            for (targets) |target| {
                const day_position = findText(daytime.screen, target.text, target.row, target.row, options.cols) orelse return error.MissingDayOverlay;
                const night_position = findText(nighttime.screen, target.text, target.row, target.row, options.cols) orelse return error.MissingNightOverlay;
                try testing.expectEqualDeep(day_position, night_position);
                const color = terminalColor(day_palette.text_slots[@intFromEnum(target.slot)].rgb);
                try expectTextForeground(day_decoder.grid, day_position, target.text, color);
                try expectTextForeground(night_decoder.grid, night_position, target.text, color);
            }
            for (picture.roster.slice(), 0..) |member, index| {
                const prefix = try fitted(arena, labels[index], 28);
                const day_position = findText(daytime.screen, prefix, 3, scene_last_row, scene_cols) orelse return error.MissingDayNameplate;
                const night_position = findText(nighttime.screen, prefix, 3, scene_last_row, scene_cols) orelse return error.MissingNightNameplate;
                try testing.expectEqualDeep(day_position, night_position);
                const class: art.Class = if (member.kind == .main) .knight else .mercenary;
                const slot: pixel.Slot = if (index == selected) .ui_select else art.clothRemap(class, member.color_slot)[0].to;
                const color = terminalColor(day_palette.text_slots[@intFromEnum(slot)].rgb);
                try expectTextForeground(day_decoder.grid, day_position, prefix, color);
                try expectTextForeground(night_decoder.grid, night_position, prefix, color);
            }
            // Assert emitted pixels, not just palette values or changed frame
            // bytes: ground and both employees' cloth retain the night tint.
            for ([_]pixel.Slot{ .grass, .knight_cloth, .cloth_s2 }) |slot| {
                try expectScenePixelTint(day_decoder.grid, night_decoder.grid, scene_cols, scene_last_row, terminalColor(day_palette.slots[@intFromEnum(slot)].rgb), terminalColor(night_palette.slots[@intFromEnum(slot)].rgb));
            }
        }
    }
}

test "crew FrameCache deltas replay to the same cells as a clear frame" {
    var picture = fixture();
    var cache: view_mod.FrameCache = .{};
    defer cache.deinit(testing.allocator);
    var decoder = try Decoder.init(testing.allocator, 150, 44);
    defer decoder.deinit();
    var options: view_mod.Options = .{ .cols = 150, .rows = 44, .clear = true, .sample = .{ .level = .off, .color = .truecolor } };
    const first = try view_mod.paint(testing.allocator, &picture, .{}, options, &cache);
    defer first.deinit(testing.allocator);
    try decoder.apply(first.bytes);
    options.clear = false;
    const same = try view_mod.paint(testing.allocator, &picture, .{}, options, &cache);
    defer same.deinit(testing.allocator);
    try testing.expectEqualStrings("\x1b[?25l", same.bytes);
    picture.standing.xp += 10;
    picture.roster.items[0].activity = .init("finish parser fix");
    const changed = try view_mod.paint(testing.allocator, &picture, .{}, options, &cache);
    defer changed.deinit(testing.allocator);
    try testing.expect(changed.bytes.len > same.bytes.len);
    try testing.expect(changed.bytes.len < first.bytes.len);
    try decoder.apply(changed.bytes);
    var fresh_cache: view_mod.FrameCache = .{};
    defer fresh_cache.deinit(testing.allocator);
    options.clear = true;
    const fresh = try view_mod.paint(testing.allocator, &picture, .{}, options, &fresh_cache);
    defer fresh.deinit(testing.allocator);
    var expected = try Decoder.init(testing.allocator, 150, 44);
    defer expected.deinit();
    try expected.apply(fresh.bytes);
    for (1..45) |row| for (1..151) |col| {
        const actual = decoder.grid.cellAt(@intCast(row), @intCast(col)).?;
        const wanted = expected.grid.cellAt(@intCast(row), @intCast(col)).?;
        try testing.expectEqual(wanted.width, actual.width);
        try expectSameAppearance(wanted, actual);
    };
}

const quadrant_masks = [_]struct { cp: u21, mask: u4 }{
    .{ .cp = ' ', .mask = 0 },
    .{ .cp = '▘', .mask = 1 },
    .{ .cp = '▝', .mask = 2 },
    .{ .cp = '▀', .mask = 3 },
    .{ .cp = '▖', .mask = 4 },
    .{ .cp = '▌', .mask = 5 },
    .{ .cp = '▞', .mask = 6 },
    .{ .cp = '▛', .mask = 7 },
    .{ .cp = '▗', .mask = 8 },
    .{ .cp = '▚', .mask = 9 },
    .{ .cp = '▐', .mask = 10 },
    .{ .cp = '▜', .mask = 11 },
    .{ .cp = '▄', .mask = 12 },
    .{ .cp = '▙', .mask = 13 },
    .{ .cp = '▟', .mask = 14 },
    .{ .cp = '█', .mask = 15 },
};

/// Pixel cells may be emitted as their complement glyph with swapped colors;
/// compare what each of the four sub-pixels shows, and text cells exactly.
fn expectSameAppearance(wanted: terminal.Cell, actual: terminal.Cell) !void {
    const quarters = struct {
        fn of(cell: terminal.Cell) ?[4]terminal.Color {
            for (quadrant_masks) |entry| {
                if (entry.cp != cell.codepoint) continue;
                var out: [4]terminal.Color = undefined;
                for (&out, 0..) |*q, bit| q.* = if (entry.mask & (@as(u4, 1) << @intCast(bit)) != 0) cell.style.fg else cell.style.bg;
                return out;
            }
            return null;
        }
    };
    if (quarters.of(wanted)) |w| {
        const a = quarters.of(actual) orelse return error.TestExpectedPixelCell;
        for (w, a) |x, y| try testing.expect(x.eql(y));
        return;
    }
    try testing.expectEqual(wanted.codepoint, actual.codepoint);
    try testing.expect(wanted.style.eql(actual.style));
}

test "crew narrow Party dialog keeps the selected employee activity visible" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const picture = fixture();
    for ([_]u16{ 0, std.math.maxInt(u16) }) |scroll| {
        const result = try render(arena_state.allocator(), &picture, .{ .page = .party, .selected = 3, .scroll = scroll }, .{ .cols = 60, .rows = 20 });
        try testing.expect(!result.screen.contains("Architect"));
        for ([_][]const u8{ "reviewer", "Mercenary", "Archive", "read src/lexer.zig" }) |text| try testing.expect(result.screen.contains(text));
    }
}

test "crew following camera snaps on viewport and world-scale resize during a pan" {
    const picture = fixture();
    const sizes = [_]struct { scale: art.Scale, cols: u16, rows: u16, scene_cols: u16 }{
        .{ .scale = .full, .cols = 90, .rows = 26, .scene_cols = 90 },
        .{ .scale = .full, .cols = 150, .rows = 44, .scene_cols = 117 },
        .{ .scale = .outpost, .cols = 85, .rows = 23, .scene_cols = 85 },
    };
    for (sizes) |size| {
        var cache: view_mod.FrameCache = .{};
        defer cache.deinit(testing.allocator);
        var options: view_mod.Options = .{ .cols = 86, .rows = 24, .clear = true, .sample = .{ .level = .full, .color = .truecolor, .now_ms = 1_000 } };
        const initial = try view_mod.paint(testing.allocator, &picture, .{}, options, &cache);
        defer initial.deinit(testing.allocator);
        options.sample.now_ms = 1_005;
        const active = try view_mod.paint(testing.allocator, &picture, .{ .selected = 3, .camera = initial.camera }, options, &cache);
        defer active.deinit(testing.allocator);
        try testing.expectEqual(@as(?i64, 1_005), active.camera.pan_start_ms);
        options.cols = size.cols;
        options.rows = size.rows;
        options.sample.now_ms = 1_010;
        const resized = try view_mod.paint(testing.allocator, &picture, .{ .selected = 3, .camera = active.camera }, options, &cache);
        defer resized.deinit(testing.allocator);
        var decoder = try Decoder.init(testing.allocator, size.cols, size.rows);
        defer decoder.deinit();
        try decoder.apply(resized.bytes);
        const height = @as(i32, size.rows) * 2;
        var expected = world.cameraOver(size.scale, world.slot(size.scale, picture.roster.items[3].room, 0).?, size.scene_cols, height);
        if (world.size(size.scale).h > height) expected.y = @divFloor(expected.y, 2) * 2;
        try testing.expect(resized.camera.follow);
        try testing.expectEqual(expected.x, resized.camera.x);
        try testing.expectEqual(expected.y, resized.camera.y);
        try testing.expectEqual(@as(?i64, null), resized.camera.pan_start_ms);
        try testing.expectEqual(@as(?i64, null), resized.deadline.tweens_ms);
        const clamped = world.clampCameraOver(size.scale, .{ .x = resized.camera.x, .y = resized.camera.y }, size.scene_cols, height);
        try testing.expectEqual(clamped.x, resized.camera.x);
        try testing.expectEqual(clamped.y, resized.camera.y);
    }
}

test "crew opaque dialogs erase underlying scene nameplates in blank regions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var picture: Picture = .{};
    picture.roster.append(employee(.subagent_named, "selected", "Selected", .thinking, .library, .none, ""));
    picture.roster.append(employee(.subagent_named, "ghost", "GhostNameplate", .thinking, .workshop, .none, ""));
    const cases = [_]view_mod.View{
        .{ .camera = .{ .follow = false, .x = 100, .y = 24 } },
        .{ .page = .quests, .camera = .{ .follow = false, .x = 100, .y = 32 } },
        .{ .page = .hall, .camera = .{ .follow = false, .x = 100, .y = 32 } },
        .{ .help = true, .camera = .{ .follow = false, .x = 100, .y = 32 } },
    };
    for (cases) |view| {
        const result = try render(arena_state.allocator(), &picture, view, .{ .cols = 86, .rows = 24, .sample = .{ .level = .off } });
        try testing.expect(!result.screen.contains("GhostNameplate"));
    }
}

test "crew text detail exposes selected facts and wraps the entire activity" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picture = fixture();
    const reviewer = picture.roster.indexOfKey("agent:reviewer").?;
    picture.roster.items[reviewer].activity = .init("trace parser boundary cases and inspect collected diagnostics before final-tail-marker");
    for ([_]bool{ false, true }) |plain| {
        const options: view_mod.Options = .{ .cols = 40, .rows = 20, .plain = plain, .sample = .{ .color = if (plain) .truecolor else .none } };
        const compact = try render(arena, &picture, .{ .selected = reviewer }, options);
        const detail = try render(arena, &picture, .{ .selected = reviewer, .detail = true }, options);
        try expectTextOnly(detail.bytes);
        try testing.expect(!std.mem.eql(u8, compact.bytes, detail.bytes));
        for ([_][]const u8{ "reviewer", "Mercenary", "tool", "Archive", "trace", "parser", "boundary", "cases", "inspect", "collected", "diagnostics", "before", "final-tail-marker" }) |text| try testing.expect(detail.screen.contains(text));
        var activity_rows: usize = 0;
        for (detail.screen.lines) |line| {
            if (std.mem.find(u8, line, "trace") != null or std.mem.find(u8, line, "diagnostics") != null or std.mem.find(u8, line, "final-tail-marker") != null) activity_rows += 1;
        }
        try testing.expect(activity_rows >= 2);
    }
}

fn workingReviewer() Picture {
    var picture = fixture();
    picture.now_wall_ms = 200_000;
    const reviewer = &picture.roster.items[picture.roster.indexOfKey("agent:reviewer").?];
    reviewer.task = .init("Check token refresh paths");
    reviewer.latest = .init("Found two stale caches in auth.zig");
    reviewer.started_ms = 92_000;
    reviewer.steps = 7;
    reviewer.failed_steps = 1;
    reviewer.tokens = 12_400;
    return picture;
}

test "crew 60x20 outpost stats keep state and elapsed first under priority truncation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picture = workingReviewer();
    const reviewer = picture.roster.indexOfKey("agent:reviewer").?;
    for ([_]bool{ false, true }) |text_mode| {
        const options: view_mod.Options = .{ .cols = 60, .rows = 20, .plain = text_mode, .sample = .{ .level = .off } };
        const result = try render(arena, &picture, .{ .selected = reviewer }, options);
        try testing.expect(result.screen.contains("reviewer"));
        try testing.expect(result.screen.contains("tool"));
        if (!text_mode) {
            try testing.expect(result.screen.contains("1m48s"));
            try testing.expect(result.screen.contains("read src/lexer.zig"));
        }
        for (result.screen.lines) |line| try testing.expectEqual(@as(usize, 60), display_width.visibleWidth(line));
    }
    // A narrow card drops the facility, then tokens, then steps, before elapsed.
    const narrow = try render(arena, &picture, .{ .selected = reviewer }, .{ .cols = 40, .rows = 10, .sample = .{ .level = .off } });
    try testing.expect(narrow.screen.contains("● tool  1m48s"));
    const party = try render(arena, &picture, .{ .page = .party, .selected = reviewer, .detail = true }, .{ .cols = 60, .rows = 20, .sample = .{ .level = .off } });
    for ([_][]const u8{ "Check token refresh paths", "Found two stale caches", "1m48s" }) |text| try testing.expect(party.screen.contains(text));
}

test "crew next active cycles working employees and wraps" {
    var picture = fixture();
    // Fixture: main, planner, reviewer, one-off run.
    try testing.expectEqual(@as(u8, 1), view_mod.nextActive(&picture, 0));
    try testing.expectEqual(@as(u8, 2), view_mod.nextActive(&picture, 1));
    try testing.expectEqual(@as(u8, 3), view_mod.nextActive(&picture, 2));
    try testing.expectEqual(@as(u8, 0), view_mod.nextActive(&picture, 3));
    for (picture.roster.items[0..picture.roster.len]) |*member| member.state = .idle;
    try testing.expectEqual(@as(u8, 2), view_mod.nextActive(&picture, 2));
    const empty: Picture = .{};
    try testing.expectEqual(@as(u8, 0), view_mod.nextActive(&empty, 0));
}

/// Counts screen cells whose decoded foreground or background is the main
/// agent's distinctive Knight cloth color within the scene area.
fn knightCells(decoder: *const Decoder, cloth: terminal.Color, scene_cols: u16, last_row: u16) usize {
    var count: usize = 0;
    for (3..@as(usize, last_row) + 1) |row| for (1..@as(usize, scene_cols) + 1) |col| {
        const cell = decoder.grid.cellAt(@intCast(row), @intCast(col)).?;
        if (!isPixelGlyph(cell.codepoint) and cell.codepoint != ' ') continue;
        if (cell.style.fg.eql(cloth) or cell.style.bg.eql(cloth)) count += 1;
    };
    return count;
}

test "crew main agent is visible in every state at its facility and arrives after walks" {
    try test_tier.requireSlow();
    const layouts = [_]struct { cols: u16, rows: u16, scene_cols: u16 }{ .{ .cols = 150, .rows = 44, .scene_cols = 117 }, .{ .cols = 60, .rows = 20, .scene_cols = 60 } };
    const pal = pixel.palette(.{ .light = false, .background = null }, .{});
    const cloth = terminalColor(pal.slots[@intFromEnum(pixel.Slot.knight_cloth)].rgb);
    const states = [_]struct { state: model.State, tool: model.ToolFamily }{
        .{ .state = .idle, .tool = .none },   .{ .state = .thinking, .tool = .none }, .{ .state = .tool, .tool = .read },
        .{ .state = .tool, .tool = .edit },   .{ .state = .tool, .tool = .command },  .{ .state = .awaiting, .tool = .none },
        .{ .state = .failed, .tool = .none }, .{ .state = .done, .tool = .none },
    };
    for (layouts) |layout| {
        for (states) |case| {
            const room = @import("../core/crew/roster.zig").roomFor(.main, case.state, case.tool);
            for ([_]model.Room{ .bullpen, room }) |from| {
                var picture: Picture = .{};
                var main = employee(.main, "main", "main", case.state, room, case.tool, "");
                main.from_room = from;
                main.moved_ms = if (from == room) 0 else 1_000;
                picture.roster.append(main);
                var cache: view_mod.FrameCache = .{};
                defer cache.deinit(testing.allocator);
                var decoder = try Decoder.init(testing.allocator, layout.cols, layout.rows);
                defer decoder.deinit();
                var options: view_mod.Options = .{ .cols = layout.cols, .rows = layout.rows, .clear = true, .sample = .{ .level = .full, .color = .truecolor, .now_ms = 1_000 } };
                var view: view_mod.View = .{};
                // Walk the whole tween and settle; the camera follows.
                for (0..48) |step| {
                    options.sample.now_ms = 1_000 + @as(i64, @intCast(step)) * 40;
                    const frame = try view_mod.paint(testing.allocator, &picture, view, options, &cache);
                    defer frame.deinit(testing.allocator);
                    try decoder.apply(frame.bytes);
                    view.camera = frame.camera;
                    options.clear = false;
                }
                const destination = world.slot(if (layout.cols >= 86) .full else .outpost, room, 0).?;
                const relative_x = destination.x - view.camera.x;
                const relative_y = destination.y - view.camera.y;
                // Feet are inside the visible scene above the selected dialog.
                try testing.expect(relative_x >= 0 and relative_x < layout.scene_cols);
                try testing.expect(relative_y > 0 and relative_y < (@as(i32, layout.rows) - 6) * 2);
                // The settled sprite shows a substantial patch of Knight cloth.
                const cells = knightCells(&decoder, cloth, layout.scene_cols, layout.rows - 7);
                // An outpost sprite is only 4 by 3 cells; a full sprite is 8 by 6.
                if (cells < @as(usize, if (layout.cols >= 86) 3 else 2)) {
                    std.debug.print("main {s}/{s} from {s} at {d}x{d}: {d} cloth cells\n", .{ @tagName(case.state), @tagName(case.tool), @tagName(from), layout.cols, layout.rows, cells });
                    return error.TestMainAgentHidden;
                }
            }
        }
    }
}

test "crew subtle celebration keeps a visible gold ribbon around its message" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var picture = fixture();
    picture.standing.celebrated_ms = 1_000;
    const options: view_mod.Options = .{ .cols = 86, .rows = 24, .sample = .{ .level = .subtle, .color = .truecolor, .now_ms = 1_080 } };
    const result = try render(arena_state.allocator(), &picture, .{}, options);
    const message = "First Green unlocked";
    try testing.expect(result.screen.contains(message));
    var decoder = try Decoder.init(testing.allocator, options.cols, options.rows);
    defer decoder.deinit();
    try decoder.apply(result.bytes);
    const pal = pixel.palette(options.theme, ambience.light(options.local, options.theme.light).tint);
    const gold = terminalColor(pal.text_slots[@intFromEnum(pixel.Slot.gold)].rgb);
    const message_col = findText(result.screen, message, 1, 1, options.cols).?.col;
    var gold_margin_cells: usize = 0;
    for (1..@as(usize, options.cols) + 1) |col| {
        if (col >= message_col and col < @as(usize, message_col) + message.len) continue;
        const cell = decoder.grid.cellAt(1, @intCast(col)).?;
        if (cell.codepoint == ' ' and cell.style.bg.eql(gold)) gold_margin_cells += 1;
    }
    try testing.expect(gold_margin_cells >= 2);
}
test "crew later XP celebration does not replay an earlier achievement plaque" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var picture = fixture();
    picture.standing.awards[0] = .{ .kind = .turn_completed, .xp = 10, .label = .init("later ordinary XP"), .at_ms = 200 };
    picture.standing.celebrated_ms = 1_000;
    for ([_]motion.spec.Level{ .full, .subtle }) |level| {
        const result = try render(arena_state.allocator(), &picture, .{}, .{ .cols = 86, .rows = 24, .sample = .{ .level = level, .now_ms = 1_080 } });
        try testing.expect(result.screen.contains("Lv 6"));
        try testing.expect(!result.screen.contains("First Green unlocked"));
        try testing.expect(result.deadline.tweens_ms != null);
    }
}

test "crew done pose schedules one transient per done transition rather than looping" {
    for ([_]motion.spec.Level{ .full, .subtle }) |level| {
        var picture: Picture = .{};
        picture.roster.append(employee(.main, "main", "main", .done, .library, .none, ""));
        var cache: view_mod.FrameCache = .{};
        defer cache.deinit(testing.allocator);
        var options: view_mod.Options = .{ .cols = 86, .rows = 24, .clear = true, .sample = .{ .level = level, .now_ms = 1_000 } };
        const first = try view_mod.paint(testing.allocator, &picture, .{}, options, &cache);
        defer first.deinit(testing.allocator);
        try testing.expect(first.deadline.tweens_ms != null);
        options.clear = false;
        for ([_]i64{ 2_000, 10_600 }) |now| {
            options.sample.now_ms = now;
            const settled = try view_mod.paint(testing.allocator, &picture, .{}, options, &cache);
            defer settled.deinit(testing.allocator);
            try testing.expectEqual(@as(?i64, null), settled.deadline.tweens_ms);
        }
        picture.roster.items[0].state = .idle;
        options.sample.now_ms = 10_700;
        const idle = try view_mod.paint(testing.allocator, &picture, .{}, options, &cache);
        defer idle.deinit(testing.allocator);
        picture.roster.items[0].state = .done;
        options.sample.now_ms = 10_800;
        const next_done = try view_mod.paint(testing.allocator, &picture, .{}, options, &cache);
        defer next_done.deinit(testing.allocator);
        try testing.expect(next_done.deadline.tweens_ms != null);
    }
}

fn expectFrameBudget(picture: *const Picture, weather: ambience.Weather, walking: bool, max_bytes: usize, steps: usize) !void {
    var cache: view_mod.FrameCache = .{};
    defer cache.deinit(testing.allocator);
    const view: view_mod.View = .{ .camera = .{ .follow = false, .x = 40, .y = 24 } };
    var options: view_mod.Options = .{ .cols = 150, .rows = 44, .clear = true, .local = try localFor(weather), .sample = .{ .level = .full, .color = .truecolor, .now_ms = 1_000 } };
    var decoder = try Decoder.init(testing.allocator, 150, 44);
    defer decoder.deinit();
    const first = try view_mod.paint(testing.allocator, picture, view, options, &cache);
    defer first.deinit(testing.allocator);
    try decoder.apply(first.bytes);
    options.clear = false;
    const identical = try view_mod.paint(testing.allocator, picture, view, options, &cache);
    defer identical.deinit(testing.allocator);
    try testing.expectEqualStrings("\x1b[?25l", identical.bytes);
    var changed_frames: usize = 0;
    var max_frame_bytes: usize = 0;
    for (1..steps + 1) |step| {
        options.sample.now_ms = 1_000 + @as(i64, @intCast(step)) * (if (walking) @as(i64, 100) else 120);
        const frame = try view_mod.paint(testing.allocator, picture, view, options, &cache);
        defer frame.deinit(testing.allocator);
        max_frame_bytes = @max(max_frame_bytes, frame.bytes.len);
        if (frame.bytes.len > "\x1b[?25l".len) changed_frames += 1;
        if (frame.bytes.len > max_bytes) std.debug.print("crew {s} walking={any} at {d}: {d} bytes, budget {d}\n", .{ @tagName(weather), walking, options.sample.now_ms, frame.bytes.len, max_bytes });
        try testing.expect(frame.bytes.len <= max_bytes);
        try decoder.apply(frame.bytes);
    }
    try testing.expect(changed_frames > 0);
    std.debug.print("crew budget {s} walking={any}: max={d} bytes\n", .{ @tagName(weather), walking, max_frame_bytes });
}

/// The 150x44 delta-budget scenes: everyone idle, or the main agent walking.
fn budgetPicture(walking: bool) Picture {
    var picture = fixture();
    if (walking) {
        picture.roster.items[0].from_room = .library;
        picture.roster.items[0].room = .workshop;
        picture.roster.items[0].moved_ms = 1_000;
    } else {
        for (picture.roster.items[0..picture.roster.len]) |*member| if (member.state != .off) {
            member.state = .idle;
        };
    }
    return picture;
}
// Budgets are the maximum frame bytes the half-block renderer produced for the
// identical scenes (commit 586dfb0); the quadrant renderer must not exceed them.
const frame_budgets = [_]struct { weather: ambience.Weather, walking: bool, max_bytes: usize }{
    .{ .weather = .clear, .walking = false, .max_bytes = 1614 },
    .{ .weather = .rain, .walking = false, .max_bytes = 7269 },
    .{ .weather = .clear, .walking = true, .max_bytes = 2861 },
};

test "crew idle representative delta stays within its half-block budget" {
    const picture = budgetPicture(false);
    try expectFrameBudget(&picture, frame_budgets[0].weather, false, frame_budgets[0].max_bytes, 2);
}

test "crew rain representative delta stays within its half-block budget" {
    const picture = budgetPicture(false);
    try expectFrameBudget(&picture, frame_budgets[1].weather, false, frame_budgets[1].max_bytes, 2);
}

test "crew walking representative delta stays within its half-block budget" {
    const picture = budgetPicture(true);
    try expectFrameBudget(&picture, frame_budgets[2].weather, true, frame_budgets[2].max_bytes, 2);
}

test "crew ambient rain and walking deltas stay within their half-block baselines at 150x44 truecolor" {
    try test_tier.requireSlow();
    for (frame_budgets) |case| {
        const picture = budgetPicture(case.walking);
        try expectFrameBudget(&picture, case.weather, case.walking, case.max_bytes, 16);
    }
}

// Walks the main agent from library to workshop at full motion, painting the
// clear frame and then two later samples (300 and 600 ms) as deltas through
// one decoder. The second is incremental, and by 600 ms the focus has visibly
// moved along the route while still inside the deadzone. Each sample must hold
// the camera and fit 12 KB.
test "crew following walk representative frames hold the camera and fit twelve KB deltas" {
    var picture = fixture();
    picture.roster.items[0].from_room = .library;
    picture.roster.items[0].room = .workshop;
    picture.roster.items[0].moved_ms = 1_000;
    var points: [12]world.Point = undefined;
    const route = world.path(.full, .library, world.slot(.full, .library, 0).?, .workshop, world.slot(.full, .workshop, 0).?, &points);
    var cache: view_mod.FrameCache = .{};
    defer cache.deinit(testing.allocator);
    var options: view_mod.Options = .{ .cols = 150, .rows = 44, .clear = true, .local = try localFor(.clear), .sample = .{ .level = .full, .color = .truecolor, .now_ms = 1_000 } };
    var decoder = try Decoder.init(testing.allocator, 150, 44);
    defer decoder.deinit();
    const first = try view_mod.paint(testing.allocator, &picture, .{}, options, &cache);
    defer first.deinit(testing.allocator);
    try decoder.apply(first.bytes);
    try testing.expect(first.camera.follow);
    try testing.expectEqual(@as(?i64, null), first.camera.pan_start_ms);
    var view: view_mod.View = .{ .camera = first.camera };
    options.clear = false;
    const initial_focus = world.pointAlong(route, 0).at;
    var moved_focus = false;
    var changed_frames: usize = 0;
    // The later route leaves the zone; this segment isolates walking without
    // a recenter, rather than disabling follow to obtain a small delta.
    for ([_]u8{ 3, 6 }) |step| {
        options.sample.now_ms = 1_000 + @as(i64, step) * 100;
        const focus = world.pointAlong(route, options.sample.tweenProgress(.crew_walk, 1_000)).at;
        const relative_x = focus.x - first.camera.x;
        const relative_y = focus.y - first.camera.y;
        try testing.expect(relative_x >= @divFloor(first.camera.view_w, 4) and relative_x <= @divFloor(first.camera.view_w * 3, 4));
        try testing.expect(relative_y >= @divFloor(first.camera.view_h, 4) and relative_y <= @divFloor(first.camera.view_h * 3, 4));
        moved_focus = moved_focus or focus.x != initial_focus.x or focus.y != initial_focus.y;
        const frame = try view_mod.paint(testing.allocator, &picture, view, options, &cache);
        defer frame.deinit(testing.allocator);
        try testing.expect(frame.camera.follow);
        try testing.expectEqual(first.camera.x, frame.camera.x);
        try testing.expectEqual(first.camera.y, frame.camera.y);
        try testing.expectEqual(first.camera.target_x, frame.camera.target_x);
        try testing.expectEqual(first.camera.target_y, frame.camera.target_y);
        try testing.expectEqual(@as(?i64, null), frame.camera.pan_start_ms);
        try testing.expect(frame.deadline.tweens_ms != null);
        if (frame.bytes.len > "\x1b[?25l".len) changed_frames += 1;
        if (frame.bytes.len > 12 * 1024) std.debug.print("crew following walk at {d}: {d} bytes, budget {d}\n", .{ options.sample.now_ms, frame.bytes.len, 12 * 1024 });
        try testing.expect(frame.bytes.len <= 12 * 1024);
        try decoder.apply(frame.bytes);
        view.camera = frame.camera;
    }
    try testing.expect(moved_focus);
    try testing.expect(changed_frames > 0);
}

test "crew retired children remain in Party details but not Fortress in any color mode" {
    try test_tier.requireSlow();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const modes = text_modes;
    for ([_]model.State{ .done, .failed, .idle, .off }) |state| {
        var picture: Picture = .{};
        picture.roster.append(employee(.main, "main", "MapAnchor", .idle, .library, .none, "root metadata"));
        picture.roster.append(employee(.subagent_named, "agent:retired", "RetiredChild", state, .workshop, .none, "retained child history"));
        for (modes) |mode| {
            const options: view_mod.Options = .{ .cols = 86, .rows = 24, .plain = mode.plain, .sample = .{ .level = .off, .color = mode.color } };
            const fortress = try render(arena, &picture, .{ .selected = 1, .detail = true }, options);
            try testing.expectEqual(@as(u8, 0), fortress.selected);
            try testing.expect(fortress.screen.contains("MapAnchor"));
            try testing.expect(!fortress.screen.contains("RetiredChild"));
            try testing.expect(!fortress.screen.contains("retained child history"));
            const party = try render(arena, &picture, .{ .page = .party, .selected = 1, .detail = true }, options);
            try testing.expectEqual(@as(u8, 1), party.selected);
            try testing.expect(party.screen.contains("RetiredChild"));
            try testing.expect(party.screen.contains("retained child history"));
        }
        const wide = try render(arena, &picture, .{}, .{ .cols = 150, .rows = 44, .sample = .{ .level = .off } });
        try testing.expect(findText(wide.screen, "RetiredChild", 1, 44, 117) == null);
        try testing.expect(wide.screen.contains("RetiredChild"));
        try testing.expectEqualStrings("agent:retired", picture.roster.items[1].key.slice());
        try testing.expectEqual(@as(u8, 2), picture.roster.len);
    }
}

// Retires a selected, followed child, then checks camera normalization,
// Party-only reopening, and a descendant's separate identity.
test "crew selected done child retirement normalizes camera while its descendant has a separate identity" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picture: Picture = .{};
    picture.roster.append(employee(.main, "main", "MapAnchor", .idle, .library, .none, ""));
    picture.roster.append(employee(.subagent_named, "agent:worker", "ReturningWorker", .thinking, .workshop, .none, "same history"));
    const options: view_mod.Options = .{ .cols = 86, .rows = 24, .sample = .{ .level = .off } };
    const active = try paintMeta(&picture, .{ .selected = 1 }, options);
    picture.roster.items[1].state = .done;
    var selection: view_mod.View = .{ .selected = 1, .camera = active.camera };
    view_mod.follow(&selection);
    const retired = try render(arena, &picture, selection, options);
    const anchor = world.slot(.full, .library, 0).?;
    try testing.expectEqual(@as(u8, 0), retired.selected);
    try testing.expectEqual(@as(u8, 0), retired.camera.selection);
    try testing.expectEqual(anchor.x, retired.camera.focus_x);
    try testing.expectEqual(anchor.y, retired.camera.focus_y);
    try testing.expect(!retired.screen.contains("ReturningWorker"));
    for ([_]bool{ false, true }) |plain| {
        for (std.enums.values(view_mod.Direction)) |direction| {
            try testing.expectEqual(@as(u8, 0), view_mod.move(&picture, selection, direction, 86, 24, plain));
        }
    }
    var party: view_mod.View = .{ .page = .party, .selected = 1 };
    view_mod.normalizeSelection(&party, &picture.roster);
    try testing.expectEqual(@as(u8, 1), party.selected);
    party.page = .fortress;
    view_mod.normalizeSelection(&party, &picture.roster);
    try testing.expectEqual(@as(u8, 0), party.selected);
    const reopened = try render(arena, &picture, .{ .selected = 1 }, options);
    try testing.expectEqual(@as(u8, 0), reopened.selected);
    try testing.expect(!reopened.screen.contains("ReturningWorker"));
    picture.roster.append(employee(.subagent_named, "agent:descendant", "DescendantWorker", .tool, .workshop, .edit, "inherited context, new work"));
    const descendant = try render(arena, &picture, .{ .selected = 2, .camera = retired.camera }, options);
    try testing.expectEqual(@as(u8, 2), descendant.selected);
    try testing.expect(descendant.screen.contains("DescendantWorker"));
    try testing.expect(!descendant.screen.contains("ReturningWorker"));
    try testing.expectEqual(model.State.done, picture.roster.items[1].state);
    try testing.expectEqualStrings("agent:worker", picture.roster.items[1].key.slice());
    try testing.expectEqualStrings("same history", picture.roster.items[1].activity.slice());
    try testing.expect(!std.mem.eql(u8, picture.roster.items[1].key.slice(), picture.roster.items[2].key.slice()));
}

test "crew hidden children consume neither stations nor overflow or spatial candidates" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var visible: Picture = .{};
    visible.roster.append(employee(.main, "main", "MapAnchor", .idle, .library, .none, ""));
    for (0..world.capacity(.library) + 1) |index| {
        const name = try std.fmt.allocPrint(arena, "Worker{d}", .{index});
        visible.roster.append(employee(.subagent_named, name, name, .thinking, .library, .none, ""));
    }
    var mixed: Picture = .{};
    for ([_]model.State{ .done, .failed, .idle, .off }) |state| {
        var hidden = employee(.subagent_run, @tagName(state), @tagName(state), state, .library, .none, "hidden history");
        hidden.from_room = .workshop;
        hidden.moved_ms = 900;
        mixed.roster.append(hidden);
    }
    const offset = mixed.roster.len;
    for (visible.roster.slice()) |member| mixed.roster.append(member);
    for ([_]struct { cols: u16, rows: u16 }{ .{ .cols = 86, .rows = 24 }, .{ .cols = 60, .rows = 20 } }) |size| {
        const options: view_mod.Options = .{ .cols = size.cols, .rows = size.rows, .sample = .{ .level = .off } };
        const baseline = try render(arena, &visible, .{}, options);
        const filtered = try render(arena, &mixed, .{ .selected = offset }, options);
        try testing.expectEqualStrings(baseline.bytes, filtered.bytes);
        for ([_]bool{ false, true }) |plain| {
            for (visible.roster.slice(), 0..) |_, index| {
                for (std.enums.values(view_mod.Direction)) |direction| {
                    const original = view_mod.move(&visible, .{ .selected = @intCast(index) }, direction, size.cols, size.rows, plain);
                    const actual = view_mod.move(&mixed, .{ .selected = offset + @as(u8, @intCast(index)) }, direction, size.cols, size.rows, plain);
                    try testing.expectEqualStrings(visible.roster.items[original].key.slice(), mixed.roster.items[actual].key.slice());
                }
            }
        }
    }
}

test "crew all-hidden roster has no map focus or details but preserves Party" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picture: Picture = .{};
    picture.roster.append(employee(.subagent_named, "agent:hidden", "OnlyHistory", .done, .workshop, .none, "stored metadata"));
    for ([_]bool{ false, true }) |plain| {
        const options: view_mod.Options = .{ .cols = 86, .rows = 24, .plain = plain, .sample = .{ .level = .off } };
        const fortress = try render(arena, &picture, .{ .detail = true }, options);
        try testing.expect(!fortress.screen.contains("OnlyHistory"));
        try testing.expect(!fortress.screen.contains("stored metadata"));
        if (!plain) {
            const size = world.size(.full);
            try testing.expectEqual(@divTrunc(size.w, 2), fortress.camera.focus_x);
            try testing.expectEqual(@divTrunc(size.h, 2), fortress.camera.focus_y);
        }
        const party = try render(arena, &picture, .{ .page = .party, .detail = true }, options);
        try testing.expect(party.screen.contains("OnlyHistory"));
        try testing.expect(party.screen.contains("stored metadata"));
    }
}

test "crew cemetery selects same named stones by full stable parent and child identities" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picture = fixture();
    const parent_prefix = "parent-" ++ ("p" ** 210);
    const child_prefix = "child-" ++ ("c" ** 210);
    var entries = [_]memorial.Entry{
        cemeteryEntry(child_prefix ++ "-first", "SharedName", .completed, try memorial.Report.init("first cause", "first life biography", "first farewell")),
        cemeteryEntry(child_prefix ++ "-second", "SharedName", .failed, try memorial.Report.init("second cause", "second life biography", "second farewell")),
        cemeteryEntry(child_prefix ++ "-first", "SharedName", .cancelled, try memorial.Report.init("third cause", "third life biography", "third farewell")),
    };
    entries[0].parent_id = .init(parent_prefix ++ "-first");
    entries[1].parent_id = .init(parent_prefix ++ "-first");
    entries[2].parent_id = .init(parent_prefix ++ "-second");
    const before = entries;
    const cemetery: view_mod.Cemetery = .{ .entries = &entries, .offset = 260, .total = 263 };
    try testing.expect(cemetery.entry(259) == null);
    try testing.expect(cemetery.entry(263) == null);
    for (entries, 0..) |entry, index| {
        const selected = cemetery.offset + index;
        const identity = cemetery.entry(selected).?;
        try testing.expect(identity.sameIdentity(entry.parent_id.slice(), entry.child_id.slice()));
        const result = try render(arena, &picture, .{ .page = .cemetery, .selected = 5, .scroll = std.math.maxInt(u16), .cemetery = .{ .selected = selected, .detail = true } }, .{
            .cols = 60,
            .rows = 32,
            .plain = true,
            .cemetery = cemetery,
        });
        try testing.expectEqual(@as(u8, 5), result.selected);
        try testing.expect(result.screen.contains(entry.report.?.bio.slice()));
        try testing.expect(try result.screen.containsWrappedToken(arena, entry.parent_id.slice()));
        try testing.expect(try result.screen.containsWrappedToken(arena, entry.child_id.slice()));
        for (entries, 0..) |other, other_index| {
            if (other_index == index) continue;
            try testing.expect(!identity.sameIdentity(other.parent_id.slice(), other.child_id.slice()));
            try testing.expect(!result.screen.contains(other.report.?.bio.slice()));
        }
    }
    for (entries, before) |entry, original| try testing.expect(entry.eql(&original));
}

test "crew cemetery bounded pages retain every stone beyond twenty four and two hundred fifty five" {
    try test_tier.requireSlow();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picture = fixture();
    const entries = try cemeteryEntries(arena, 320);
    const capacity = view_mod.cemeteryCapacity(60, 20, true);
    try testing.expect(capacity > 0 and capacity <= 64);
    var offset: usize = 0;
    while (offset < entries.len) {
        const end = @min(offset + capacity, entries.len);
        const page: view_mod.Cemetery = .{ .entries = entries[offset..end], .offset = offset, .total = entries.len };
        const result = try render(arena, &picture, .{ .page = .cemetery, .cemetery = .{ .selected = end - 1 } }, .{
            .cols = 60,
            .rows = 20,
            .plain = true,
            .cemetery = page,
        });
        for (page.entries) |entry| {
            try testing.expect(result.screen.contains(entry.name.slice()));
            try testing.expect(result.screen.contains(entry.report.?.cause.slice()));
        }
        if (offset > 0) try testing.expect(!result.screen.contains(entries[offset - 1].name.slice()));
        if (end < entries.len) try testing.expect(!result.screen.contains(entries[end].name.slice()));
        const detail = try render(arena, &picture, .{ .page = .cemetery, .cemetery = .{ .selected = end - 1, .detail = true } }, .{
            .cols = 60,
            .rows = 20,
            .plain = true,
            .cemetery = page,
        });
        try testing.expect(detail.screen.contains(entries[end - 1].report.?.last_words.slice()));
        offset = end;
    }
}

test "crew cemetery navigation crosses byte sized indices and clamps every viewport edge" {
    const total: usize = 320;
    for ([_][2]u16{ .{ 40, 10 }, .{ 60, 20 }, .{ 86, 24 }, .{ 120, 36 }, .{ 150, 44 } }) |size| {
        for ([_]bool{ false, true }) |plain| {
            const middle: view_mod.View = .{ .page = .cemetery, .cemetery = .{ .selected = 255 } };
            try testing.expectEqual(@as(usize, 256), view_mod.cemeteryMove(middle, .right, size[0], size[1], plain, total));
            try testing.expectEqual(@as(usize, 254), view_mod.cemeteryMove(middle, .left, size[0], size[1], plain, total));
            try testing.expect(view_mod.cemeteryMove(middle, .up, size[0], size[1], plain, total) < middle.cemetery.selected);
            try testing.expect(view_mod.cemeteryMove(middle, .down, size[0], size[1], plain, total) > middle.cemetery.selected);
            const first: view_mod.View = .{ .page = .cemetery };
            const last: view_mod.View = .{ .page = .cemetery, .cemetery = .{ .selected = total - 1 } };
            try testing.expectEqual(@as(usize, 0), view_mod.cemeteryMove(first, .left, size[0], size[1], plain, total));
            try testing.expectEqual(@as(usize, 0), view_mod.cemeteryMove(first, .up, size[0], size[1], plain, total));
            try testing.expectEqual(total - 1, view_mod.cemeteryMove(last, .right, size[0], size[1], plain, total));
            try testing.expectEqual(total - 1, view_mod.cemeteryMove(last, .down, size[0], size[1], plain, total));
            for (std.enums.values(view_mod.Direction)) |direction| try testing.expectEqual(@as(usize, 0), view_mod.cemeteryMove(last, direction, size[0], size[1], plain, 0));
        }
    }
}

test "crew cemetery CJK combining text stays inside narrow plain and no color viewports" {
    try test_tier.requireSlow();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picture = fixture();
    const report = try memorial.Report.init("灯火を渡した", "境界の記録を次の旅人へ残した", "また会おう");
    const entries = [_]memorial.Entry{cemeteryEntry("unicode-child", "侦察员 e\xcc\x81", .completed, report)};
    for ([_][2]u16{ .{ 150, 44 }, .{ 120, 36 }, .{ 86, 24 }, .{ 60, 20 }, .{ 40, 10 }, .{ 39, 10 }, .{ 36, 8 }, .{ 20, 4 }, .{ 1, 1 } }) |size| {
        for (text_modes) |mode| {
            for ([_]bool{ false, true }) |detail| {
                const result = try render(arena, &picture, .{ .page = .cemetery, .cemetery = .{ .detail = detail } }, .{
                    .cols = size[0],
                    .rows = size[1],
                    .plain = mode.plain,
                    .sample = .{ .level = .off, .color = mode.color },
                    .cemetery = .{ .entries = &entries, .total = entries.len },
                });
                var decoder = try Decoder.init(testing.allocator, size[0], size[1]);
                defer decoder.deinit();
                try decoder.apply(result.bytes);
                try decoder.expectWideCells();
                if (mode.plain or mode.color == .none or size[0] < 86) try expectTextOnly(result.bytes);
                if (detail and size[0] >= 60 and size[1] >= 20) {
                    for ([_][]const u8{ entries[0].name.slice(), report.cause.slice(), report.bio.slice(), report.last_words.slice() }) |text| try testing.expect(result.screen.contains(text));
                }
            }
        }
    }
}

test "crew cemetery narrow details scroll to all authored words independently of roster scroll" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picture = fixture();
    const report = try memorial.Report.init("因" ** 24, "誌" ** 48, ("語" ** 22) ++ "終幕");
    const entries = [_]memorial.Entry{cemeteryEntry("long-report-child", "長い記録の持ち主", .completed, report)};
    for ([_]struct { plain: bool, color: motion.ColorCapability }{
        .{ .plain = true, .color = .truecolor },
        .{ .plain = false, .color = .none },
    }) |mode| {
        const options: view_mod.Options = .{
            .cols = 40,
            .rows = 10,
            .plain = mode.plain,
            .sample = .{ .color = mode.color },
            .cemetery = .{ .entries = &entries, .total = entries.len },
        };
        var view: view_mod.View = .{ .page = .cemetery, .scroll = std.math.maxInt(u16), .cemetery = .{ .detail = true } };
        const first = try render(arena, &picture, view, options);
        try testing.expect(first.screen.contains(entries[0].name.slice()));
        try testing.expect(!first.screen.contains("終幕"));
        try testing.expectEqual(@as(u16, 0), first.cemetery_scroll);
        view.cemetery.scroll = std.math.maxInt(u16);
        const last = try render(arena, &picture, view, options);
        try testing.expect(last.screen.contains("終幕"));
        try testing.expect(last.cemetery_scroll > 0 and last.cemetery_scroll < std.math.maxInt(u16));
        view.cemetery.scroll = last.cemetery_scroll;
        const clamped = try render(arena, &picture, view, options);
        try testing.expectEqualStrings(last.bytes, clamped.bytes);
    }
}

test "crew cemetery sanitizes terminal controls in names reports and load errors" {
    try test_tier.requireSlow();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picture = fixture();
    const payloads = [_][]const u8{ "Safe\x1b[999;999H\x1b]52;c;bad\x07", "Safe\xc2\x9b31m\xc2\x9dtitle\xc2\x9c", "Safe\x9b31m\x9dtitle\x9c\x00\x08\r\n\t" };
    for (payloads) |payload| {
        // Malformed borrowed values deliberately bypass Report.init to test the
        // terminal boundary, not the already strict self-report input boundary.
        const entries = [_]memorial.Entry{cemeteryEntry("unsafe-child", payload, .failed, .{
            .cause = .init(payload),
            .bio = .init(payload),
            .last_words = .init(payload),
        })};
        for ([_]view_mod.Cemetery{
            .{ .entries = &entries, .total = entries.len },
            .{ .error_name = payload },
            .{ .entries = &entries, .total = entries.len, .error_name = payload, .incomplete = true },
        }) |cemetery| {
            for ([_][2]u16{ .{ 60, 20 }, .{ 120, 36 } }) |size| {
                for (text_modes) |mode| {
                    for ([_]bool{ false, true }) |detail| {
                        const result = try render(arena, &picture, .{ .page = .cemetery, .cemetery = .{ .detail = detail } }, .{
                            .cols = size[0],
                            .rows = size[1],
                            .plain = mode.plain,
                            .sample = .{ .level = .off, .color = mode.color },
                            .cemetery = cemetery,
                        });
                        try testing.expect(result.screen.contains("Safe"));
                        try testing.expect(std.mem.find(u8, result.bytes, "\x1b[999;999H") == null);
                        try testing.expect(std.mem.find(u8, result.bytes, "\x1b]") == null);
                        if (mode.plain or mode.color == .none) try expectTextOnly(result.bytes);
                    }
                }
            }
        }
    }
}

test "crew cemetery preserves a dead parent stone while its descendant lives and later retires separately" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picture: Picture = .{};
    picture.roster.append(employee(.main, "main", "MapAnchor", .idle, .library, .none, ""));
    picture.roster.append(employee(.subagent_named, "agent:source-child", "OriginalWorker", .done, .workshop, .none, "saved context"));
    const entries = [_]memorial.Entry{
        cemeteryEntry("source-child", "OriginalWorker", .completed, try memorial.Report.init("source cause", "source biography", "source farewell")),
        cemeteryEntry("descendant-child", "DescendantWorker", .completed, null),
    };
    const source_stone = entries[0];
    var options: view_mod.Options = .{ .cols = 86, .rows = 24, .sample = .{ .level = .off }, .cemetery = .{ .entries = entries[0..1], .total = 1 } };
    const before = try render(arena, &picture, .{ .page = .cemetery, .cemetery = .{ .detail = true } }, options);
    try testing.expect(before.screen.contains("source biography"));
    picture.roster.append(employee(.subagent_named, "agent:descendant-child", "DescendantWorker", .thinking, .workshop, .none, "saved context"));
    const living = try render(arena, &picture, .{ .selected = 2, .detail = true }, options);
    try testing.expect(living.screen.contains("DescendantWorker"));
    try testing.expect(!living.screen.contains("OriginalWorker"));
    const source_after_derivation = try render(arena, &picture, .{ .page = .cemetery, .cemetery = .{ .detail = true } }, options);
    try testing.expect(source_after_derivation.screen.contains("OriginalWorker"));
    try testing.expect(source_after_derivation.screen.contains("source biography"));
    try testing.expect(!source_after_derivation.screen.contains("DescendantWorker"));
    try testing.expectEqual(model.State.done, picture.roster.items[1].state);
    try testing.expectEqualStrings("agent:source-child", picture.roster.items[1].key.slice());
    try testing.expect(!std.mem.eql(u8, picture.roster.items[1].key.slice(), picture.roster.items[2].key.slice()));
    picture.roster.items[2].state = .done;
    options.cols = 60;
    options.rows = 20;
    options.plain = true;
    options.cemetery = .{ .entries = &entries, .total = entries.len };
    const both = try render(arena, &picture, .{ .page = .cemetery, .cemetery = .{ .selected = 1 } }, options);
    try testing.expect(both.screen.contains("OriginalWorker"));
    try testing.expect(both.screen.contains("DescendantWorker"));
    const descendant_stone = try render(arena, &picture, .{ .page = .cemetery, .cemetery = .{ .selected = 1, .detail = true } }, options);
    try testing.expect(descendant_stone.screen.contains(i18n.ui_crew.text(.en, .cemetery_missing)));
    try testing.expect(!descendant_stone.screen.contains("source biography"));
    try testing.expect(entries[0].eql(&source_stone));
    try testing.expect(!entries[0].sameIdentity(entries[1].parent_id.slice(), entries[1].child_id.slice()));
}

test "crew cemetery selected stones show authored cause and actual outcome before opening details" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picture = fixture();
    const report = try memorial.Report.init("moonlit pause", "a small biography", "keep the lantern");
    const entries = [_]memorial.Entry{
        cemeteryEntry("first-stone", "FirstStone", .completed, null),
        cemeteryEntry("selected-stone", "SelectedStone", .failed, report),
    };
    for ([_]Layout{
        .{ .cols = 86, .rows = 24, .plain = false, .color = .truecolor },
        .{ .cols = 120, .rows = 36, .plain = false, .color = .truecolor },
        .{ .cols = 60, .rows = 20, .plain = true, .color = .truecolor },
        .{ .cols = 60, .rows = 20, .plain = false, .color = .none },
    }) |mode| {
        const result = try render(arena, &picture, .{ .page = .cemetery, .cemetery = .{ .selected = 1 } }, .{
            .cols = mode.cols,
            .rows = mode.rows,
            .plain = mode.plain,
            .sample = .{ .level = .off, .color = mode.color },
            .cemetery = .{ .entries = &entries, .total = entries.len },
        });
        try testing.expect(result.screen.contains("FirstStone"));
        try testing.expect(result.screen.contains("SelectedStone"));
        try testing.expect(result.screen.contains(i18n.ui_crew.text(.en, .cemetery_failed)));
        try testing.expect(result.screen.contains(report.cause.slice()));
        try testing.expect(!result.screen.contains(report.bio.slice()));
        try testing.expect(!result.screen.contains(report.last_words.slice()));
    }
}

test "crew cemetery narrow long names retain outcome badges and essential page controls" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picture = fixture();
    const entries = [_]memorial.Entry{cemeteryEntry("long-name-child", "LongCemeteryName" ** 4, .interrupted, null)};
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        for (text_modes) |mode| {
            const result = try render(arena, &picture, .{ .page = .cemetery }, .{
                .locale = locale,
                .cols = 40,
                .rows = 10,
                .plain = mode.plain,
                .sample = .{ .level = .off, .color = mode.color },
                .cemetery = .{ .entries = &entries, .total = entries.len },
            });
            try testing.expect(result.screen.contains(i18n.ui_crew.text(locale, .cemetery_interrupted)));
            try testing.expect(result.screen.contains(i18n.ui_crew.text(locale, .cemetery_missing)));
            const footer: Screen = .{ .lines = result.screen.lines[9..10] };
            for ([_][]const u8{ "Enter", "1-5", "?", "q" }) |key| try testing.expect(footer.contains(key));
            try expectTextOnly(result.bytes);
        }
    }
}

test "crew footer lists only keys that act in the current state at narrow widths" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var solo: Picture = .{ .now_wall_ms = 72_000 };
    solo.roster.append(employee(.main, "main", "main", .tool, .terminal_lab, .command, "shell make test"));
    for ([_]u16{ 40, 60, 120 }) |cols| {
        for (text_modes) |mode| {
            const options: view_mod.Options = .{ .cols = cols, .rows = 24, .plain = mode.plain, .sample = .{ .level = .off, .color = mode.color } };
            const lone = try render(arena, &solo, .{}, options);
            const lone_footer = lone.screen.lines[23];
            try testing.expect(std.mem.startsWith(u8, std.mem.trimStart(u8, lone_footer, " "), "q close"));
            // One visible employee who is already selected: nothing to select or cycle.
            for ([_][]const u8{ "←→↑↓", "n next", "PgUp" }) |dead| try testing.expect(std.mem.find(u8, lone_footer, dead) == null);
            // Camera keys act only on the drawn scene.
            const scene = !mode.plain and mode.color != .none and cols >= 40;
            if (!scene) try testing.expect(std.mem.find(u8, lone_footer, "w/a/s/d") == null);
            try testing.expect(std.mem.find(u8, lone_footer, " · ") == null);
            var waiting = fixture();
            waiting.awaiting_user = true;
            const prompt = try render(arena, &waiting, .{}, options);
            const prompt_footer = std.mem.trim(u8, prompt.screen.lines[23], " ");
            // While a decision waits only Enter, q, and Esc act.
            try testing.expectEqualStrings(i18n.ui_crew.text(.en, .answer_hint), display_width.prefixByWidth(prompt_footer, display_width.visibleWidth(i18n.ui_crew.text(.en, .answer_hint))));
            try testing.expect(prompt.screen.contains("! waiting for your approval"));
        }
    }
}

test "crew below the minimum size names the required and current size" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picture = fixture();
    for ([_][2]u16{ .{ 39, 9 }, .{ 30, 12 }, .{ 50, 6 } }) |size| {
        const result = try render(arena, &picture, .{ .page = .party }, .{ .cols = size[0], .rows = size[1], .sample = .{ .level = .off, .color = .truecolor } });
        try expectTextOnly(result.bytes);
        const current = try std.fmt.allocPrint(arena, "{d}×{d}", .{ size[0], size[1] });
        try testing.expect(try result.screen.containsWrappedToken(arena, "40×10;"));
        try testing.expect(try result.screen.containsWrappedToken(arena, current));
        try testing.expect(result.screen.contains("q close"));
        for (result.screen.lines) |line| try testing.expect(display_width.visibleWidth(line) <= size[0]);
    }
}

test "crew no color fortress rows carry state as glyph and word in aligned columns" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picture = fixture();
    // Main and side agents stay on the map in every state except off duty.
    picture.roster.items[0].state = .done;
    picture.roster.items[1].state = .failed;
    picture.roster.items[2].state = .awaiting;
    const result = try render(arena, &picture, .{}, .{ .cols = 80, .rows = 24, .sample = .{ .level = .off, .color = .none } });
    try expectTextOnly(result.bytes);
    var state_col: ?usize = null;
    for ([_][]const u8{ "● tool", "✗ error", "! awaiting", "✓ done" }) |state| {
        const position = findText(result.screen, state, 2, 22, 80) orelse return error.MissingStateWord;
        if (state_col) |col| try testing.expectEqual(col, position.col) else state_col = position.col;
    }
}

test "crew incomplete cemetery keeps loaded stones and a visible warning without claiming it is empty" {
    try test_tier.requireSlow();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const picture = fixture();
    const report = try memorial.Report.init("reported cause", "recorded biography", "final authored words");
    const entries = [_]memorial.Entry{
        cemeteryEntry("silent-loaded-child", "SilentStone", .interrupted, null),
        cemeteryEntry("authored-loaded-child", "KnownStone", .completed, report),
    };
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        var warning: std.Io.Writer.Allocating = .init(arena);
        try i18n.ui_crew.format(&warning.writer, locale, .cemetery_incomplete, .{"BadSource"});
        for ([_]Layout{
            .{ .cols = 86, .rows = 24, .plain = false, .color = .truecolor },
            .{ .cols = 120, .rows = 36, .plain = false, .color = .truecolor },
            .{ .cols = 60, .rows = 20, .plain = true, .color = .truecolor },
            .{ .cols = 60, .rows = 20, .plain = false, .color = .none },
            .{ .cols = 40, .rows = 10, .plain = true, .color = .truecolor },
        }) |mode| {
            const options: view_mod.Options = .{
                .locale = locale,
                .cols = mode.cols,
                .rows = mode.rows,
                .plain = mode.plain,
                .sample = .{ .level = .off, .color = mode.color },
                .cemetery = .{ .entries = &entries, .offset = 300, .total = 302, .error_name = "BadSource", .incomplete = true },
            };
            var view: view_mod.View = .{ .page = .cemetery, .selected = 5, .cemetery = .{ .selected = 301 } };
            const stones = try render(arena, &picture, view, options);
            try testing.expect(stones.screen.contains("SilentStone"));
            try testing.expect(stones.screen.contains("KnownStone"));
            try testing.expect(stones.screen.contains(report.cause.slice()));
            try testing.expect(stones.screen.contains(warning.written()));
            try testing.expect(!stones.screen.contains(i18n.ui_crew.text(locale, .cemetery_empty)));
            try testing.expectEqual(@as(u8, 5), stones.selected);
            view.cemetery.detail = true;
            const detail = try render(arena, &picture, view, options);
            try testing.expect(detail.screen.contains("KnownStone"));
            try testing.expect(detail.screen.contains(warning.written()));
            if (mode.rows >= 20) {
                for ([_][]const u8{ report.cause.slice(), report.bio.slice(), report.last_words.slice() }) |text| try testing.expect(detail.screen.contains(text));
            }
            view.cemetery.scroll = std.math.maxInt(u16);
            const last = try render(arena, &picture, view, options);
            try testing.expect(last.screen.contains(report.last_words.slice()));
            try testing.expect(last.screen.contains(warning.written()));
            try testing.expect(!last.screen.contains(i18n.ui_crew.text(locale, .cemetery_empty)));
            if (mode.cols == 40) try testing.expect(last.cemetery_scroll > 0);
            if (mode.plain or mode.color == .none) {
                try expectTextOnly(stones.bytes);
                try expectTextOnly(detail.bytes);
                try expectTextOnly(last.bytes);
            }
            // Nothing loaded: the warning replaces the stone list and never claims emptiness.
            for ([_]bool{ false, true }) |as_detail| {
                const none = try render(arena, &picture, .{ .page = .cemetery, .cemetery = .{ .detail = as_detail, .scroll = std.math.maxInt(u16) } }, .{
                    .locale = locale,
                    .cols = mode.cols,
                    .rows = mode.rows,
                    .plain = mode.plain,
                    .sample = .{ .level = .off, .color = mode.color },
                    .cemetery = .{ .error_name = "BadSource", .incomplete = true },
                });
                try testing.expect(none.screen.contains(warning.written()));
                try testing.expect(!none.screen.contains(i18n.ui_crew.text(locale, .cemetery_empty)));
                try testing.expect(!none.screen.contains(i18n.ui_crew.text(locale, .cemetery_missing)));
            }
        }
    }
}

test "crew cemetery shared cache replaces fortress then empty cemetery with fresh equivalent filled cells" {
    try test_tier.requireSlow();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picture: Picture = .{};
    picture.roster.append(employee(.main, "main", "OldSceneAnchor", .tool, .terminal_lab, .command, "old-scene-activity"));
    const report = try memorial.Report.init("end of watch", "kept the boundary safe", "carry the lantern");
    const entries = [_]memorial.Entry{
        cemeteryEntry("cache-first-child", "FirstCacheStone", .failed, null),
        cemeteryEntry("cache-second-child", "CacheStone e\xcc\x81", .completed, report),
    };
    for ([_]Layout{
        .{ .cols = 150, .rows = 44, .plain = false, .color = .truecolor },
        .{ .cols = 86, .rows = 24, .plain = false, .color = .truecolor },
        .{ .cols = 60, .rows = 20, .plain = true, .color = .truecolor },
        .{ .cols = 60, .rows = 20, .plain = false, .color = .none },
    }) |mode| {
        var cache: view_mod.FrameCache = .{};
        defer cache.deinit(testing.allocator);
        var decoder = try Decoder.init(testing.allocator, mode.cols, mode.rows);
        defer decoder.deinit();
        var options: view_mod.Options = .{
            .cols = mode.cols,
            .rows = mode.rows,
            .plain = mode.plain,
            .clear = true,
            .sample = .{ .level = .off, .color = mode.color },
        };
        const fortress = try view_mod.paint(testing.allocator, &picture, .{ .detail = true }, options, &cache);
        defer fortress.deinit(testing.allocator);
        try decoder.apply(fortress.bytes);
        const original = try decoder.screen(arena);
        try testing.expect(original.contains("OldSceneAnchor"));
        try testing.expect(original.contains("old-scene-activity"));
        options.clear = false;
        const cemetery_view: view_mod.View = .{ .page = .cemetery, .cemetery = .{ .selected = 1 } };
        for ([_]view_mod.Cemetery{ .{}, .{ .entries = &entries, .total = entries.len } }) |cemetery| {
            options.cemetery = cemetery;
            const delta = try view_mod.paint(testing.allocator, &picture, cemetery_view, options, &cache);
            defer delta.deinit(testing.allocator);
            try decoder.apply(delta.bytes);
            try decoder.expectWideCells();
            const actual = try decoder.screen(arena);
            try testing.expect(!actual.contains("OldSceneAnchor"));
            try testing.expect(!actual.contains("old-scene-activity"));
            inline for (.{ .room_library, .room_workshop, .room_terminal_lab }) |room| try testing.expect(!actual.contains(i18n.ui_crew.text(.en, room)));
            if (cemetery.total == 0) {
                try testing.expect(actual.contains(i18n.ui_crew.text(.en, .cemetery_empty)));
            } else {
                for (entries) |entry| try testing.expect(actual.contains(entry.name.slice()));
                try testing.expect(actual.contains(report.cause.slice()));
                try testing.expect(!actual.contains(i18n.ui_crew.text(.en, .cemetery_empty)));
            }
            const fresh = try render(arena, &picture, cemetery_view, options);
            // Text rows match exactly; pixel cells are compared by appearance below.
            for (fresh.screen.lines, actual.lines) |wanted, shown| {
                try testing.expectEqual(display_width.visibleWidth(wanted), display_width.visibleWidth(shown));
            }
            var expected = try Decoder.init(testing.allocator, mode.cols, mode.rows);
            defer expected.deinit();
            try expected.apply(fresh.bytes);
            for (1..@as(usize, mode.rows) + 1) |row| {
                for (1..@as(usize, mode.cols) + 1) |col| {
                    const wanted = expected.grid.cellAt(@intCast(row), @intCast(col)).?;
                    const shown = decoder.grid.cellAt(@intCast(row), @intCast(col)).?;
                    try testing.expectEqual(wanted.width, shown.width);
                    try expectSameAppearance(wanted, shown);
                }
            }
        }
    }
}

test "crew plain cemetery delta clears the old scene before showing a loaded stone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picture: Picture = .{};
    picture.roster.append(employee(.main, "main", "OldSceneAnchor", .tool, .terminal_lab, .command, "old-scene-activity"));
    const entries = [_]memorial.Entry{cemeteryEntry("cache-child", "CacheStone e\xcc\x81", .completed, null)};
    var cache: view_mod.FrameCache = .{};
    defer cache.deinit(testing.allocator);
    var decoder = try Decoder.init(testing.allocator, 60, 20);
    defer decoder.deinit();
    var options: view_mod.Options = .{ .cols = 60, .rows = 20, .plain = true, .clear = true, .sample = .{ .level = .off } };
    const fortress = try view_mod.paint(testing.allocator, &picture, .{ .detail = true }, options, &cache);
    defer fortress.deinit(testing.allocator);
    try decoder.apply(fortress.bytes);
    options.clear = false;
    for ([_]view_mod.Cemetery{ .{}, .{ .entries = &entries, .total = entries.len } }) |cemetery| {
        options.cemetery = cemetery;
        const delta = try view_mod.paint(testing.allocator, &picture, .{ .page = .cemetery }, options, &cache);
        defer delta.deinit(testing.allocator);
        try decoder.apply(delta.bytes);
        try decoder.expectWideCells();
        const actual = try decoder.screen(arena);
        const fresh = try render(arena, &picture, .{ .page = .cemetery }, options);
        for (fresh.screen.lines, actual.lines) |wanted, shown| try testing.expectEqualStrings(wanted, shown);
        try testing.expect(!actual.contains("OldSceneAnchor"));
        try testing.expectEqual(cemetery.total == 0, actual.contains(i18n.ui_crew.text(.en, .cemetery_empty)));
    }
}

test "crew every page and a partial cemetery load sanitize ESC raw C1 and UTF8 C1 text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // All three terminal-control encodings share one payload per page; the slow
    // matrix above keeps each encoding separate across colors.
    const payload = "Safe\x1b[999;999H\x1b]52;c;bad\x07\xc2\x9b31m\xc2\x9dtitle\xc2\x9c\x9b31m\x9dtitle\x9c\x00\x08\r\n\t";
    var picture = fixture();
    for (picture.roster.items[0..picture.roster.len]) |*member| {
        member.name = .init(payload);
        member.activity = .init(payload);
    }
    picture.mission.goal = .init(payload);
    picture.mission.stages[0].label = .init(payload);
    picture.standing.awards[0].label = .init(payload);
    picture.standing.recovered_from = .init(payload);
    const entries = [_]memorial.Entry{cemeteryEntry("unsafe-child", payload, .failed, .{
        .cause = .init(payload),
        .bio = .init(payload),
        .last_words = .init(payload),
    })};
    for (std.enums.values(view_mod.Page)) |page| {
        const result = try render(arena, &picture, .{ .page = page, .selected = 3, .detail = true, .cemetery = .{ .detail = true } }, .{
            .cols = 86,
            .rows = 24,
            .sample = .{ .level = .off, .color = .truecolor },
            .workspace_name = payload,
            .cemetery = .{ .entries = &entries, .total = entries.len },
        });
        try testing.expect(result.screen.contains("Safe"));
        try testing.expect(std.mem.find(u8, result.bytes, "\x1b[999;999H") == null);
        try testing.expect(std.mem.find(u8, result.bytes, "\x1b]") == null);
    }
    // A sanitized warning must not hide the loaded stone in text mode.
    const loaded = [_]memorial.Entry{cemeteryEntry("loaded-child", "LoadedStone", .failed, null)};
    const warned = try render(arena, &fixture(), .{ .page = .cemetery }, .{
        .cols = 60,
        .rows = 20,
        .plain = true,
        .cemetery = .{ .entries = &loaded, .total = loaded.len, .error_name = payload, .incomplete = true },
    });
    try testing.expect(warned.screen.contains("LoadedStone"));
    try testing.expect(warned.screen.contains("Safe"));
    try testing.expect(std.mem.find(u8, warned.bytes, "\x1b[999;999H") == null);
    try testing.expect(std.mem.find(u8, warned.bytes, "\x1b]") == null);
    try expectTextOnly(warned.bytes);
    // An incomplete projection with nothing loaded warns instead of claiming emptiness.
    const empty = try render(arena, &fixture(), .{ .page = .cemetery }, .{ .cols = 60, .rows = 20, .plain = true, .cemetery = .{ .error_name = payload, .incomplete = true } });
    try testing.expect(empty.screen.contains("Safe"));
    try testing.expect(!empty.screen.contains(i18n.ui_crew.text(.en, .cemetery_empty)));
    try expectTextOnly(empty.bytes);
}
