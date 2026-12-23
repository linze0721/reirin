//! Persistent per-session Prototype Whiteboard state:
//! Device Artboard (Desktop/Mobile), spatial UI regions that evolve from
//! rough wireframe boxes into realized high-fidelity UI components, freehand
//! pen strokes/annotations, laser pointer + temporal voice binding, animated
//! Agent virtual cursor, atomic undo/redo, and Prototype Engineering Brief.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_boxes: usize = 128;
pub const max_edges: usize = 256;
pub const max_strokes: usize = 256;
pub const max_stroke_points: usize = 512;
pub const max_transcript: usize = 512;
pub const max_undo_depth: usize = 32;
pub const default_desktop_w: f32 = 1120.0;
pub const default_desktop_h: f32 = 680.0;
pub const default_mobile_w: f32 = 390.0;
pub const default_mobile_h: f32 = 760.0;

pub const ArtboardPreset = enum {
    desktop,
    mobile,

    pub fn parse(raw: []const u8) ArtboardPreset {
        return std.meta.stringToEnum(ArtboardPreset, raw) orelse .desktop;
    }

    pub fn defaultSize(self: ArtboardPreset) [2]f32 {
        return switch (self) {
            .desktop => .{ default_desktop_w, default_desktop_h },
            .mobile => .{ default_mobile_w, default_mobile_h },
        };
    }
};

pub const BoardMode = enum {
    sketch,
    prototype,

    pub fn parse(raw: []const u8) BoardMode {
        return std.meta.stringToEnum(BoardMode, raw) orelse .sketch;
    }
};

pub const Artboard = struct {
    preset: ArtboardPreset = .desktop,
    width: f32 = default_desktop_w,
    height: f32 = default_desktop_h,
    route: []u8 = &.{},
    mode: BoardMode = .sketch,
    show_annotations: bool = true,

    pub fn deinit(self: *Artboard, alloc: Allocator) void {
        if (self.route.len > 0) alloc.free(self.route);
        self.* = .{};
    }

    pub fn routeText(self: *const Artboard) []const u8 {
        return if (self.route.len > 0) self.route else "app / prototype";
    }

    pub fn setRoute(self: *Artboard, alloc: Allocator, text: []const u8) !void {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const dup: []u8 = if (trimmed.len > 0) try alloc.dupe(u8, trimmed) else &.{};
        if (self.route.len > 0) alloc.free(self.route);
        self.route = dup;
    }
};

pub const Fidelity = enum {
    wireframe,
    realized,

    pub fn parse(raw: []const u8) Fidelity {
        return std.meta.stringToEnum(Fidelity, raw) orelse .wireframe;
    }
};

/// UI prototype component archetypes rendered inside regions on the Artboard.
pub const UiKind = enum {
    wireframe,
    navbar,
    sidebar,
    hero,
    kpi_row,
    card_grid,
    chart,
    form,
    table,
    chat,
    modal,
    custom,

    pub fn parse(raw: []const u8) UiKind {
        return std.meta.stringToEnum(UiKind, raw) orelse .wireframe;
    }
};

pub const Owner = enum {
    user,
    agent,

    pub fn parse(raw: []const u8) Owner {
        return std.meta.stringToEnum(Owner, raw) orelse .user;
    }
};

pub const PointerTool = enum {
    select,
    box,
    pen,
    laser,

    pub fn parse(raw: []const u8) PointerTool {
        return std.meta.stringToEnum(PointerTool, raw) orelse .select;
    }
};

pub const AgentStatus = enum {
    idle,
    thinking,
    drawing,

    pub fn parse(raw: []const u8) AgentStatus {
        return std.meta.stringToEnum(AgentStatus, raw) orelse .idle;
    }
};

pub const VoiceNote = struct {
    id: []u8,
    text: []u8,
    at_ms: i64,

    pub fn deinit(self: *VoiceNote, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.text);
        self.* = undefined;
    }
};

pub const Box = struct {
    id: []u8,
    num: u32,
    parent_id: ?[]u8 = null,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    title: []u8,
    fidelity: Fidelity = .wireframe,
    ui_kind: UiKind = .wireframe,
    /// Structured JSON props for the realized UI component (items, cards, metrics, series, fields, rows, etc.).
    ui_spec_json: []u8,
    notes: []u8,
    pinned: bool = false,
    owner: Owner = .user,
    voice_notes: std.ArrayList(VoiceNote) = .empty,

    pub fn deinit(self: *Box, alloc: Allocator) void {
        alloc.free(self.id);
        if (self.parent_id) |p| alloc.free(p);
        alloc.free(self.title);
        alloc.free(self.ui_spec_json);
        alloc.free(self.notes);
        for (self.voice_notes.items) |*vn| vn.deinit(alloc);
        self.voice_notes.deinit(alloc);
        self.* = undefined;
    }

    pub fn center(self: *const Box) [2]f32 {
        return .{ self.x + self.w * 0.5, self.y + self.h * 0.5 };
    }

    pub fn contains(self: *const Box, px: f32, py: f32) bool {
        return px >= self.x and px <= self.x + self.w and py >= self.y and py <= self.y + self.h;
    }

    pub fn area(self: *const Box) f32 {
        return self.w * self.h;
    }
};

pub const Stroke = struct {
    id: []u8,
    color: []u8,
    width: f32 = 2.5,
    owner: Owner = .user,
    bound_box_id: ?[]u8 = null,
    points: [][2]f32,

    pub fn deinit(self: *Stroke, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.color);
        if (self.bound_box_id) |b| alloc.free(b);
        alloc.free(self.points);
        self.* = undefined;
    }

    pub fn centroid(self: *const Stroke) [2]f32 {
        if (self.points.len == 0) return .{ 0, 0 };
        var sx: f32 = 0;
        var sy: f32 = 0;
        for (self.points) |pt| {
            sx += pt[0];
            sy += pt[1];
        }
        const n: f32 = @floatFromInt(self.points.len);
        return .{ sx / n, sy / n };
    }
};

pub const Edge = struct {
    id: []u8,
    from_id: []u8,
    to_id: []u8,
    label: []u8,

    pub fn deinit(self: *Edge, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.from_id);
        alloc.free(self.to_id);
        alloc.free(self.label);
        self.* = undefined;
    }
};

pub const PointerState = struct {
    x: f32 = 0,
    y: f32 = 0,
    active: bool = false,
    tool: PointerTool = .select,
    target_box_id: ?[]u8 = null,
    updated_ms: i64 = 0,

    pub fn deinit(self: *PointerState, alloc: Allocator) void {
        if (self.target_box_id) |id| alloc.free(id);
        self.* = .{};
    }
};

pub const AgentCursorState = struct {
    x: f32 = 240,
    y: f32 = 160,
    target_x: f32 = 240,
    target_y: f32 = 160,
    visible: bool = false,
    status: AgentStatus = .idle,
    label: []u8 = &.{},
    active_box_id: ?[]u8 = null,
    updated_ms: i64 = 0,

    pub fn deinit(self: *AgentCursorState, alloc: Allocator) void {
        if (self.label.len > 0) alloc.free(self.label);
        if (self.active_box_id) |id| alloc.free(id);
        self.* = .{};
    }

    pub fn setLabel(self: *AgentCursorState, alloc: Allocator, text: []const u8) !void {
        const dup: []u8 = if (text.len > 0) try alloc.dupe(u8, text) else &.{};
        if (self.label.len > 0) alloc.free(self.label);
        self.label = dup;
    }

    pub fn setActiveBox(self: *AgentCursorState, alloc: Allocator, box_id: ?[]const u8) !void {
        const dup = if (box_id) |id| if (id.len > 0) try alloc.dupe(u8, id) else null else null;
        if (self.active_box_id) |old| alloc.free(old);
        self.active_box_id = dup;
    }
};

pub const TranscriptSegment = struct {
    id: []u8,
    text: []u8,
    raw_text: ?[]u8 = null,
    started_ms: i64 = 0,
    ended_ms: i64 = 0,
    bound_box_id: ?[]u8 = null,
    pointer_x: ?f32 = null,
    pointer_y: ?f32 = null,

    pub fn deinit(self: *TranscriptSegment, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.text);
        if (self.raw_text) |r| alloc.free(r);
        if (self.bound_box_id) |b| alloc.free(b);
        self.* = undefined;
    }
};

pub const ApplyStats = struct {
    applied: usize = 0,
    skipped_pinned: usize = 0,
    last_box_center: ?[2]f32 = null,
    last_box_id: ?[]const u8 = null,
};

pub const WhiteboardStore = struct {
    alloc: Allocator,
    rev: u64 = 0,
    next_num: u32 = 1,
    next_edge_seq: u32 = 1,
    next_stroke_seq: u32 = 1,
    next_voice_seq: u32 = 1,
    title: []u8 = &.{},
    artboard: Artboard = .{},
    boxes: std.ArrayList(Box) = .empty,
    strokes: std.ArrayList(Stroke) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    user_pointer: PointerState = .{},
    agent_cursor: AgentCursorState = .{},
    transcript: std.ArrayList(TranscriptSegment) = .empty,
    last_reply: []u8 = &.{},
    asr_url_override: ?[]u8 = null,
    undo_stack: std.ArrayList([]u8) = .empty,
    redo_stack: std.ArrayList([]u8) = .empty,

    pub fn init(alloc: Allocator) WhiteboardStore {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *WhiteboardStore) void {
        self.clearGeometry();
        self.artboard.deinit(self.alloc);
        if (self.title.len > 0) self.alloc.free(self.title);
        if (self.last_reply.len > 0) self.alloc.free(self.last_reply);
        if (self.asr_url_override) |u| self.alloc.free(u);
        self.user_pointer.deinit(self.alloc);
        self.agent_cursor.deinit(self.alloc);
        for (self.transcript.items) |*seg| seg.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        for (self.undo_stack.items) |snap| self.alloc.free(snap);
        self.undo_stack.deinit(self.alloc);
        for (self.redo_stack.items) |snap| self.alloc.free(snap);
        self.redo_stack.deinit(self.alloc);
        self.* = .{ .alloc = self.alloc };
    }

    fn clearGeometry(self: *WhiteboardStore) void {
        for (self.boxes.items) |*b| b.deinit(self.alloc);
        self.boxes.deinit(self.alloc);
        self.boxes = .empty;
        for (self.strokes.items) |*st| st.deinit(self.alloc);
        self.strokes.deinit(self.alloc);
        self.strokes = .empty;
        for (self.edges.items) |*e| e.deinit(self.alloc);
        self.edges.deinit(self.alloc);
        self.edges = .empty;
    }

    pub fn titleText(self: *const WhiteboardStore) []const u8 {
        return if (self.title.len > 0) self.title else "Prototype";
    }

    pub fn setTitle(self: *WhiteboardStore, title: []const u8) !void {
        const trimmed = std.mem.trim(u8, title, " \t\r\n");
        const dup: []u8 = if (trimmed.len > 0) try self.alloc.dupe(u8, trimmed) else &.{};
        if (self.title.len > 0) self.alloc.free(self.title);
        self.title = dup;
    }

    pub fn setLastReply(self: *WhiteboardStore, text: []const u8) !void {
        const dup: []u8 = if (text.len > 0) try self.alloc.dupe(u8, text) else &.{};
        if (self.last_reply.len > 0) self.alloc.free(self.last_reply);
        self.last_reply = dup;
    }

    pub fn setAsrUrlOverride(self: *WhiteboardStore, url: ?[]const u8) !void {
        const dup = if (url) |raw| blk: {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            break :blk if (trimmed.len > 0) try self.alloc.dupe(u8, trimmed) else null;
        } else null;
        if (self.asr_url_override) |old| self.alloc.free(old);
        self.asr_url_override = dup;
    }

    pub fn findBoxIndex(self: *const WhiteboardStore, id: []const u8) ?usize {
        for (self.boxes.items, 0..) |b, i| {
            if (std.mem.eql(u8, b.id, id)) return i;
        }
        return null;
    }

    pub fn findBox(self: *const WhiteboardStore, id: []const u8) ?*const Box {
        const idx = self.findBoxIndex(id) orelse return null;
        return &self.boxes.items[idx];
    }

    pub fn findBoxMut(self: *WhiteboardStore, id: []const u8) ?*Box {
        const idx = self.findBoxIndex(id) orelse return null;
        return &self.boxes.items[idx];
    }

    /// Hit-test returns the smallest box containing (px, py) so nested regions win.
    pub fn hitTestBox(self: *const WhiteboardStore, px: f32, py: f32) ?*const Box {
        var best: ?*const Box = null;
        for (self.boxes.items) |*b| {
            if (!b.contains(px, py)) continue;
            if (best == null or b.area() <= best.?.area()) {
                best = b;
            }
        }
        return best;
    }

    fn inferParentId(self: *const WhiteboardStore, child_id: []const u8, x: f32, y: f32, w: f32, h: f32) ?[]const u8 {
        var best: ?*const Box = null;
        const child_area = w * h;
        for (self.boxes.items) |*cand| {
            if (std.mem.eql(u8, cand.id, child_id)) continue;
            if (cand.area() <= child_area) continue;
            if (x >= cand.x and y >= cand.y and x + w <= cand.x + cand.w and y + h <= cand.y + cand.h) {
                if (best == null or cand.area() < best.?.area()) best = cand;
            }
        }
        return if (best) |p| p.id else null;
    }

    fn pushUndoSnapshot(self: *WhiteboardStore) !void {
        const snap = try self.exportGeometrySnapshotJson(self.alloc);
        errdefer self.alloc.free(snap);
        if (self.undo_stack.items.len >= max_undo_depth) {
            self.alloc.free(self.undo_stack.orderedRemove(0));
        }
        try self.undo_stack.append(self.alloc, snap);
        for (self.redo_stack.items) |r| self.alloc.free(r);
        self.redo_stack.clearRetainingCapacity();
    }

    pub fn undo(self: *WhiteboardStore) !bool {
        if (self.undo_stack.items.len == 0) return false;
        const current = try self.exportGeometrySnapshotJson(self.alloc);
        errdefer self.alloc.free(current);
        const prev = self.undo_stack.pop().?;
        defer self.alloc.free(prev);
        try self.importGeometrySnapshotJson(prev);
        try self.redo_stack.append(self.alloc, current);
        self.rev +%= 1;
        return true;
    }

    pub fn redo(self: *WhiteboardStore) !bool {
        if (self.redo_stack.items.len == 0) return false;
        const current = try self.exportGeometrySnapshotJson(self.alloc);
        errdefer self.alloc.free(current);
        const next = self.redo_stack.pop().?;
        defer self.alloc.free(next);
        try self.importGeometrySnapshotJson(next);
        try self.undo_stack.append(self.alloc, current);
        self.rev +%= 1;
        return true;
    }

    /// Apply a batch of JSON operations as a single atomic undo step.
    pub fn applyOps(self: *WhiteboardStore, ops: []const std.json.Value, actor: Owner, now_ms: i64) !ApplyStats {
        var stats: ApplyStats = .{};
        if (ops.len == 0) return stats;

        var needs_undo = false;
        for (ops) |op| {
            if (op != .object) continue;
            const kind = strField(op, "op") orelse continue;
            if (!std.mem.eql(u8, kind, "pointer_ping") and
                !std.mem.eql(u8, kind, "agent_cursor") and
                !std.mem.eql(u8, kind, "undo") and
                !std.mem.eql(u8, kind, "redo") and
                !std.mem.eql(u8, kind, "set_asr_url") and
                !std.mem.eql(u8, kind, "set_artboard"))
            {
                needs_undo = true;
                break;
            }
        }
        if (needs_undo) try self.pushUndoSnapshot();

        for (ops) |op| {
            if (op != .object) continue;
            const kind = strField(op, "op") orelse continue;
            if (std.mem.eql(u8, kind, "set_title")) {
                if (strField(op, "title")) |t| {
                    try self.setTitle(t);
                    stats.applied += 1;
                }
            } else if (std.mem.eql(u8, kind, "set_artboard")) {
                if (strField(op, "preset")) |pr| {
                    self.artboard.preset = ArtboardPreset.parse(pr);
                    const sz = self.artboard.preset.defaultSize();
                    self.artboard.width = numField(op, "width") orelse sz[0];
                    self.artboard.height = numField(op, "height") orelse sz[1];
                } else {
                    if (numField(op, "width")) |w| self.artboard.width = std.math.clamp(w, 320.0, 1920.0);
                    if (numField(op, "height")) |h| self.artboard.height = std.math.clamp(h, 400.0, 1400.0);
                }
                if (strField(op, "route")) |r| try self.artboard.setRoute(self.alloc, r);
                if (strField(op, "mode")) |m| self.artboard.mode = BoardMode.parse(m);
                if (boolField(op, "show_annotations")) |sa| self.artboard.show_annotations = sa;
                stats.applied += 1;
            } else if (std.mem.eql(u8, kind, "upsert_box")) {
                try self.applyUpsertBox(op, actor, &stats);
            } else if (std.mem.eql(u8, kind, "move_box")) {
                try self.applyMoveBox(op, actor, &stats);
            } else if (std.mem.eql(u8, kind, "delete_box") or std.mem.eql(u8, kind, "delete")) {
                try self.applyDeleteBox(op, actor, &stats);
            } else if (std.mem.eql(u8, kind, "pin_box")) {
                const id = strField(op, "id") orelse continue;
                if (self.findBoxMut(id)) |b| {
                    b.pinned = boolField(op, "pinned") orelse !b.pinned;
                    stats.applied += 1;
                    stats.last_box_center = b.center();
                    stats.last_box_id = b.id;
                }
            } else if (std.mem.eql(u8, kind, "add_stroke")) {
                try self.applyAddStroke(op, actor, &stats);
            } else if (std.mem.eql(u8, kind, "clear_strokes")) {
                for (self.strokes.items) |*st| st.deinit(self.alloc);
                self.strokes.clearRetainingCapacity();
                stats.applied += 1;
            } else if (std.mem.eql(u8, kind, "upsert_edge") or std.mem.eql(u8, kind, "connect")) {
                try self.applyUpsertEdge(op, &stats);
            } else if (std.mem.eql(u8, kind, "delete_edge")) {
                const id = strField(op, "id") orelse continue;
                if (self.deleteEdgeById(id)) stats.applied += 1;
            } else if (std.mem.eql(u8, kind, "pointer_ping")) {
                const px = numField(op, "x") orelse self.user_pointer.x;
                const py = numField(op, "y") orelse self.user_pointer.y;
                self.user_pointer.x = px;
                self.user_pointer.y = py;
                self.user_pointer.active = boolField(op, "active") orelse true;
                if (strField(op, "tool")) |tool| self.user_pointer.tool = PointerTool.parse(tool);
                self.user_pointer.updated_ms = intField(op, "now_ms") orelse now_ms;
                const hit_id: ?[]const u8 = if (strField(op, "target_box_id")) |tid|
                    (if (tid.len > 0) tid else null)
                else if (self.hitTestBox(px, py)) |hit|
                    hit.id
                else
                    null;
                const dup = if (hit_id) |hid| try self.alloc.dupe(u8, hid) else null;
                if (self.user_pointer.target_box_id) |old| self.alloc.free(old);
                self.user_pointer.target_box_id = dup;
                stats.applied += 1;
            } else if (std.mem.eql(u8, kind, "agent_cursor")) {
                if (numField(op, "x")) |x| self.agent_cursor.x = x;
                if (numField(op, "y")) |y| self.agent_cursor.y = y;
                if (numField(op, "target_x")) |tx| self.agent_cursor.target_x = tx;
                if (numField(op, "target_y")) |ty| self.agent_cursor.target_y = ty;
                if (boolField(op, "visible")) |v| self.agent_cursor.visible = v;
                if (strField(op, "status")) |st| self.agent_cursor.status = AgentStatus.parse(st);
                if (strField(op, "label")) |lbl| try self.agent_cursor.setLabel(self.alloc, lbl);
                if (op.object.get("active_box_id")) |val| {
                    try self.agent_cursor.setActiveBox(self.alloc, if (val == .string) val.string else null);
                }
                self.agent_cursor.updated_ms = intField(op, "now_ms") orelse now_ms;
                stats.applied += 1;
            } else if (std.mem.eql(u8, kind, "add_voice_segment")) {
                const text = strField(op, "text") orelse continue;
                _ = try self.addVoiceSegment(
                    text,
                    strField(op, "raw_text"),
                    intField(op, "started_ms") orelse now_ms,
                    intField(op, "ended_ms") orelse now_ms,
                    numField(op, "pointer_x"),
                    numField(op, "pointer_y"),
                    strField(op, "bound_box_id"),
                );
                stats.applied += 1;
            } else if (std.mem.eql(u8, kind, "set_asr_url")) {
                try self.setAsrUrlOverride(strField(op, "url"));
                stats.applied += 1;
            } else if (std.mem.eql(u8, kind, "undo")) {
                if (try self.undo()) stats.applied += 1;
                return stats;
            } else if (std.mem.eql(u8, kind, "redo")) {
                if (try self.redo()) stats.applied += 1;
                return stats;
            } else if (std.mem.eql(u8, kind, "clear")) {
                self.clearGeometry();
                self.next_num = 1;
                self.artboard.mode = .sketch;
                stats.applied += 1;
            }
        }
        if (stats.applied > 0) self.rev +%= 1;
        return stats;
    }

    fn applyAddStroke(self: *WhiteboardStore, op: std.json.Value, actor: Owner, stats: *ApplyStats) !void {
        if (self.strokes.items.len >= max_strokes) return;
        const pts_val = op.object.get("points") orelse return;
        if (pts_val != .array or pts_val.array.items.len < 2) return;
        const count = @min(pts_val.array.items.len, max_stroke_points);
        const pts = try self.alloc.alloc([2]f32, count);
        errdefer self.alloc.free(pts);
        var valid: usize = 0;
        for (pts_val.array.items[0..count]) |item| {
            if (item == .array and item.array.items.len >= 2) {
                const x = valNum(item.array.items[0]) orelse continue;
                const y = valNum(item.array.items[1]) orelse continue;
                pts[valid] = .{ clampCoord(x), clampCoord(y) };
                valid += 1;
            }
        }
        if (valid < 2) {
            self.alloc.free(pts);
            return;
        }
        const final_pts = if (valid == count) pts else blk: {
            const shrunk = try self.alloc.realloc(pts, valid);
            break :blk shrunk;
        };
        errdefer self.alloc.free(final_pts);

        const seq = self.next_stroke_seq;
        self.next_stroke_seq +%= 1;
        const id = if (strField(op, "id")) |eid|
            try self.alloc.dupe(u8, eid)
        else
            try std.fmt.allocPrint(self.alloc, "s{d}", .{seq});
        errdefer self.alloc.free(id);
        const color = try self.alloc.dupe(u8, strField(op, "color") orelse "accent");
        errdefer self.alloc.free(color);

        var st: Stroke = .{
            .id = id,
            .color = color,
            .width = std.math.clamp(numField(op, "width") orelse 2.5, 1.0, 12.0),
            .owner = if (strField(op, "owner")) |o| Owner.parse(o) else actor,
            .points = final_pts,
        };
        const c = st.centroid();
        if (self.hitTestBox(c[0], c[1])) |hit| {
            st.bound_box_id = try self.alloc.dupe(u8, hit.id);
        }
        try self.strokes.append(self.alloc, st);
        stats.applied += 1;
    }

    fn applyUpsertBox(self: *WhiteboardStore, op: std.json.Value, actor: Owner, stats: *ApplyStats) !void {
        const raw_id = strField(op, "id");
        if (raw_id) |id| {
            if (self.findBoxMut(id)) |existing| {
                // Pinned boxes cannot be moved or resized by the agent,
                // though the agent may still fill/realize UI content inside an unpinned box.
                if (actor == .agent and existing.pinned) {
                    const wants_geom = numField(op, "x") != null or numField(op, "y") != null or numField(op, "w") != null or numField(op, "h") != null;
                    const wants_ui = op.object.get("ui_spec") != null or strField(op, "ui_kind") != null;
                    if (wants_geom and !wants_ui) {
                        stats.skipped_pinned += 1;
                        return;
                    }
                    // Allow realizing UI content inside a user-pinned frame while preserving exact frame geometry!
                } else {
                    if (numField(op, "x")) |x| existing.x = clampCoord(x);
                    if (numField(op, "y")) |y| existing.y = clampCoord(y);
                    if (numField(op, "w")) |w| existing.w = clampSize(w);
                    if (numField(op, "h")) |h| existing.h = clampSize(h);
                }
                if (strField(op, "title")) |t| {
                    const dup = try self.alloc.dupe(u8, t);
                    self.alloc.free(existing.title);
                    existing.title = dup;
                }
                if (strField(op, "ui_kind")) |uk| {
                    existing.ui_kind = UiKind.parse(uk);
                    if (existing.ui_kind != .wireframe and strField(op, "fidelity") == null) {
                        existing.fidelity = .realized;
                    }
                }
                if (strField(op, "fidelity")) |f| existing.fidelity = Fidelity.parse(f);
                if (op.object.get("ui_spec")) |spec| {
                    const encoded = try std.json.Stringify.valueAlloc(self.alloc, spec, .{});
                    self.alloc.free(existing.ui_spec_json);
                    existing.ui_spec_json = encoded;
                    if (strField(op, "fidelity") == null and existing.ui_kind != .wireframe) {
                        existing.fidelity = .realized;
                    }
                }
                if (strField(op, "notes")) |n| {
                    const dup = try self.alloc.dupe(u8, n);
                    self.alloc.free(existing.notes);
                    existing.notes = dup;
                }
                if (op.object.get("parent_id")) |pv| {
                    const dup = if (pv == .string and pv.string.len > 0) try self.alloc.dupe(u8, pv.string) else null;
                    if (existing.parent_id) |old| self.alloc.free(old);
                    existing.parent_id = dup;
                }
                if (boolField(op, "pinned")) |p| {
                    if (actor == .user) existing.pinned = p;
                }
                stats.applied += 1;
                stats.last_box_center = existing.center();
                stats.last_box_id = existing.id;
                return;
            }
        }
        if (self.boxes.items.len >= max_boxes) return;
        const num = self.next_num;
        self.next_num +%= 1;
        const id = if (raw_id != null and raw_id.?.len > 0)
            try self.alloc.dupe(u8, raw_id.?)
        else
            try std.fmt.allocPrint(self.alloc, "r{d}", .{num});
        errdefer self.alloc.free(id);

        const x = clampCoord(numField(op, "x") orelse 40.0);
        const y = clampCoord(numField(op, "y") orelse 40.0);
        const w = clampSize(numField(op, "w") orelse 280.0);
        const h = clampSize(numField(op, "h") orelse 160.0);
        const ui_kind = if (strField(op, "ui_kind")) |uk| UiKind.parse(uk) else .wireframe;
        const fidelity = if (strField(op, "fidelity")) |f|
            Fidelity.parse(f)
        else if (ui_kind != .wireframe)
            Fidelity.realized
        else
            Fidelity.wireframe;

        const title = try self.alloc.dupe(u8, strField(op, "title") orelse if (ui_kind == .wireframe) "Sketch Area" else @tagName(ui_kind));
        errdefer self.alloc.free(title);
        const notes = try self.alloc.dupe(u8, strField(op, "notes") orelse "");
        errdefer self.alloc.free(notes);
        const ui_spec_json = if (op.object.get("ui_spec")) |spec|
            try std.json.Stringify.valueAlloc(self.alloc, spec, .{})
        else
            try self.alloc.dupe(u8, "{}");
        errdefer self.alloc.free(ui_spec_json);

        const parent_candidate = if (strField(op, "parent_id")) |p|
            (if (p.len > 0) p else null)
        else
            self.inferParentId(id, x, y, w, h);
        const parent_id = if (parent_candidate) |p| try self.alloc.dupe(u8, p) else null;
        errdefer if (parent_id) |p| self.alloc.free(p);

        try self.boxes.append(self.alloc, .{
            .id = id,
            .num = num,
            .parent_id = parent_id,
            .x = x,
            .y = y,
            .w = w,
            .h = h,
            .title = title,
            .fidelity = fidelity,
            .ui_kind = ui_kind,
            .ui_spec_json = ui_spec_json,
            .notes = notes,
            .pinned = if (actor == .user) (boolField(op, "pinned") orelse false) else false,
            .owner = if (strField(op, "owner")) |o| Owner.parse(o) else actor,
        });
        const added = &self.boxes.items[self.boxes.items.len - 1];
        stats.applied += 1;
        stats.last_box_center = added.center();
        stats.last_box_id = added.id;
    }

    fn applyMoveBox(self: *WhiteboardStore, op: std.json.Value, actor: Owner, stats: *ApplyStats) !void {
        const id = strField(op, "id") orelse return;
        const box = self.findBoxMut(id) orelse return;
        if (actor == .agent and box.pinned) {
            stats.skipped_pinned += 1;
            return;
        }
        if (numField(op, "x")) |x| box.x = clampCoord(x);
        if (numField(op, "y")) |y| box.y = clampCoord(y);
        if (numField(op, "w")) |w| box.w = clampSize(w);
        if (numField(op, "h")) |h| box.h = clampSize(h);
        const new_parent = self.inferParentId(box.id, box.x, box.y, box.w, box.h);
        const dup_parent = if (new_parent) |p| try self.alloc.dupe(u8, p) else null;
        if (box.parent_id) |old| self.alloc.free(old);
        box.parent_id = dup_parent;
        stats.applied += 1;
        stats.last_box_center = box.center();
        stats.last_box_id = box.id;
    }

    fn applyDeleteBox(self: *WhiteboardStore, op: std.json.Value, actor: Owner, stats: *ApplyStats) !void {
        const id = strField(op, "id") orelse return;
        const idx = self.findBoxIndex(id) orelse return;
        if (actor == .agent and self.boxes.items[idx].pinned) {
            stats.skipped_pinned += 1;
            return;
        }
        const id_copy = try self.alloc.dupe(u8, id);
        defer self.alloc.free(id_copy);

        var removed = self.boxes.orderedRemove(idx);
        removed.deinit(self.alloc);
        for (self.boxes.items) |*b| {
            if (b.parent_id) |pid| {
                if (std.mem.eql(u8, pid, id_copy)) {
                    self.alloc.free(pid);
                    b.parent_id = null;
                }
            }
        }
        var ei: usize = 0;
        while (ei < self.edges.items.len) {
            const e = &self.edges.items[ei];
            if (std.mem.eql(u8, e.from_id, id_copy) or std.mem.eql(u8, e.to_id, id_copy)) {
                var gone = self.edges.orderedRemove(ei);
                gone.deinit(self.alloc);
            } else {
                ei += 1;
            }
        }
        stats.applied += 1;
    }

    fn applyUpsertEdge(self: *WhiteboardStore, op: std.json.Value, stats: *ApplyStats) !void {
        const from_id = strField(op, "from_id") orelse strField(op, "from") orelse return;
        const to_id = strField(op, "to_id") orelse strField(op, "to") orelse return;
        if (std.mem.eql(u8, from_id, to_id)) return;
        if (self.findBoxIndex(from_id) == null or self.findBoxIndex(to_id) == null) return;
        const label_src = strField(op, "label") orelse "";

        const explicit_id = strField(op, "id");
        for (self.edges.items) |*e| {
            const same_id = if (explicit_id) |eid| std.mem.eql(u8, e.id, eid) else false;
            const same_pair = std.mem.eql(u8, e.from_id, from_id) and std.mem.eql(u8, e.to_id, to_id);
            if (same_id or same_pair) {
                const dup_lbl = try self.alloc.dupe(u8, label_src);
                self.alloc.free(e.label);
                e.label = dup_lbl;
                stats.applied += 1;
                return;
            }
        }
        if (self.edges.items.len >= max_edges) return;
        const seq = self.next_edge_seq;
        self.next_edge_seq +%= 1;
        const id = if (explicit_id != null and explicit_id.?.len > 0)
            try self.alloc.dupe(u8, explicit_id.?)
        else
            try std.fmt.allocPrint(self.alloc, "e{d}", .{seq});
        errdefer self.alloc.free(id);
        const fdup = try self.alloc.dupe(u8, from_id);
        errdefer self.alloc.free(fdup);
        const tdup = try self.alloc.dupe(u8, to_id);
        errdefer self.alloc.free(tdup);
        const ldup = try self.alloc.dupe(u8, label_src);
        errdefer self.alloc.free(ldup);
        try self.edges.append(self.alloc, .{
            .id = id,
            .from_id = fdup,
            .to_id = tdup,
            .label = ldup,
        });
        stats.applied += 1;
    }

    fn deleteEdgeById(self: *WhiteboardStore, id: []const u8) bool {
        for (self.edges.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.id, id)) {
                var removed = self.edges.orderedRemove(i);
                removed.deinit(self.alloc);
                return true;
            }
        }
        return false;
    }

    pub fn addVoiceSegment(
        self: *WhiteboardStore,
        text: []const u8,
        raw_text: ?[]const u8,
        started_ms: i64,
        ended_ms: i64,
        pointer_x: ?f32,
        pointer_y: ?f32,
        explicit_bound_box_id: ?[]const u8,
    ) ![]const u8 {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) return "";
        const seq = self.next_voice_seq;
        self.next_voice_seq +%= 1;
        const seg_id = try std.fmt.allocPrint(self.alloc, "v{d}", .{seq});
        errdefer self.alloc.free(seg_id);

        const resolved_box_id: ?[]const u8 = if (explicit_bound_box_id) |bid|
            (if (bid.len > 0 and self.findBoxIndex(bid) != null) bid else null)
        else if (pointer_x != null and pointer_y != null)
            (if (self.hitTestBox(pointer_x.?, pointer_y.?)) |hit| hit.id else null)
        else
            self.user_pointer.target_box_id;

        if (self.transcript.items.len >= max_transcript) {
            var old = self.transcript.orderedRemove(0);
            old.deinit(self.alloc);
        }
        const text_dup = try self.alloc.dupe(u8, trimmed);
        errdefer self.alloc.free(text_dup);
        const raw_dup = if (raw_text) |r| (if (r.len > 0) try self.alloc.dupe(u8, r) else null) else null;
        errdefer if (raw_dup) |r| self.alloc.free(r);
        const box_dup = if (resolved_box_id) |b| try self.alloc.dupe(u8, b) else null;
        errdefer if (box_dup) |b| self.alloc.free(b);

        try self.transcript.append(self.alloc, .{
            .id = seg_id,
            .text = text_dup,
            .raw_text = raw_dup,
            .started_ms = started_ms,
            .ended_ms = ended_ms,
            .bound_box_id = box_dup,
            .pointer_x = pointer_x,
            .pointer_y = pointer_y,
        });

        if (resolved_box_id) |bid| {
            if (self.findBoxMut(bid)) |box| {
                const nid = try self.alloc.dupe(u8, seg_id);
                errdefer self.alloc.free(nid);
                const ntext = try self.alloc.dupe(u8, trimmed);
                errdefer self.alloc.free(ntext);
                try box.voice_notes.append(self.alloc, .{
                    .id = nid,
                    .text = ntext,
                    .at_ms = started_ms,
                });
            }
        }
        self.rev +%= 1;
        return self.transcript.items[self.transcript.items.len - 1].id;
    }

    /// Compile the prototype canvas into a rich Spatial Prototype Brief for
    /// implementing real code in the current project.
    pub fn compileEngineeringBrief(self: *const WhiteboardStore, alloc: Allocator, user_instruction: ?[]const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;

        try w.print("# Prototype Implementation Brief: {s}\n\n", .{self.titleText()});
        try w.print("Artboard: `{s}` ({d:.0}x{d:.0}, route `{s}`, mode `{s}`)\n", .{
            @tagName(self.artboard.preset),
            self.artboard.width,
            self.artboard.height,
            self.artboard.routeText(),
            @tagName(self.artboard.mode),
        });
        try w.writeAll("An annotated PNG of the prototype canvas (showing every UI region, `#N` badge, and hand-drawn sketch annotation) is attached.\n\n");

        if (user_instruction) |instr| {
            const trimmed = std.mem.trim(u8, instr, " \t\r\n");
            if (trimmed.len > 0) {
                try w.print("## User Request\n{s}\n\n", .{trimmed});
            }
        }

        try w.print("## UI Regions ({d})\n", .{self.boxes.items.len});
        for (self.boxes.items) |box| {
            const x_pct = @as(i32, @intFromFloat(@round(box.x * 100.0 / @max(1.0, self.artboard.width))));
            const y_pct = @as(i32, @intFromFloat(@round(box.y * 100.0 / @max(1.0, self.artboard.height))));
            const w_pct = @as(i32, @intFromFloat(@round(box.w * 100.0 / @max(1.0, self.artboard.width))));
            const h_pct = @as(i32, @intFromFloat(@round(box.h * 100.0 / @max(1.0, self.artboard.height))));
            try w.print("- **#{d} {s}** (`id={s}`, `{s}` / `{s}`, pos={d}%,{d}% size={d}%x{d}%)\n", .{
                box.num,
                box.title,
                box.id,
                @tagName(box.fidelity),
                @tagName(box.ui_kind),
                x_pct,
                y_pct,
                w_pct,
                h_pct,
            });
            if (box.notes.len > 0) try w.print("  - Notes: {s}\n", .{box.notes});
            if (!std.mem.eql(u8, box.ui_spec_json, "{}")) {
                try w.print("  - UI Spec: `{s}`\n", .{box.ui_spec_json});
            }
            for (box.voice_notes.items) |vn| {
                try w.print("  - Voice note (pointed here): \"{s}\"\n", .{vn.text});
            }
        }

        if (self.strokes.items.len > 0) {
            try w.print("\n## Hand-Drawn Sketch Annotations ({d} strokes)\n", .{self.strokes.items.len});
            for (self.strokes.items) |st| {
                const c = st.centroid();
                if (st.bound_box_id) |bid| {
                    try w.print("- Stroke `{s}` ({d} pts) over region `{s}` near ({d:.0}, {d:.0})\n", .{ st.id, st.points.len, bid, c[0], c[1] });
                } else {
                    try w.print("- Stroke `{s}` ({d} pts) near ({d:.0}, {d:.0})\n", .{ st.id, st.points.len, c[0], c[1] });
                }
            }
        }

        if (self.transcript.items.len > 0) {
            try w.writeAll("\n## Voice Transcript Timeline\n");
            for (self.transcript.items) |seg| {
                if (seg.bound_box_id) |bid| {
                    if (self.findBox(bid)) |b| {
                        try w.print("- [#{d} {s}] {s}\n", .{ b.num, b.title, seg.text });
                        continue;
                    }
                }
                try w.print("- [artboard] {s}\n", .{seg.text});
            }
        }

        try w.writeAll("\nPlease inspect the attached prototype PNG and implement this UI and its interactive behaviors cleanly in the current project.\n");
        return out.toOwnedSlice();
    }

    pub fn exportJson(self: *const WhiteboardStore, alloc: Allocator, effective_asr_url: ?[]const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        try w.writeAll("{");
        try w.print("\"rev\":{d},\"title\":", .{self.rev});
        try std.json.Stringify.value(self.titleText(), .{}, w);
        try w.print(",\"can_undo\":{},\"can_redo\":{}", .{ self.undo_stack.items.len > 0, self.redo_stack.items.len > 0 });
        if (effective_asr_url orelse self.asr_url_override) |url| {
            try w.writeAll(",\"asr_url\":");
            try std.json.Stringify.value(url, .{}, w);
        }
        if (self.last_reply.len > 0) {
            try w.writeAll(",\"last_reply\":");
            try std.json.Stringify.value(self.last_reply, .{}, w);
        }
        try w.writeAll(",\"artboard\":");
        try std.json.Stringify.value(.{
            .preset = @tagName(self.artboard.preset),
            .width = self.artboard.width,
            .height = self.artboard.height,
            .route = self.artboard.routeText(),
            .mode = @tagName(self.artboard.mode),
            .show_annotations = self.artboard.show_annotations,
        }, .{}, w);

        try w.writeAll(",\"boxes\":[");
        for (self.boxes.items, 0..) |box, i| {
            if (i > 0) try w.writeByte(',');
            try writeBoxJson(w, &box);
        }
        try w.writeAll("],\"strokes\":[");
        for (self.strokes.items, 0..) |st, i| {
            if (i > 0) try w.writeByte(',');
            try writeStrokeJson(w, &st);
        }
        try w.writeAll("],\"edges\":[");
        for (self.edges.items, 0..) |edge, i| {
            if (i > 0) try w.writeByte(',');
            try std.json.Stringify.value(.{
                .id = edge.id,
                .from_id = edge.from_id,
                .to_id = edge.to_id,
                .label = edge.label,
            }, .{}, w);
        }
        try w.writeAll("],\"user_pointer\":");
        try std.json.Stringify.value(.{
            .x = self.user_pointer.x,
            .y = self.user_pointer.y,
            .active = self.user_pointer.active,
            .tool = @tagName(self.user_pointer.tool),
            .target_box_id = self.user_pointer.target_box_id,
            .updated_ms = self.user_pointer.updated_ms,
        }, .{ .emit_null_optional_fields = false }, w);
        try w.writeAll(",\"agent_cursor\":");
        try std.json.Stringify.value(.{
            .x = self.agent_cursor.x,
            .y = self.agent_cursor.y,
            .target_x = self.agent_cursor.target_x,
            .target_y = self.agent_cursor.target_y,
            .visible = self.agent_cursor.visible,
            .status = @tagName(self.agent_cursor.status),
            .label = self.agent_cursor.label,
            .active_box_id = self.agent_cursor.active_box_id,
            .updated_ms = self.agent_cursor.updated_ms,
        }, .{ .emit_null_optional_fields = false }, w);
        try w.writeAll(",\"transcript\":[");
        for (self.transcript.items, 0..) |seg, i| {
            if (i > 0) try w.writeByte(',');
            try std.json.Stringify.value(.{
                .id = seg.id,
                .text = seg.text,
                .raw_text = seg.raw_text,
                .started_ms = seg.started_ms,
                .ended_ms = seg.ended_ms,
                .bound_box_id = seg.bound_box_id,
                .pointer_x = seg.pointer_x,
                .pointer_y = seg.pointer_y,
            }, .{ .emit_null_optional_fields = false }, w);
        }
        try w.writeAll("]}");
        return out.toOwnedSlice();
    }

    fn exportGeometrySnapshotJson(self: *const WhiteboardStore, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        try w.writeAll("{\"title\":");
        try std.json.Stringify.value(self.titleText(), .{}, w);
        try w.print(",\"next_num\":{d},\"next_edge_seq\":{d},\"next_stroke_seq\":{d},\"boxes\":[", .{ self.next_num, self.next_edge_seq, self.next_stroke_seq });
        for (self.boxes.items, 0..) |box, i| {
            if (i > 0) try w.writeByte(',');
            try writeBoxJson(w, &box);
        }
        try w.writeAll("],\"strokes\":[");
        for (self.strokes.items, 0..) |st, i| {
            if (i > 0) try w.writeByte(',');
            try writeStrokeJson(w, &st);
        }
        try w.writeAll("],\"edges\":[");
        for (self.edges.items, 0..) |edge, i| {
            if (i > 0) try w.writeByte(',');
            try std.json.Stringify.value(.{
                .id = edge.id,
                .from_id = edge.from_id,
                .to_id = edge.to_id,
                .label = edge.label,
            }, .{}, w);
        }
        try w.writeAll("]}");
        return out.toOwnedSlice();
    }

    fn importGeometrySnapshotJson(self: *WhiteboardStore, bytes: []const u8) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, bytes, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidWhiteboardState;
        try self.importGeometryFromValue(parsed.value);
    }

    fn importGeometryFromValue(self: *WhiteboardStore, root: std.json.Value) !void {
        self.clearGeometry();
        if (strField(root, "title")) |t| try self.setTitle(t);
        if (intField(root, "next_num")) |n| {
            if (n > 0) self.next_num = @intCast(n);
        }
        if (intField(root, "next_edge_seq")) |n| {
            if (n > 0) self.next_edge_seq = @intCast(n);
        }
        if (intField(root, "next_stroke_seq")) |n| {
            if (n > 0) self.next_stroke_seq = @intCast(n);
        }
        if (root.object.get("boxes")) |bv| {
            if (bv == .array) {
                var max_num: u32 = 0;
                for (bv.array.items) |item| {
                    if (item != .object) continue;
                    const id = strField(item, "id") orelse continue;
                    const num: u32 = @intCast(intField(item, "num") orelse @as(i64, @intCast(self.boxes.items.len + 1)));
                    if (num > max_num) max_num = num;
                    const uk = if (strField(item, "ui_kind")) |k| UiKind.parse(k) else .wireframe;
                    const fid = if (strField(item, "fidelity")) |f| Fidelity.parse(f) else if (uk != .wireframe) Fidelity.realized else Fidelity.wireframe;
                    const spec_json = if (item.object.get("ui_spec")) |sv|
                        try std.json.Stringify.valueAlloc(self.alloc, sv, .{})
                    else
                        try self.alloc.dupe(u8, "{}");
                    errdefer self.alloc.free(spec_json);
                    var box: Box = .{
                        .id = try self.alloc.dupe(u8, id),
                        .num = num,
                        .parent_id = if (strField(item, "parent_id")) |p| try self.alloc.dupe(u8, p) else null,
                        .x = clampCoord(numField(item, "x") orelse 40),
                        .y = clampCoord(numField(item, "y") orelse 40),
                        .w = clampSize(numField(item, "w") orelse 240),
                        .h = clampSize(numField(item, "h") orelse 140),
                        .title = try self.alloc.dupe(u8, strField(item, "title") orelse "Sketch"),
                        .fidelity = fid,
                        .ui_kind = uk,
                        .ui_spec_json = spec_json,
                        .notes = try self.alloc.dupe(u8, strField(item, "notes") orelse ""),
                        .pinned = boolField(item, "pinned") orelse false,
                        .owner = if (strField(item, "owner")) |o| Owner.parse(o) else .user,
                    };
                    errdefer box.deinit(self.alloc);
                    if (item.object.get("voice_notes")) |vnv| {
                        if (vnv == .array) {
                            for (vnv.array.items) |vn| {
                                if (vn != .object) continue;
                                const vid = strField(vn, "id") orelse continue;
                                const vtext = strField(vn, "text") orelse continue;
                                try box.voice_notes.append(self.alloc, .{
                                    .id = try self.alloc.dupe(u8, vid),
                                    .text = try self.alloc.dupe(u8, vtext),
                                    .at_ms = intField(vn, "at_ms") orelse 0,
                                });
                            }
                        }
                    }
                    try self.boxes.append(self.alloc, box);
                }
                if (max_num >= self.next_num) self.next_num = max_num + 1;
            }
        }
        if (root.object.get("strokes")) |sv| {
            if (sv == .array) {
                for (sv.array.items) |item| {
                    if (item != .object) continue;
                    var dummy: ApplyStats = .{};
                    try self.applyAddStroke(item, .user, &dummy);
                }
            }
        }
        if (root.object.get("edges")) |ev| {
            if (ev == .array) {
                for (ev.array.items) |item| {
                    if (item != .object) continue;
                    const id = strField(item, "id") orelse continue;
                    const from_id = strField(item, "from_id") orelse continue;
                    const to_id = strField(item, "to_id") orelse continue;
                    try self.edges.append(self.alloc, .{
                        .id = try self.alloc.dupe(u8, id),
                        .from_id = try self.alloc.dupe(u8, from_id),
                        .to_id = try self.alloc.dupe(u8, to_id),
                        .label = try self.alloc.dupe(u8, strField(item, "label") orelse ""),
                    });
                }
            }
        }
    }

    pub fn importJson(self: *WhiteboardStore, bytes: []const u8) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, bytes, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidWhiteboardState;
        const root = parsed.value;
        try self.importGeometryFromValue(root);
        if (root.object.get("artboard")) |ab| {
            if (ab == .object) {
                if (strField(ab, "preset")) |pr| self.artboard.preset = ArtboardPreset.parse(pr);
                if (numField(ab, "width")) |w| self.artboard.width = w;
                if (numField(ab, "height")) |h| self.artboard.height = h;
                if (strField(ab, "route")) |r| try self.artboard.setRoute(self.alloc, r);
                if (strField(ab, "mode")) |m| self.artboard.mode = BoardMode.parse(m);
                if (boolField(ab, "show_annotations")) |sa| self.artboard.show_annotations = sa;
            }
        }
        if (intField(root, "rev")) |r| {
            if (r >= 0) self.rev = @intCast(r);
        }
        if (strField(root, "asr_url")) |u| try self.setAsrUrlOverride(u);
        if (strField(root, "last_reply")) |r| try self.setLastReply(r);
        for (self.transcript.items) |*seg| seg.deinit(self.alloc);
        self.transcript.clearRetainingCapacity();
        if (root.object.get("transcript")) |tv| {
            if (tv == .array) {
                for (tv.array.items) |item| {
                    if (item != .object) continue;
                    const id = strField(item, "id") orelse continue;
                    const text = strField(item, "text") orelse continue;
                    try self.transcript.append(self.alloc, .{
                        .id = try self.alloc.dupe(u8, id),
                        .text = try self.alloc.dupe(u8, text),
                        .raw_text = if (strField(item, "raw_text")) |r| try self.alloc.dupe(u8, r) else null,
                        .started_ms = intField(item, "started_ms") orelse 0,
                        .ended_ms = intField(item, "ended_ms") orelse 0,
                        .bound_box_id = if (strField(item, "bound_box_id")) |b| try self.alloc.dupe(u8, b) else null,
                        .pointer_x = numField(item, "pointer_x"),
                        .pointer_y = numField(item, "pointer_y"),
                    });
                }
                self.next_voice_seq = @intCast(self.transcript.items.len + 1);
            }
        }
    }
};

fn writeBoxJson(w: *std.Io.Writer, box: *const Box) !void {
    try w.writeAll("{\"id\":");
    try std.json.Stringify.value(box.id, .{}, w);
    try w.print(",\"num\":{d},\"x\":{d:.1},\"y\":{d:.1},\"w\":{d:.1},\"h\":{d:.1},\"title\":", .{ box.num, box.x, box.y, box.w, box.h });
    try std.json.Stringify.value(box.title, .{}, w);
    try w.print(",\"fidelity\":\"{s}\",\"ui_kind\":\"{s}\",\"ui_spec\":{s},\"notes\":", .{ @tagName(box.fidelity), @tagName(box.ui_kind), box.ui_spec_json });
    try std.json.Stringify.value(box.notes, .{}, w);
    try w.print(",\"pinned\":{},\"owner\":\"{s}\"", .{ box.pinned, @tagName(box.owner) });
    if (box.parent_id) |pid| {
        try w.writeAll(",\"parent_id\":");
        try std.json.Stringify.value(pid, .{}, w);
    }
    try w.writeAll(",\"voice_notes\":[");
    for (box.voice_notes.items, 0..) |vn, vi| {
        if (vi > 0) try w.writeByte(',');
        try std.json.Stringify.value(.{ .id = vn.id, .text = vn.text, .at_ms = vn.at_ms }, .{}, w);
    }
    try w.writeAll("]}");
}

fn writeStrokeJson(w: *std.Io.Writer, st: *const Stroke) !void {
    try w.writeAll("{\"id\":");
    try std.json.Stringify.value(st.id, .{}, w);
    try w.writeAll(",\"color\":");
    try std.json.Stringify.value(st.color, .{}, w);
    try w.print(",\"width\":{d:.1},\"owner\":\"{s}\"", .{ st.width, @tagName(st.owner) });
    if (st.bound_box_id) |bid| {
        try w.writeAll(",\"bound_box_id\":");
        try std.json.Stringify.value(bid, .{}, w);
    }
    try w.writeAll(",\"points\":[");
    for (st.points, 0..) |pt, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("[{d:.1},{d:.1}]", .{ pt[0], pt[1] });
    }
    try w.writeAll("]}");
}

fn clampCoord(v: f32) f32 {
    if (std.math.isNan(v) or std.math.isInf(v)) return 40.0;
    return std.math.clamp(v, -2000.0, 4000.0);
}

fn clampSize(v: f32) f32 {
    if (std.math.isNan(v) or std.math.isInf(v)) return 160.0;
    return std.math.clamp(v, 44.0, 2400.0);
}

fn valNum(val: std.json.Value) ?f32 {
    return switch (val) {
        .float => |n| @floatCast(n),
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

fn strField(val: std.json.Value, key: []const u8) ?[]const u8 {
    if (val != .object) return null;
    const f = val.object.get(key) orelse return null;
    return if (f == .string) f.string else null;
}

fn boolField(val: std.json.Value, key: []const u8) ?bool {
    if (val != .object) return null;
    const f = val.object.get(key) orelse return null;
    return if (f == .bool) f.bool else null;
}

fn intField(val: std.json.Value, key: []const u8) ?i64 {
    if (val != .object) return null;
    const f = val.object.get(key) orelse return null;
    return if (f == .integer) f.integer else null;
}

fn numField(val: std.json.Value, key: []const u8) ?f32 {
    if (val != .object) return null;
    const f = val.object.get(key) orelse return null;
    return valNum(f);
}

const testing = std.testing;

test "whiteboard prototype store supports wireframe-to-UI realization, strokes, voice binding, and brief" {
    const alloc = testing.allocator;
    var store = WhiteboardStore.init(alloc);
    defer store.deinit();

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"ops":[
        \\  {"op":"set_title","title":"Analytics App"},
        \\  {"op":"set_artboard","preset":"desktop","route":"app / analytics"},
        \\  {"op":"upsert_box","id":"top","title":"Top Bar","x":16,"y":16,"w":1088,"h":56,"pinned":true},
        \\  {"op":"upsert_box","id":"kpis","title":"Metrics","x":240,"y":88,"w":860,"h":120},
        \\  {"op":"add_stroke","color":"accent","points":[[260,110],[320,105],[350,140],[265,135]]}
        \\]}
    , .{});
    defer parsed.deinit();

    const user_stats = try store.applyOps(parsed.value.object.get("ops").?.array.items, .user, 1000);
    try testing.expectEqual(@as(usize, 5), user_stats.applied);
    try testing.expectEqual(Fidelity.wireframe, store.findBox("top").?.fidelity);
    try testing.expectEqual(@as(usize, 1), store.strokes.items.len);
    try testing.expectEqualStrings("kpis", store.strokes.items[0].bound_box_id.?);

    // Agent realizes the user-drawn wireframe into a high-fi navbar without moving the pinned frame.
    var agent_ops = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"ops":[
        \\  {"op":"upsert_box","id":"top","title":"Top Navigation","ui_kind":"navbar","x":500,"y":500,"ui_spec":{"brand":"Pulse","tabs":["Overview","Funnels","Users"],"cta":"New Report"}},
        \\  {"op":"delete_box","id":"top"}
        \\]}
    , .{});
    defer agent_ops.deinit();
    const agent_stats = try store.applyOps(agent_ops.value.object.get("ops").?.array.items, .agent, 2000);
    try testing.expectEqual(@as(usize, 1), agent_stats.applied);
    try testing.expectEqual(@as(usize, 1), agent_stats.skipped_pinned);
    const top = store.findBox("top").?;
    try testing.expectEqual(Fidelity.realized, top.fidelity);
    try testing.expectEqual(UiKind.navbar, top.ui_kind);
    try testing.expectEqual(@as(f32, 16.0), top.x);

    _ = try store.addVoiceSegment("Make the KPI row show 3 revenue cards", null, 3000, 4200, 300.0, 130.0, null);
    try testing.expectEqual(@as(usize, 1), store.findBox("kpis").?.voice_notes.items.len);

    const brief = try store.compileEngineeringBrief(alloc, "Build this dashboard");
    defer alloc.free(brief);
    try testing.expect(std.mem.find(u8, brief, "# Prototype Implementation Brief: Analytics App") != null);
    try testing.expect(std.mem.find(u8, brief, "Make the KPI row show 3 revenue cards") != null);
    try testing.expect(std.mem.find(u8, brief, "Hand-Drawn Sketch Annotations") != null);

    const exported = try store.exportJson(alloc, "http://127.0.0.1:18100");
    defer alloc.free(exported);
    var restored = WhiteboardStore.init(alloc);
    defer restored.deinit();
    try restored.importJson(exported);
    try testing.expectEqual(@as(usize, 2), restored.boxes.items.len);
    try testing.expectEqual(@as(usize, 1), restored.strokes.items.len);
    try testing.expectEqual(UiKind.navbar, restored.findBox("top").?.ui_kind);

    try testing.expect(try store.undo());
    try testing.expectEqual(Fidelity.wireframe, store.findBox("top").?.fidelity);
    try testing.expect(try store.redo());
    try testing.expectEqual(Fidelity.realized, store.findBox("top").?.fidelity);
}
