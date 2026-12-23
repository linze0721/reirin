//! Live status band painted directly above the composer while work runs:
//! one row per active tool call, live subagent, active session review,
//! active retro and active plan, at most
//! `max_rows` rows with a final `… +N more` row. Zero rows when idle. The
//! turn's first running tool is stated by the turn status row instead, so
//! one action and one clock never appear twice. Right-aligned metadata ends
//! at the readable measure. Pure presentation over a `Snapshot` projected
//! from core-owned lifecycle state, subagent progress, and progress for
//! Review, Retro, and Plan; the band keeps no state of its own.
const std = @import("std");
const types = @import("../../core/shared/types.zig");
const display_width = @import("../../core/shared/display_width.zig");
const line_break = @import("../../core/shared/line_break.zig");
const activity_status = @import("../../core/output/activity_status.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const tool_presentation = @import("../../core/tooling/tool_presentation.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const paper = @import("paper.zig");
const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
const motion = @import("../motion.zig");
const shimmer_runtime = @import("../transcript/shimmer_runtime.zig");
const tool_group_projection = @import("../transcript/tool_group_projection.zig");

const Allocator = std.mem.Allocator;
const ui_text = i18n.ui_misc;

/// Band height cap. Overflow folds into the last row.
pub const max_rows: u16 = 6;
const meta_separator = "  ";
const output_rail = "│ └ ";

/// One running tool call. `phrase` is plain text ("Reading src/main.zig"),
/// borrowed for one frame.
pub const ToolEntry = struct {
    phrase: []const u8,
    started_ms: i64,
    /// Stable display order (the call's transcript entry id).
    order: u32 = 0,
};

/// One live subagent call; `status` is borrowed for one frame.
pub const SubagentEntry = struct {
    status: *const types.SubagentLiveStatus,
    started_ms: i64,
    order: u32 = 0,
};

/// Everything the band shows this frame, in display order: the current
/// turn's tools and subagents.
pub const Snapshot = struct {
    subagents: []const SubagentEntry = &.{},
    tools: []const ToolEntry = &.{},
    /// Running `subagent` calls whose action is `wait` (`isChildWait`).
    /// While children are listed they say what the turn waits on, so these
    /// calls get no row and the turn status row names the wait; with no
    /// child listed they read as ordinary tools. Other subagent actions are
    /// ordinary tools.
    child_waits: []const ToolEntry = &.{},
    /// The first running tool is the turn's current activity: the turn
    /// status row names it (`Rows.turn_activity`) and the band lists the
    /// rest, so each further tool adds exactly one row.
    turn_row_owns_first_tool: bool = false,

    fn listedWaits(self: *const Snapshot) []const ToolEntry {
        return if (self.subagents.len > 0) &.{} else self.child_waits;
    }

    fn toolCount(self: *const Snapshot) usize {
        return self.tools.len + self.listedWaits().len;
    }

    fn toolAt(self: *const Snapshot, index: usize) ToolEntry {
        return if (index < self.tools.len) self.tools[index] else self.listedWaits()[index - self.tools.len];
    }

    /// Tools the turn status row takes from the band: the first, if any.
    fn turnToolCount(self: *const Snapshot) usize {
        return @intFromBool(self.turn_row_owns_first_tool and self.toolCount() > 0);
    }

    /// What the turn status row states in place of its phase: the first
    /// tool it takes from the band, or the wait on listed children. The
    /// wait is named whether or not the row takes tools, because a wait
    /// call beside listed children has no band row of its own.
    fn turnActivity(self: *const Snapshot) ?activity_status.TurnActivity {
        if (self.toolCount() > 0) return if (self.turn_row_owns_first_tool) .{ .tool = self.toolAt(0).phrase } else null;
        if (self.child_waits.len > 0) return .waiting_for_agents;
        return null;
    }

    fn bandToolCount(self: *const Snapshot) usize {
        return self.toolCount() - self.turnToolCount();
    }

    fn entryCount(self: *const Snapshot) usize {
        return self.subagents.len + self.bandToolCount();
    }

    fn entry(self: *const Snapshot, index: usize) Entry {
        const tool_count = self.bandToolCount();
        if (index < tool_count) return .{ .tool = self.toolAt(index + self.turnToolCount()) };
        const at = index - tool_count;
        return .{ .subagent = self.subagents[at] };
    }
};

const Entry = union(enum) {
    subagent: SubagentEntry,
    tool: ToolEntry,

    /// Rows the entry wants: a subagent with output adds its sentence row.
    fn wantedRows(self: Entry) u16 {
        return switch (self) {
            .subagent => |agent| if (agent.status.output_len > 0) 2 else 1,
            .tool => 1,
        };
    }

    fn startedMs(self: Entry) i64 {
        return switch (self) {
            inline else => |value| value.started_ms,
        };
    }
};

pub const Options = struct {
    width: u16,
    now_ms: i64,
    sample: motion.Sample = .{},
    locale: i18n.Locale = .en,
    max_rows: u16 = max_rows,
};

/// Styled rows top to bottom plus the motion they keep visible. Owned by
/// the caller; free with `deinit`.
pub const Rows = struct {
    lines: std.ArrayList([]const u8) = .empty,
    /// Earliest elapsed counter shown; drives the once-per-second refresh
    /// whenever no loop repaints the band.
    clock_origin_ms: ?i64 = null,
    /// What the turn status row states in place of its phase, borrowed from
    /// the snapshot; the band painted no row for it.
    turn_activity: ?activity_status.TurnActivity = null,

    pub fn deinit(self: *Rows, alloc: Allocator) void {
        for (self.lines.items) |line| alloc.free(line);
        self.lines.deinit(alloc);
    }
};

/// Right edge of every band row: the terminal width, bounded by the
/// readable measure so a row's elapsed time stays near what it describes.
fn rowEdge(width: u16) u16 {
    return @intCast(@min(@as(usize, width), assistant_wrap.readable_measure_cells + 2));
}

const background_ring_frames = [_][]const u8{ "○", "◎", "◉", "◎" };
const background_ring_static = "◎";

/// The one-cell background ring the footer's idle background label carries
/// at `sample`: ○ ◎ ◉ ◎ every 264 ms under full motion, every 528 ms under
/// subtle, a static ◎ when motion is off. Only the glyph moves, so the ring
/// still turns under NO_COLOR. Band rows keep their semantic static glyphs.
pub fn backgroundRingGlyph(sample: motion.Sample) []const u8 {
    if (sample.runs(.background_ring)) return background_ring_frames[sample.loopFrame(.background_ring)];
    if (sample.runs(.background_ring_subtle)) return background_ring_frames[sample.loopFrame(.background_ring_subtle)];
    return background_ring_static;
}

/// Which entries fit in `budget` rows and which keep their second row.
/// Every entry gets its own row first; answer rows only use rows left over
/// once all entries fit. When entries overflow, turn work fills rows in
/// order before a `+N more` row.
const Plan = struct {
    shown: usize = 0,
    /// Entries past `shown` folded into the `+N more` row.
    hidden: usize = 0,
    /// Bit i set: shown entry i paints its output row.
    output_rows: u64 = 0,
    rows: u16 = 0,

    fn build(snapshot: *const Snapshot, budget: u16) Plan {
        var plan: Plan = .{};
        const count = snapshot.entryCount();
        if (budget == 0 or count == 0) return plan;
        if (count <= budget) {
            plan.shown = count;
            plan.rows = @intCast(count);
            for (0..count) |index| {
                if (plan.rows == budget or index >= 64) break;
                if (snapshot.entry(index).wantedRows() == 2) {
                    plan.output_rows |= @as(u64, 1) << @intCast(index);
                    plan.rows += 1;
                }
            }
            return plan;
        }
        plan.shown = budget - 1;
        plan.hidden = count - plan.shown;
        plan.rows = budget;
        return plan;
    }
};

/// Rows `compose` produces for `snapshot`, without composing them.
pub fn rowCount(snapshot: *const Snapshot, budget: u16) u16 {
    return Plan.build(snapshot, budget).rows;
}

pub fn compose(alloc: Allocator, snapshot: *const Snapshot, band_options: Options) !Rows {
    var out: Rows = .{ .turn_activity = snapshot.turnActivity() };
    errdefer out.deinit(alloc);
    if (band_options.width == 0) return out;
    var options = band_options;
    options.width = rowEdge(band_options.width);
    const plan = Plan.build(snapshot, @min(options.max_rows, max_rows));
    for (0..plan.shown) |index| {
        const item = snapshot.entry(index);
        out.clock_origin_ms = if (out.clock_origin_ms) |origin| @min(origin, item.startedMs()) else item.startedMs();
        var bytes: std.Io.Writer.Allocating = .init(alloc);
        defer bytes.deinit();
        var row = statusRow(&bytes.writer, options);
        try writeEntryRow(&row, item, options);
        try appendOwned(alloc, &out, &bytes);
        if ((plan.output_rows >> @intCast(index)) & 1 == 1) {
            row = statusRow(&bytes.writer, options);
            try row.appendRole(.border, output_rail);
            try row.appendEllipsized(.muted, item.subagent.status.output(), row.remaining());
            try appendOwned(alloc, &out, &bytes);
        }
    }
    if (plan.hidden > 0) {
        var bytes: std.Io.Writer.Allocating = .init(alloc);
        defer bytes.deinit();
        var row = statusRow(&bytes.writer, options);
        var more_buf: [64]u8 = undefined;
        var more: std.Io.Writer = .fixed(&more_buf);
        ui_text.format(&more, options.locale, .progress_more, .{plan.hidden}) catch {};
        // Queued children sort last, so name them when they all fold away.
        var queued: usize = 0;
        for (plan.shown..plan.shown + plan.hidden) |index| switch (snapshot.entry(index)) {
            .subagent => |agent| queued += @intFromBool(agent.status.phase == .queued),
            else => {},
        };
        if (queued > 0) more.print("{s}{d} {s}", .{ meta_separator, queued, i18n.tools.text(options.locale, .queued) }) catch {};
        try row.appendEllipsized(.muted, more.buffered(), row.remaining());
        try appendOwned(alloc, &out, &bytes);
    }
    return out;
}

fn appendOwned(alloc: Allocator, out: *Rows, bytes: *std.Io.Writer.Allocating) !void {
    const owned = try bytes.toOwnedSlice();
    errdefer alloc.free(owned);
    try out.lines.append(alloc, owned);
}

fn statusRow(writer: *std.Io.Writer, options: Options) paper.RowBuilder {
    var row: paper.RowBuilder = .init(writer, options.width);
    row.color = row.color and options.sample.color != .none;
    return row;
}

const Glyph = struct {
    text: []const u8,
    role: shared_theme.Role,
};

/// Band rows never animate: the turn status row above them is the screen's
/// single moving indicator and carries the only accent, so each row's glyph
/// stays secondary and changes only its text and clock.
const running_glyph: Glyph = .{ .text = shimmer_runtime.static_tool_glyph, .role = .secondary };

/// Up to five right-aligned meta segments, highest priority first; the
/// lowest drop first when the row is narrow.
const Meta = struct {
    bufs: [5][40]u8 = undefined,
    items: [5][]const u8 = undefined,
    len: usize = 0,

    fn add(self: *Meta, comptime fmt: []const u8, args: anytype) void {
        if (self.len == self.items.len) return;
        const text = std.fmt.bufPrint(&self.bufs[self.len], fmt, args) catch return;
        self.items[self.len] = text;
        self.len += 1;
    }

    fn addMessage(self: *Meta, locale: i18n.Locale, comptime catalog: type, comptime msg: catalog.Msg, args: anytype) void {
        if (self.len == self.items.len) return;
        var writer: std.Io.Writer = .fixed(&self.bufs[self.len]);
        catalog.format(&writer, locale, msg, args) catch return;
        self.items[self.len] = writer.buffered();
        self.len += 1;
    }

    fn cells(self: *const Meta, count: usize) usize {
        var total: usize = 0;
        for (self.items[0..count], 0..) |item, index| {
            if (index > 0) total += display_width.visibleWidth(meta_separator);
            total += display_width.visibleWidth(item);
        }
        return total;
    }
};

fn writeEntryRow(row: *paper.RowBuilder, item: Entry, options: Options) !void {
    var meta: Meta = .{};
    var elapsed_buf: [16]u8 = undefined;
    const elapsed = tool_presentation.formatSubagentElapsed(&elapsed_buf, @intCast(@max(options.now_ms - item.startedMs(), 0)));
    var head: []const u8 = "";
    var body: []const u8 = "";
    var glyph = running_glyph;
    switch (item) {
        .tool => |tool| {
            const phrase = std.mem.trim(u8, tool.phrase, " ");
            const split = std.mem.findScalar(u8, phrase, ' ');
            head = if (split) |at| phrase[0..at] else phrase;
            body = if (split) |at| std.mem.trimStart(u8, phrase[at + 1 ..], " ") else "";
            meta.add("{s}", .{elapsed});
        },
        .subagent => |agent| {
            const status = agent.status;
            head = status.name();
            body = status.activity();
            if (status.phase == .awaiting_approval) glyph = .{ .text = "!", .role = .warning };
            if (status.phase == .queued) {
                glyph = .{ .text = shimmer_runtime.static_thinking_glyph, .role = .muted };
                body = i18n.tools.text(options.locale, .queued);
            }
            meta.add("{s}", .{elapsed});
            if (status.steps > 0) meta.addMessage(options.locale, ui_text, .band_steps, .{ status.steps, if (options.locale != .en or status.steps == 1) "" else "s" });
            if (status.tokens) |tokens| {
                var count_buf: [16]u8 = undefined;
                meta.addMessage(options.locale, i18n.tools, .tokens, .{compactCount(&count_buf, tokens)});
            }
            if (status.cost_usd) |cost| {
                if (cost >= 0.01) meta.add("${d:.2}", .{cost}) else if (cost > 0) meta.add("<$0.01", .{});
            }
            if (status.failed_steps > 0) meta.add("{d} {s}", .{ status.failed_steps, i18n.ui_transcript.text(options.locale, .outcome_failed) });
        },
    }

    try row.appendRole(glyph.role, glyph.text);
    try row.inset(1);

    // Highest priority first: elapsed sits at index 0 and drops last.
    var meta_count = meta.len;
    // A tool's action and target read as one phrase ("Searching auth");
    // a name and its current action keep a wider gap.
    const gap: []const u8 = if (item == .tool) " " else "  ";
    var head_buf: [512]u8 = undefined;
    var safe_body_buf: [512]u8 = undefined;
    const safe_head = sanitize(&head_buf, head);
    const safe_body = sanitize(&safe_body_buf, body);
    var label_buf: [1026]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "{s}{s}{s}", .{ safe_head, if (safe_body.len > 0) gap else "", safe_body }) catch unreachable;
    const label_cells = display_width.visibleWidth(label);
    while (meta_count > 0) : (meta_count -= 1) {
        const reserve = meta.cells(meta_count) + 2;
        if (reserve + @min(label_cells, activity_status.protected_activity_cells - 2) <= row.remaining()) break;
    }
    const meta_cells = if (meta_count > 0) meta.cells(meta_count) else 0;
    const label_room = row.remaining() -| if (meta_count > 0) meta_cells + 2 else 0;

    // Fit the complete action once, rather than separately ellipsizing its
    // name and body. The only truncation marker belongs at the label's end.
    const truncated = label_cells > label_room;
    const shown = if (truncated)
        std.mem.trimEnd(u8, label[0..line_break.fit(label, label_room -| 1).end], " \t\r\n")
    else
        label;
    const head_end = @min(shown.len, safe_head.len);
    try row.appendRawStyle(paper.bold_style, shown[0..head_end]);
    try row.appendRole(.primary, shown[head_end..]);
    if (truncated and label_room > 0) try row.appendRole(.muted, "…");
    if (meta_count == 0) return;
    try row.padToColumn(options.width -| meta_cells);
    // Painted low priority first so elapsed stays rightmost.
    var index = meta_count;
    while (index > 0) {
        index -= 1;
        try row.appendRole(.muted, meta.items[index]);
        if (index > 0) try row.inset(meta_separator.len);
    }
}

/// `950`, `1.2k`, `34k`, `1.5M`.
fn compactCount(buf: []u8, value: u64) []const u8 {
    if (value < 1000) return std.fmt.bufPrint(buf, "{d}", .{value}) catch "";
    if (value < 10_000) return std.fmt.bufPrint(buf, "{d}.{d}k", .{ value / 1000, (value % 1000) / 100 }) catch "";
    if (value < 1_000_000) return std.fmt.bufPrint(buf, "{d}k", .{value / 1000}) catch "";
    return std.fmt.bufPrint(buf, "{d}.{d}M", .{ value / 1_000_000, (value % 1_000_000) / 100_000 }) catch "";
}

/// Drops escape sequences and replaces other controls with spaces so
/// projected text can never emit terminal commands.
fn sanitize(buf: []u8, raw: []const u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < raw.len and len < buf.len) {
        const byte = raw[index];
        if (byte == 0x1b) {
            index = @max(display_width.ansiSequenceEnd(raw, index), index + 1);
            continue;
        }
        if (byte < 0x20 or byte == 0x7f) {
            buf[len] = ' ';
            len += 1;
            index += 1;
            continue;
        }
        if (byte == 0xc2 and index + 1 < raw.len and raw[index + 1] >= 0x80 and raw[index + 1] <= 0x9f) {
            buf[len] = ' ';
            len += 1;
            index += 2;
            continue;
        }
        const rune_len = std.unicode.utf8ByteSequenceLength(byte) catch 1;
        const end = @min(index + rune_len, raw.len);
        if (len + (end - index) > buf.len) break;
        @memcpy(buf[len..][0 .. end - index], raw[index..end]);
        len += end - index;
        index = end;
    }
    return buf[0..len];
}

/// Projects the running tool calls and live subagents of `shell` (a
/// `TranscriptRuntime`) into a band snapshot. The first tool belongs to the
/// turn status row unless a code call already owns that row. Slices borrow
/// `scratch` and the shell until its next lifecycle mutation.
pub fn project(scratch: Allocator, shell: anytype) !Snapshot {
    const Shell = @TypeOf(shell.*);
    if (comptime !@hasField(Shell, "lifecycle_state")) return .{};
    var tools: std.ArrayList(ToolEntry) = .empty;
    var subagents: std.ArrayList(SubagentEntry) = .empty;
    var child_waits: std.ArrayList(ToolEntry) = .empty;
    var iterator = shell.lifecycle_state.records.valueIterator();
    while (iterator.next()) |record| {
        // Provisional calls are announced but not started; terminal ones settled.
        if (record.phase != .authoritative or record.activity_kind == .ask) continue;
        // Code actions show their running calls inside their own block.
        if (shell.isCodeActionEntry(record.entry_id)) continue;
        const detail = shell.toolDetailForEntry(record.entry_id);
        const started_ms = if (detail) |value| value.created_at_ms else 0;
        if (shell.liveSubagentStatus(record.entry_id)) |status| {
            // A finished child waits only for its batch to settle.
            if (status.phase == .finished) continue;
            try subagents.append(scratch, .{ .status = status, .started_ms = started_ms, .order = record.entry_id });
            continue;
        }
        const raw = shell.toolStatusEntryLabel(record.entry_id) orelse continue;
        const plain = try tool_group_projection.plainStatusPhrase(scratch, raw) orelse
            (record.tool_name orelse continue);
        const phrase = try tool_group_projection.reprojectTruncatedCommandPhrase(scratch, plain, detail) orelse plain;
        const entry: ToolEntry = .{ .phrase = phrase, .started_ms = started_ms, .order = record.entry_id };
        const waits_on_children = if (detail) |value| blk: {
            const loaded_args = try value.loadArguments(scratch);
            defer if (loaded_args) |args| args.deinit(scratch);
            break :blk try isChildWait(scratch, value.tool_name, if (loaded_args) |args| args.bytes else null);
        } else false;
        try (if (waits_on_children) &child_waits else &tools).append(scratch, entry);
    }
    // Transcript order is stable across frames, so rows never trade places.
    inline for (.{ &tools, &child_waits }) |list| std.mem.sort(ToolEntry, list.items, {}, struct {
        fn lessThan(_: void, a: ToolEntry, b: ToolEntry) bool {
            return a.order < b.order;
        }
    }.lessThan);
    // Running children first, then queued ones; each group in stable order.
    std.mem.sort(SubagentEntry, subagents.items, {}, struct {
        fn lessThan(_: void, a: SubagentEntry, b: SubagentEntry) bool {
            const a_queued = a.status.phase == .queued;
            const b_queued = b.status.phase == .queued;
            if (a_queued != b_queued) return b_queued;
            return a.order < b.order;
        }
    }.lessThan);
    return .{ .tools = tools.items, .child_waits = child_waits.items, .subagents = subagents.items };
}

/// A `subagent` call whose action is `wait`: it only waits on children.
/// Every other action (`snapshot`, `publish`, `cancel`, …) is work of its
/// own and keeps its tool row.
fn isChildWait(scratch: Allocator, tool_name: []const u8, arguments_json: ?[]const u8) Allocator.Error!bool {
    if (!std.mem.eql(u8, tool_name, "subagent")) return false;
    const json = arguments_json orelse return false;
    const outer = std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    if (outer != .object) return false;
    const request = outer.object.get("request") orelse outer;
    if (request != .object) return false;
    const action = request.object.get("action") orelse return false;
    return action == .string and std.mem.eql(u8, action.string, "wait");
}

fn testStatus(name: []const u8, activity: []const u8, output: []const u8) types.SubagentLiveStatus {
    var status: types.SubagentLiveStatus = .{ .phase = .running, .steps = 3, .tokens = 1_234, .cost_usd = 0.02 };
    @memcpy(status.name_buf[0..name.len], name);
    status.name_len = @intCast(name.len);
    @memcpy(status.activity_buf[0..activity.len], activity);
    status.activity_len = @intCast(activity.len);
    @memcpy(status.output_buf[0..output.len], output);
    status.output_len = @intCast(output.len);
    return status;
}

fn expectRow(rows: *const Rows, index: usize, expected: []const u8) !void {
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, rows.lines.items[index], " "));
}

test "narrow rows drop meta before the label and clip CJK at whole cells" {
    const alloc = std.testing.allocator;
    const agent = testStatus("审阅者", "正在读取一个非常长的文件名称用于测试截断", "检查令牌过期路径并给出最终的审阅结论");
    const snapshot: Snapshot = .{ .subagents = &.{.{ .status = &agent, .started_ms = 0 }} };
    var rows = try compose(alloc, &snapshot, .{ .width = 30, .now_ms = 5_000, .locale = .zh, .sample = .{ .level = .off, .color = .none } });
    defer rows.deinit(alloc);
    for (rows.lines.items) |line| try std.testing.expect(display_width.visibleWidth(line) <= 30);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[0], "审阅者") != null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[0], "0:05") != null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[0], "$") == null);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, rows.lines.items[1], " "), "…"));
}

test "band overflow folds background work after current turn entries" {
    const alloc = std.testing.allocator;
    const reviewer = testStatus("reviewer", "Reading token.zig", "Checking the token expiry path.");
    const snapshot: Snapshot = .{
        .tools = &.{
            .{ .phrase = "Reading a.zig", .started_ms = 0 },
            .{ .phrase = "Searching auth", .started_ms = 0 },
            .{ .phrase = "Running zig build", .started_ms = 0 },
            .{ .phrase = "Editing main.zig", .started_ms = 0 },
        },
        .subagents = &.{.{ .status = &reviewer, .started_ms = 0 }},
    };
    var capped = try compose(alloc, &snapshot, .{ .width = 100, .now_ms = 0, .max_rows = 4, .sample = .{ .level = .off, .color = .none } });
    defer capped.deinit(alloc);
    try expectRow(&capped, capped.lines.items.len - 1, "… +2 more");
}

test "every live entity gets a row before any answer row" {
    const alloc = std.testing.allocator;
    const names = [_][]const u8{ "alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf" };
    var statuses: [names.len]types.SubagentLiveStatus = undefined;
    var entries: [names.len]SubagentEntry = undefined;
    for (names, &statuses, &entries, 0..) |name, *status, *entry, index| {
        status.* = testStatus(name, "Running checks", "Checking the module before the build runs.");
        entry.* = .{ .status = status, .started_ms = 0, .order = @intCast(index) };
    }
    // Seven children: five entity rows and `… +2 more`, no answer rows.
    const seven: Snapshot = .{ .subagents = &entries };
    try std.testing.expectEqual(@as(u16, 6), rowCount(&seven, max_rows));
    var crowded = try compose(alloc, &seven, .{ .width = 80, .now_ms = 0, .sample = .{ .level = .off, .color = .none } });
    defer crowded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 6), crowded.lines.items.len);
    for (crowded.lines.items[0..5], names[0..5]) |line, name| try std.testing.expect(std.mem.startsWith(u8, line, "▸ ") and std.mem.find(u8, line, name) != null);
    try expectRow(&crowded, 5, "… +2 more");
    for (crowded.lines.items) |line| try std.testing.expect(!std.mem.startsWith(u8, line, output_rail));

    // Two children: each keeps its answer row.
    const two: Snapshot = .{ .subagents = entries[0..2] };
    try std.testing.expectEqual(@as(u16, 4), rowCount(&two, max_rows));
    var roomy = try compose(alloc, &two, .{ .width = 80, .now_ms = 0, .sample = .{ .level = .off, .color = .none } });
    defer roomy.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 4), roomy.lines.items.len);
    try std.testing.expect(std.mem.find(u8, roomy.lines.items[0], "alpha") != null);
    try expectRow(&roomy, 1, "│ └ Checking the module before the build runs.");
    try std.testing.expect(std.mem.find(u8, roomy.lines.items[2], "bravo") != null);
    try expectRow(&roomy, 3, "│ └ Checking the module before the build runs.");
}

test "metadata band drops cost then tokens then steps then elapsed whole" {
    const alloc = std.testing.allocator;
    const status = testStatus("reviewer", "Reading a-very-long-file-name-for-the-boundary-test.zig", "");
    const snapshot: Snapshot = .{ .subagents = &.{.{ .status = &status, .started_ms = 0 }} };
    const values = [_][]const u8{ "0:11", "3 steps", "1.2k tokens", "$0.02" };
    var width: usize = activity_status.protected_activity_cells;
    for (values) |value| width += meta_separator.len + display_width.visibleWidth(value);
    var index = values.len;
    while (index > 0) {
        index -= 1;
        var exact = try compose(alloc, &snapshot, .{ .width = @intCast(width), .now_ms = 11_000, .sample = .{ .level = .off, .color = .none } });
        defer exact.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, exact.lines.items[0], values[index]) != null);
        var narrow = try compose(alloc, &snapshot, .{ .width = @intCast(width - 1), .now_ms = 11_000, .sample = .{ .level = .off, .color = .none } });
        defer narrow.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, narrow.lines.items[0], values[index]) == null);
        width -= meta_separator.len + display_width.visibleWidth(values[index]);
    }
}

test "the turn row takes the first running tool and the band lists only further work" {
    const alloc = std.testing.allocator;
    const off: motion.Sample = .{ .level = .off, .color = .none };
    const one: Snapshot = .{ .tools = &.{.{ .phrase = "Running sleep 4", .started_ms = 0 }}, .turn_row_owns_first_tool = true };
    try std.testing.expectEqual(@as(u16, 0), rowCount(&one, max_rows));
    var lone = try compose(alloc, &one, .{ .width = 120, .now_ms = 1_000, .sample = off });
    defer lone.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), lone.lines.items.len);
    try std.testing.expectEqualStrings("Running sleep 4", lone.turn_activity.?.tool);

    // A second tool adds exactly one row; the row count never jumps by two.
    const two: Snapshot = .{ .tools = &.{
        .{ .phrase = "Running sleep 4", .started_ms = 0 },
        .{ .phrase = "Running sleep 5", .started_ms = 0 },
    }, .turn_row_owns_first_tool = true };
    var pair = try compose(alloc, &two, .{ .width = 120, .now_ms = 1_000, .sample = off });
    defer pair.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), pair.lines.items.len);
    try std.testing.expect(std.mem.startsWith(u8, pair.lines.items[0], "▸ Running sleep 5"));

    // Waiting on listed children names the wait, not the control call.
    const wait_call = [_]ToolEntry{.{ .phrase = "subagent wait", .started_ms = 0 }};
    const agent = testStatus("agent 1", "Reading retry.zig", "");
    const waiting: Snapshot = .{ .subagents = &.{.{ .status = &agent, .started_ms = 0 }}, .child_waits = &wait_call, .turn_row_owns_first_tool = true };
    var rows = try compose(alloc, &waiting, .{ .width = 120, .now_ms = 1_000, .sample = off });
    defer rows.deinit(alloc);
    try std.testing.expect(rows.turn_activity.? == .waiting_for_agents);
    try std.testing.expectEqual(@as(usize, 1), rows.lines.items.len);
    try std.testing.expect(std.mem.startsWith(u8, rows.lines.items[0], "▸ agent 1"));
    // With no child listed, the wait call reads as an ordinary tool.
    const unlisted: Snapshot = .{ .child_waits = &wait_call, .turn_row_owns_first_tool = true };
    try std.testing.expectEqualStrings("subagent wait", unlisted.turnActivity().?.tool);
}

test "a wait on listed children is named on the turn row while tools keep their band rows" {
    const alloc = std.testing.allocator;
    const off: motion.Sample = .{ .level = .off, .color = .none };
    const wait_call = [_]ToolEntry{.{ .phrase = "subagent wait", .started_ms = 0 }};
    const agent = testStatus("agent 1", "Reading retry.zig", "");
    const waiting: Snapshot = .{ .subagents = &.{.{ .status = &agent, .started_ms = 0 }}, .child_waits = &wait_call };
    var rows = try compose(alloc, &waiting, .{ .width = 120, .now_ms = 1_000, .sample = off });
    defer rows.deinit(alloc);
    try std.testing.expect(rows.turn_activity.? == .waiting_for_agents);
    try std.testing.expectEqual(@as(usize, 1), rows.lines.items.len);
    try std.testing.expect(std.mem.startsWith(u8, rows.lines.items[0], "▸ agent 1"));

    // A running tool keeps its band row and the turn row keeps its phase.
    const busy: Snapshot = .{ .tools = &.{.{ .phrase = "Running sleep 4", .started_ms = 0 }} };
    var band = try compose(alloc, &busy, .{ .width = 120, .now_ms = 1_000, .sample = off });
    defer band.deinit(alloc);
    try std.testing.expect(band.turn_activity == null);
    try std.testing.expectEqual(@as(usize, 1), band.lines.items.len);
    try std.testing.expect(std.mem.startsWith(u8, band.lines.items[0], "▸ Running sleep 4"));
}

test "a running subagent call other than wait keeps its own row while a child is listed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const agent = testStatus("agent 1", "Reading retry.zig", "");
    const Record = struct { phase: enum { authoritative, provisional }, activity_kind: types.ToolActivityKind, entry_id: u32, tool_name: ?[]const u8 };
    const Detail = @import("../render_engine/transcript_blocks.zig").ToolDetailRecord;
    const FakeShell = struct {
        lifecycle_state: struct {
            records: std.AutoHashMapUnmanaged(u32, Record) = .empty,
        } = .{},
        details: []const Detail,
        labels: []const []const u8,
        agent: *const types.SubagentLiveStatus,

        fn isCodeActionEntry(_: *const @This(), _: u32) bool {
            return false;
        }
        fn toolDetailForEntry(self: *const @This(), entry_id: u32) ?*const Detail {
            return if (entry_id > 0) &self.details[entry_id - 1] else null;
        }
        fn liveSubagentStatus(self: *const @This(), entry_id: u32) ?*const types.SubagentLiveStatus {
            return if (entry_id == 0) self.agent else null;
        }
        fn toolStatusEntryLabel(self: *const @This(), entry_id: u32) ?[]const u8 {
            return self.labels[entry_id - 1];
        }
    };
    // Child 0 runs; call 1 publishes a snapshot, call 2 waits.
    const details = [_]Detail{
        .{ .entry_id = 1, .tool_name = @constCast("subagent"), .arguments_json = @constCast("{\"request\":{\"action\":\"publish\",\"asset\":\"report\",\"snapshot\":\"s1\"}}") },
        .{ .entry_id = 2, .tool_name = @constCast("subagent"), .arguments_json = @constCast("{\"request\":{\"action\":\"wait\"}}") },
    };
    var shell: FakeShell = .{ .details = &details, .labels = &.{ "subagent publish report", "subagent wait" }, .agent = &agent };
    for ([_]u32{ 0, 1, 2 }) |entry_id| try shell.lifecycle_state.records.put(scratch, entry_id, .{ .phase = .authoritative, .activity_kind = .subagent, .entry_id = entry_id, .tool_name = "subagent" });
    const snapshot = try project(scratch, &shell);
    try std.testing.expectEqual(@as(usize, 1), snapshot.tools.len);
    try std.testing.expectEqual(@as(usize, 1), snapshot.child_waits.len);
    try std.testing.expectEqualStrings("subagent publish report", snapshot.tools[0].phrase);
}

test "running command band reclips the stored command at the live width" {
    const alloc = std.testing.allocator;
    const Runtime = @import("../transcript/runtime.zig").TranscriptRuntime;
    var shell: Runtime = .{ .stdout_file = std.Io.File.stdout() };
    defer shell.deinit(alloc);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const command = "printf '" ++ ("x" ** 60) ++ "' && sleep 4 && printf '" ++ ("y" ** 60) ++ "'";
    const id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "cmd-live" };
    _ = try shell.applyToolLifecycle(alloc, .{ .authoritative_started = .{
        .id = id,
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
        .arguments_json = "{}",
    } });
    try shell.setToolCommandMetadata(alloc, id, command, "Ran");
    _ = try shell.applyToolLifecycle(alloc, .{ .progress = .{ .id = id, .text = "● Running " ++ command[0..117] ++ "..." } });

    const snapshot = try project(arena.allocator(), &shell);
    try std.testing.expectEqual(@as(usize, 1), snapshot.tools.len);
    try std.testing.expectEqualStrings("Running " ++ command, snapshot.tools[0].phrase);
    for ([_]u16{ 50, 90 }) |cols| {
        var band = try compose(alloc, &snapshot, .{ .width = cols, .now_ms = 1000, .sample = .{ .level = .off, .color = .none } });
        defer band.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), band.lines.items.len);
        const row = band.lines.items[0];
        // The quoted argument is a single display word. At 50 columns it
        // drops whole; at 90 it fits even with the right-aligned clock.
        const prefix = if (cols == 50) "▸ Running printf…" else "▸ Running printf '" ++ ("x" ** 60) ++ "'";
        try std.testing.expect(std.mem.startsWith(u8, row, prefix));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, row, "…"));
        try std.testing.expect(display_width.visibleWidth(row) <= cols);
    }
}

test "band elapsed ends at the readable measure on wide terminals and drops whole when narrow" {
    const alloc = std.testing.allocator;
    const snapshot: Snapshot = .{ .tools = &.{.{ .phrase = "Running sleep 5; echo b", .started_ms = 0 }} };
    const edge = assistant_wrap.readable_measure_cells + 2;
    for ([_]u16{ 200, 120, @intCast(edge), 60, 30, 24 }) |cols| {
        var rows = try compose(alloc, &snapshot, .{ .width = cols, .now_ms = 2_000, .sample = .{ .level = .off, .color = .none } });
        defer rows.deinit(alloc);
        const row = std.mem.trimEnd(u8, rows.lines.items[0], " ");
        try std.testing.expect(display_width.visibleWidth(rows.lines.items[0]) <= @min(cols, edge));
        if (std.mem.endsWith(u8, row, "0:02")) {
            try std.testing.expectEqual(@min(@as(usize, cols), edge), display_width.visibleWidth(row));
        } else {
            try std.testing.expect(std.mem.find(u8, row, "0:0") == null);
        }
    }
}
