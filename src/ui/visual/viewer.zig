//! Interactive full-screen visual viewer for `AlternateScreenOwner.visual_viewer`.
//! `ViewerState` holds only local view state (scroll, focus, filter, pending
//! control edits, render mode); every effect leaves as a `ViewerIntent` the
//! caller turns into `_reirin/visual/*` or `_reirin/turn/submit` calls. A frame
//! splits into `text_ansi`, which is safe for the shadow grid, and
//! `overlay_graphics_raw`, the caller-supplied Kitty or Sixel sequence placed
//! at the reserved viewport and written to stdout outside the shadow grid.
//! The footer always names the exact label of the focused submit control, so
//! scene text cannot disguise what Enter sends.
const std = @import("std");
const draw = @import("draw.zig");
const scene = @import("scene.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const i18n = @import("../../core/i18n/i18n.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Error = Allocator.Error;
const str = draw.str;
const num = draw.num;
const boolean = draw.boolean;
const items = draw.items;

pub const ViewerGraphicsCaps = struct { kitty_graphics: bool = false, sixel: bool = false };

pub const RenderMode = enum { auto, text, raster };

pub const ViewerIntent = union(enum) {
    none,
    close,
    request_raster: struct { node_id: []const u8, width_px: u32, height_px: u32 },
    dispatch: struct { event: []const u8, payload_json: []const u8 },
    submit_action: struct { action_id: []const u8, label: []const u8, payload_json: []const u8 },
    query_source: struct { source: []const u8, search: []const u8, offset: usize },

    /// Frees the slices of an intent returned by `handleKey` or `renderFrame`,
    /// using the allocator passed to that call.
    pub fn deinit(self: ViewerIntent, alloc: Allocator) void {
        switch (self) {
            .none, .close => {},
            .request_raster => |r| alloc.free(r.node_id),
            .dispatch => |d| {
                alloc.free(d.event);
                alloc.free(d.payload_json);
            },
            .submit_action => |s| {
                alloc.free(s.action_id);
                alloc.free(s.label);
                alloc.free(s.payload_json);
            },
            .query_source => |q| {
                alloc.free(q.source);
                alloc.free(q.search);
            },
        }
    }
};

pub const Key = union(enum) {
    char: u21,
    enter,
    escape,
    tab,
    backtab,
    up,
    down,
    left,
    right,
    backspace,
    page_up,
    page_down,
    home,
    end,
};

pub const KeyEvent = struct {
    key: Key,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
};

/// `text_ansi` holds only SGR, cursor positioning, and erase sequences.
/// `overlay_graphics_raw` is null unless a cached raster is placed this frame
/// (or a placed Kitty image must be removed). `intent` is `.request_raster`
/// when a visible viewport has no cached raster yet.
pub const FrameOutput = struct {
    text_ansi: []u8,
    overlay_graphics_raw: ?[]u8 = null,
    intent: ViewerIntent = .none,

    pub fn deinit(self: FrameOutput, alloc: Allocator) void {
        alloc.free(self.text_ansi);
        if (self.overlay_graphics_raw) |raw| alloc.free(raw);
        self.intent.deinit(alloc);
    }
};

pub const Mode = enum { passive, interactive, blocking };

const kitty_delete_all = "\x1b_Ga=d,d=A\x1b\\";

/// Default cell size in pixels for raster requests until the caller sets
/// the measured size.
const default_cell_px = [2]u32{ 10, 20 };

pub const ViewerState = struct {
    alloc: Allocator,
    locale: i18n.Locale = .en,
    visual_id: []u8,
    title: []u8,
    summary: []u8,
    mode: Mode = .passive,
    streaming: bool = false,
    state_rev: u64 = 0,
    interaction_id: ?[]u8 = null,
    scene_json: []u8,
    state_json: ?[]u8 = null,
    scroll_row: usize = 0,
    focus_index: usize = 0,
    active_tab_id: ?[]u8 = null,
    selected_node_id: ?[]u8 = null,
    filter_text: std.ArrayList(u8) = .empty,
    filter_editing: bool = false,
    render_mode: RenderMode = .auto,
    graphics_caps: ViewerGraphicsCaps = .{},
    /// Pre-encoded Kitty APC or Sixel DCS from `_reirin/visual/raster`, for
    /// `cached_raster_node`.
    cached_raster_seq: ?[]u8 = null,
    cached_raster_node: ?[]u8 = null,
    /// Pending control edits (`local_values.values`) plus per-node view
    /// flags: tab, open, cursor, sort.
    local_values: scene.Local = .{},
    error_banner: ?[]u8 = null,
    /// Pixel size of one cell, for raster requests.
    cell_px: [2]u32 = default_cell_px,

    parsed: ?std.json.Parsed(Value) = null,
    sources: std.StringHashMapUnmanaged(std.json.Parsed(Value)) = .empty,
    /// Key of the focused element; survives scene updates.
    focus_key: ?[]u8 = null,
    follow_focus: bool = true,
    text_editing: bool = false,
    confirm_submit: bool = false,
    requested_raster_node: ?[]u8 = null,
    raster_placed: bool = false,
    last_body_rows: usize = 10,
    last_raster_cells: [2]usize = .{ 64, 16 },

    /// Builds a viewer from a wire `Block` (`kind: "visual"`). Fields are
    /// copied; `block` may be freed afterwards.
    pub fn init(alloc: Allocator, block: Value, locale: i18n.Locale) !ViewerState {
        const visual_id = try alloc.dupe(u8, str(block, "visual_id") orelse "");
        errdefer alloc.free(visual_id);
        const title = try alloc.dupe(u8, str(block, "title") orelse "");
        errdefer alloc.free(title);
        const summary = try alloc.dupe(u8, str(block, "summary") orelse "");
        errdefer alloc.free(summary);
        const scene_json = try std.json.Stringify.valueAlloc(alloc, draw.field(block, "scene") orelse Value.null, .{});
        errdefer alloc.free(scene_json);
        var self: ViewerState = .{
            .alloc = alloc,
            .locale = locale,
            .visual_id = visual_id,
            .title = title,
            .summary = summary,
            .scene_json = scene_json,
            .mode = std.meta.stringToEnum(Mode, str(block, "mode") orelse "passive") orelse .passive,
            .streaming = (boolean(block, "streaming") orelse false) and !(boolean(block, "closed") orelse false),
            .state_rev = @intFromFloat(@max(num(block, "state_rev") orelse 0, 0)),
        };
        errdefer self.deinit();
        if (str(block, "interaction_id")) |id| self.interaction_id = try alloc.dupe(u8, id);
        if (draw.field(block, "state")) |state| self.state_json = try std.json.Stringify.valueAlloc(alloc, state, .{});
        try self.reparse();
        return self;
    }

    pub fn deinit(self: *ViewerState) void {
        const alloc = self.alloc;
        alloc.free(self.visual_id);
        alloc.free(self.title);
        alloc.free(self.summary);
        alloc.free(self.scene_json);
        if (self.interaction_id) |v| alloc.free(v);
        if (self.state_json) |v| alloc.free(v);
        if (self.active_tab_id) |v| alloc.free(v);
        if (self.selected_node_id) |v| alloc.free(v);
        if (self.cached_raster_seq) |v| alloc.free(v);
        if (self.cached_raster_node) |v| alloc.free(v);
        if (self.error_banner) |v| alloc.free(v);
        if (self.focus_key) |v| alloc.free(v);
        if (self.requested_raster_node) |v| alloc.free(v);
        self.filter_text.deinit(alloc);
        self.local_values.deinit(alloc);
        if (self.parsed) |p| p.deinit();
        var it = self.sources.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit();
        }
        self.sources.deinit(alloc);
        self.* = undefined;
    }

    /// Replaces the scene after `visual_state_changed` or a dispatch result.
    /// Focus stays on the same element key when it still exists; pending
    /// control edits are dropped because the new revision owns the values.
    pub fn setScene(self: *ViewerState, scene_json: []const u8, state_rev: u64) !void {
        const copy = try self.alloc.dupe(u8, scene_json);
        self.alloc.free(self.scene_json);
        self.scene_json = copy;
        self.state_rev = state_rev;
        self.confirm_submit = false;
        var it = self.local_values.values.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            if (entry.value_ptr.* == .text) self.alloc.free(entry.value_ptr.text);
        }
        self.local_values.values.clearRetainingCapacity();
        self.text_editing = false;
        try self.reparse();
    }

    /// Stores `_reirin/visual/query` rows for `source`; tables and logs
    /// bound to it render them.
    pub fn setQueryResult(self: *ViewerState, source: []const u8, result_json: []const u8) !void {
        var parsed = try std.json.parseFromSlice(Value, self.alloc, result_json, .{});
        errdefer parsed.deinit();
        const gop = try self.sources.getOrPut(self.alloc, source);
        if (gop.found_existing) {
            gop.value_ptr.deinit();
        } else {
            gop.key_ptr.* = self.alloc.dupe(u8, source) catch |err| {
                self.sources.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = parsed;
        try self.local_values.sources.put(self.alloc, gop.key_ptr.*, parsed.value);
    }

    /// Supplies the raster for `node_id`; the viewer takes ownership of
    /// `seq`, which must be one Kitty APC or Sixel DCS sequence.
    pub fn setRaster(self: *ViewerState, node_id: []const u8, seq: []u8) !void {
        const node = try self.alloc.dupe(u8, node_id);
        if (self.cached_raster_seq) |old| self.alloc.free(old);
        if (self.cached_raster_node) |old| self.alloc.free(old);
        self.cached_raster_seq = seq;
        self.cached_raster_node = node;
    }

    pub fn setError(self: *ViewerState, message: ?[]const u8) !void {
        const copy = if (message) |m| try self.alloc.dupe(u8, m) else null;
        if (self.error_banner) |old| self.alloc.free(old);
        self.error_banner = copy;
    }

    fn reparse(self: *ViewerState) !void {
        if (self.parsed) |p| p.deinit();
        self.parsed = null;
        self.parsed = std.json.parseFromSlice(Value, self.alloc, self.scene_json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try self.setError(i18n.ui_misc.text(self.locale, .visual_invalid_data));
                return;
            },
        };
    }

    fn root(self: *const ViewerState) Value {
        return if (self.parsed) |p| p.value else .null;
    }

    pub fn rasterAvailable(self: *const ViewerState) bool {
        return self.graphics_caps.kitty_graphics or self.graphics_caps.sixel;
    }

    /// Raster is used when the terminal supports it and the mode allows it.
    pub fn rasterActive(self: *const ViewerState) bool {
        return self.render_mode != .text and self.rasterAvailable();
    }

    pub fn modeLabel(self: *const ViewerState) []const u8 {
        return if (self.rasterActive())
            i18n.ui_misc.text(self.locale, .visual_mode_image)
        else
            i18n.ui_misc.text(self.locale, .visual_mode_text);
    }

    // --- focus ---

    fn focusables(self: *const ViewerState, a: Allocator) Error![]scene.Focusable {
        return scene.collectFocusables(a, self.root(), &self.local_values);
    }

    /// Resolves the focused element by key, falling back to the index.
    fn focused(self: *ViewerState, list: []const scene.Focusable) ?usize {
        if (list.len == 0) return null;
        if (self.focus_key) |key| {
            for (list, 0..) |f, i| if (std.mem.eql(u8, f.key, key)) {
                self.focus_index = i;
                return i;
            };
        }
        self.focus_index = @min(self.focus_index, list.len - 1);
        return self.focus_index;
    }

    fn setFocus(self: *ViewerState, list: []const scene.Focusable, index: usize) Error!void {
        self.focus_index = index;
        const f = list[index];
        const key = try self.alloc.dupe(u8, f.key);
        if (self.focus_key) |old| self.alloc.free(old);
        self.focus_key = key;
        const item_id: ?[]const u8 = switch (f.kind) {
            .graph_node => str(f.item, "id"),
            .canvas_hit => str(f.item, "hit_id"),
            .control => str(f.item, "id"),
            else => null,
        };
        try replaceOwned(self.alloc, &self.selected_node_id, item_id orelse f.node_key);
        self.follow_focus = true;
    }

    fn cycleFocus(self: *ViewerState, a: Allocator, forward: bool) Error!void {
        const list = try self.focusables(a);
        if (list.len == 0) return;
        const current = self.focused(list);
        const next = if (current) |c|
            (if (forward) (c + 1) % list.len else (c + list.len - 1) % list.len)
        else
            0;
        try self.setFocus(list, next);
    }

    // --- keys ---

    /// Applies one key and returns what the caller must do. Intent slices
    /// are allocated with `alloc`; free them with `ViewerIntent.deinit`.
    pub fn handleKey(self: *ViewerState, alloc: Allocator, event: KeyEvent) !ViewerIntent {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        if (self.filter_editing) return self.filterKey(alloc, a, event);
        if (self.text_editing) return self.textKey(alloc, a, event);
        if (self.confirm_submit) {
            self.confirm_submit = false;
            switch (event.key) {
                .enter => return self.submitPrimary(alloc, a),
                .char => |ch| if (ch == 's') return self.submitPrimary(alloc, a),
                else => {},
            }
            try self.setError(null);
            return .none;
        }
        if (event.ctrl) return .none;

        const list = try self.focusables(a);
        const current = self.focused(list);
        const f: ?scene.Focusable = if (current) |i| list[i] else null;
        switch (event.key) {
            .escape => return .close,
            .tab => try self.cycleFocus(a, !event.shift),
            .backtab => try self.cycleFocus(a, false),
            .up => try self.moveVertical(a, list, f, -1),
            .down => try self.moveVertical(a, list, f, 1),
            .left => return self.adjust(alloc, a, f, -1),
            .right => return self.adjust(alloc, a, f, 1),
            .page_up => self.scrollBy(-@as(isize, @intCast(self.last_body_rows))),
            .page_down => self.scrollBy(@intCast(self.last_body_rows)),
            .home => {
                self.scroll_row = 0;
                self.follow_focus = false;
            },
            .end => {
                self.scroll_row = std.math.maxInt(u32);
                self.follow_focus = false;
            },
            .enter => return self.activate(alloc, a, f, false),
            .backspace => {},
            .char => |ch| switch (ch) {
                'q' => return .close,
                ' ' => return self.activate(alloc, a, f, true),
                'j' => try self.moveVertical(a, list, f, 1),
                'k' => try self.moveVertical(a, list, f, -1),
                'h' => return self.adjust(alloc, a, f, -1),
                'l' => return self.adjust(alloc, a, f, 1),
                '/' => try self.beginFilter(a, list, f),
                'g' => return self.toggleRender(alloc, a),
                's' => try self.askSubmit(a),
                'o' => try self.cycleSort(f, false),
                'O' => try self.cycleSort(f, true),
                else => {},
            },
        }
        return .none;
    }

    fn scrollBy(self: *ViewerState, delta: isize) void {
        self.follow_focus = false;
        if (delta < 0) {
            self.scroll_row -|= @intCast(-delta);
        } else self.scroll_row +|= @intCast(delta);
    }

    fn listLen(self: *ViewerState, a: Allocator, f: scene.Focusable) Error!usize {
        return switch (f.kind) {
            .table => (try scene.tableRows(a, f.node, f.node_key, &self.local_values, self.filter_text.items)).len,
            .log_view => (try scene.logEntries(a, f.node, &self.local_values, self.filter_text.items)).len,
            .tree => (try scene.treeRows(a, f.node, f.node_key, &self.local_values)).len,
            else => 0,
        };
    }

    fn moveVertical(self: *ViewerState, a: Allocator, list: []const scene.Focusable, f: ?scene.Focusable, delta: isize) Error!void {
        const focus = f orelse return self.scrollBy(delta);
        switch (focus.kind) {
            .table, .log_view, .tree => {
                const len = try self.listLen(a, focus);
                if (len == 0) return self.scrollBy(delta);
                const flags = try self.local_values.flagsPtr(self.alloc, focus.node_key);
                const cur = @min(flags.cursor, len - 1);
                flags.cursor = if (delta < 0) cur -| 1 else @min(cur + 1, len - 1);
                self.follow_focus = true;
            },
            .graph_node, .canvas_hit, .control => {
                // Move among the items of the same node.
                const i = self.focus_index;
                if (delta > 0 and i + 1 < list.len and std.mem.eql(u8, list[i + 1].node_key, focus.node_key)) {
                    try self.setFocus(list, i + 1);
                } else if (delta < 0 and i > 0 and std.mem.eql(u8, list[i - 1].node_key, focus.node_key)) {
                    try self.setFocus(list, i - 1);
                } else self.scrollBy(delta);
            },
            .tabs, .collapse => self.scrollBy(delta),
        }
    }

    fn adjust(self: *ViewerState, alloc: Allocator, a: Allocator, f: ?scene.Focusable, delta: i64) !ViewerIntent {
        const focus = f orelse return .none;
        switch (focus.kind) {
            .tabs => {
                const tabs = items(focus.node, "tabs");
                if (tabs.len == 0) return .none;
                const cur = scene.activeTab(focus.node, focus.node_key, &self.local_values);
                const next = if (delta < 0) (cur + tabs.len - 1) % tabs.len else (cur + 1) % tabs.len;
                try self.selectTab(focus, next);
            },
            .collapse => (try self.local_values.flagsPtr(self.alloc, focus.node_key)).open = delta > 0,
            .tree => {
                const rows = try scene.treeRows(a, focus.node, focus.node_key, &self.local_values);
                if (rows.len == 0) return .none;
                const row = rows[@min(self.local_values.flags(focus.node_key).cursor, rows.len - 1)];
                if (row.has_children) (try self.local_values.flagsPtr(self.alloc, row.key)).open = delta > 0;
            },
            .control => return self.adjustControl(alloc, a, focus.item, delta),
            else => {},
        }
        return .none;
    }

    fn selectTab(self: *ViewerState, focus: scene.Focusable, index: usize) Error!void {
        (try self.local_values.flagsPtr(self.alloc, focus.node_key)).tab = index;
        const tabs = items(focus.node, "tabs");
        try replaceOwned(self.alloc, &self.active_tab_id, str(tabs[index], "id") orelse "");
    }

    fn adjustControl(self: *ViewerState, alloc: Allocator, a: Allocator, item: Value, delta: i64) !ViewerIntent {
        const kind = str(item, "kind") orelse "";
        const id = str(item, "id") orelse return .none;
        if (std.mem.eql(u8, kind, "slider")) {
            const lo = num(item, "min") orelse 0;
            const hi = num(item, "max") orelse 100;
            const step = num(item, "step") orelse @max((hi - lo) / 20, 1);
            const v = std.math.clamp(scene.controlNumber(&self.local_values, item) + step * @as(f64, @floatFromInt(delta)), @min(lo, hi), @max(lo, hi));
            try self.local_values.setValue(self.alloc, id, .{ .number = v });
        } else if (std.mem.eql(u8, kind, "select") or std.mem.eql(u8, kind, "radio")) {
            const options = items(item, "options");
            if (options.len == 0) return .none;
            const cur = scene.optionIndex(item, scene.controlText(&self.local_values, item));
            const next = if (delta < 0) (cur + options.len - 1) % options.len else (cur + 1) % options.len;
            try self.local_values.setValue(self.alloc, id, .{ .text = @constCast(str(options[next], "value") orelse "") });
        } else if (std.mem.eql(u8, kind, "stepper")) {
            var step = scene.stepperStep(&self.local_values, item) + delta;
            step = @max(step, 0);
            if (num(item, "total")) |total| step = @min(step, @as(i64, @intFromFloat(total)));
            try self.local_values.setValue(self.alloc, id, .{ .number = @floatFromInt(step) });
            const action = draw.field(item, "action") orelse return .none;
            return self.actionIntent(alloc, a, action, item, &.{
                .{ "id", .{ .string = id } },
                .{ "step", .{ .integer = step } },
                .{ "delta", .{ .integer = delta } },
            });
        } else if (std.mem.eql(u8, kind, "toggle") or std.mem.eql(u8, kind, "checkbox")) {
            try self.local_values.setValue(self.alloc, id, .{ .flag = delta > 0 });
        }
        return .none;
    }

    fn activate(self: *ViewerState, alloc: Allocator, a: Allocator, f: ?scene.Focusable, space: bool) !ViewerIntent {
        const focus = f orelse return .none;
        switch (focus.kind) {
            .tabs => {
                const tabs = items(focus.node, "tabs");
                if (tabs.len == 0) return .none;
                try self.selectTab(focus, (scene.activeTab(focus.node, focus.node_key, &self.local_values) + 1) % tabs.len);
            },
            .collapse => {
                const flags = try self.local_values.flagsPtr(self.alloc, focus.node_key);
                flags.open = !scene.collapseOpen(focus.node, focus.node_key, &self.local_values);
            },
            .table => {
                const rows = try scene.tableRows(a, focus.node, focus.node_key, &self.local_values, self.filter_text.items);
                if (rows.len == 0) return .none;
                if (!(boolean(focus.node, "selectable") orelse true)) return .none;
                const action = draw.field(focus.node, "select_action") orelse return .none;
                const row = rows[@min(self.local_values.flags(focus.node_key).cursor, rows.len - 1)];
                return self.actionIntent(alloc, a, action, .null, &.{.{ "row", row }});
            },
            .log_view => {
                const flags = try self.local_values.flagsPtr(self.alloc, focus.node_key);
                flags.detail = !flags.detail;
            },
            .tree => {
                const rows = try scene.treeRows(a, focus.node, focus.node_key, &self.local_values);
                if (rows.len == 0) return .none;
                const row = rows[@min(self.local_values.flags(focus.node_key).cursor, rows.len - 1)];
                const action = draw.field(focus.node, "select_action");
                if (space or action == null) {
                    if (row.has_children) (try self.local_values.flagsPtr(self.alloc, row.key)).open = !row.expanded;
                    return .none;
                }
                return self.actionIntent(alloc, a, action.?, .null, &.{
                    .{ "id", .{ .string = str(row.node, "id") orelse "" } },
                    .{ "label", .{ .string = str(row.node, "label") orelse "" } },
                    .{ "path", .{ .string = str(row.node, "path") orelse "" } },
                });
            },
            .graph_node => {
                const action = draw.field(focus.node, "select_action") orelse return .none;
                return self.actionIntent(alloc, a, action, .null, &.{.{ "node", .{ .string = str(focus.item, "id") orelse "" } }});
            },
            .canvas_hit => {
                const action = draw.field(focus.node, "click_action") orelse return .none;
                return self.actionIntent(alloc, a, action, .null, &.{.{ "hit_id", .{ .string = str(focus.item, "hit_id") orelse "" } }});
            },
            .control => return self.activateControl(alloc, a, focus.item),
        }
        return .none;
    }

    fn activateControl(self: *ViewerState, alloc: Allocator, a: Allocator, item: Value) !ViewerIntent {
        const kind = str(item, "kind") orelse "";
        const id = str(item, "id") orelse return .none;
        if (boolean(item, "disabled") orelse false) return .none;
        const action = draw.field(item, "action");
        if (std.mem.eql(u8, kind, "button")) {
            return self.actionIntent(alloc, a, action orelse return .none, item, &.{});
        }
        if (std.mem.eql(u8, kind, "toggle") or std.mem.eql(u8, kind, "checkbox")) {
            const next = !scene.controlFlag(&self.local_values, item);
            try self.local_values.setValue(self.alloc, id, .{ .flag = next });
            return self.actionIntent(alloc, a, action orelse return .none, item, &.{ .{ "id", .{ .string = id } }, .{ "value", .{ .bool = next } } });
        }
        if (std.mem.eql(u8, kind, "slider")) {
            const v = scene.controlNumber(&self.local_values, item);
            return self.actionIntent(alloc, a, action orelse return .none, item, &.{ .{ "id", .{ .string = id } }, .{ "value", .{ .float = v } } });
        }
        if (std.mem.eql(u8, kind, "select") or std.mem.eql(u8, kind, "radio")) {
            const v = scene.controlText(&self.local_values, item);
            return self.actionIntent(alloc, a, action orelse return .none, item, &.{ .{ "id", .{ .string = id } }, .{ "value", .{ .string = v } } });
        }
        if (std.mem.eql(u8, kind, "text_input")) {
            if (self.local_values.value(id) == null) try self.local_values.setValue(self.alloc, id, .{ .text = @constCast(str(item, "value") orelse "") });
            self.text_editing = true;
            return .none;
        }
        if (std.mem.eql(u8, kind, "stepper")) {
            if (boolean(item, "can_play") orelse false) {
                const playing = !(boolean(item, "playing") orelse false);
                return self.actionIntent(alloc, a, action orelse return .none, item, &.{ .{ "id", .{ .string = id } }, .{ "playing", .{ .bool = playing } } });
            }
            return self.adjustControl(alloc, a, item, 1);
        }
        return .none;
    }

    fn focusedControl(self: *ViewerState, a: Allocator) Error!?Value {
        const list = try self.focusables(a);
        const i = self.focused(list) orelse return null;
        if (list[i].kind != .control) return null;
        return list[i].item;
    }

    fn textKey(self: *ViewerState, alloc: Allocator, a: Allocator, event: KeyEvent) !ViewerIntent {
        const item = (try self.focusedControl(a)) orelse {
            self.text_editing = false;
            return .none;
        };
        const id = str(item, "id") orelse "";
        const current = scene.controlText(&self.local_values, item);
        switch (event.key) {
            .escape => {
                self.text_editing = false;
                _ = self.local_values.values.orderedRemove(id);
            },
            .enter, .tab => {
                self.text_editing = false;
                // Secrets travel only inside an explicit submit payload.
                if (boolean(item, "secret") orelse false) return .none;
                const action = draw.field(item, "action") orelse return .none;
                return self.actionIntent(alloc, a, action, item, &.{ .{ "id", .{ .string = id } }, .{ "value", .{ .string = current } } });
            },
            .backspace => {
                var end = current.len;
                while (end > 0) {
                    end -= 1;
                    if (current[end] & 0xc0 != 0x80) break;
                }
                try self.local_values.setValue(self.alloc, id, .{ .text = try a.dupe(u8, current[0..end]) });
            },
            .char => |ch| {
                if (event.ctrl or ch < 0x20) return .none;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(ch, &buf) catch return .none;
                try self.local_values.setValue(self.alloc, id, .{ .text = try std.mem.concat(a, u8, &.{ current, buf[0..n] }) });
            },
            else => {},
        }
        return .none;
    }

    fn filterTarget(self: *ViewerState, a: Allocator) Error!?scene.Focusable {
        const list = try self.focusables(a);
        if (self.focused(list)) |i| if (list[i].kind == .table or list[i].kind == .log_view) return list[i];
        for (list) |f| if (f.kind == .table or f.kind == .log_view) return f;
        return null;
    }

    fn beginFilter(self: *ViewerState, a: Allocator, list: []const scene.Focusable, f: ?scene.Focusable) Error!void {
        const target = (try self.filterTarget(a)) orelse {
            // A filterable node with no rows yet (source not loaded) still
            // has no focusable; fall back to any table or log in the scene.
            if (!hasFilterable(self.root(), 0)) {
                try self.setError(i18n.ui_misc.text(self.locale, .visual_nothing_to_filter));
                return;
            }
            self.filter_editing = true;
            return;
        };
        if (self.focus_key == null or f == null or !std.mem.eql(u8, f.?.key, target.key)) {
            for (list, 0..) |item, i| if (std.mem.eql(u8, item.key, target.key)) try self.setFocus(list, i);
        }
        self.filter_editing = true;
        try self.setError(null);
    }

    fn filterKey(self: *ViewerState, alloc: Allocator, a: Allocator, event: KeyEvent) !ViewerIntent {
        switch (event.key) {
            .escape => {
                self.filter_editing = false;
                self.filter_text.clearRetainingCapacity();
            },
            .enter => {
                self.filter_editing = false;
                return self.querySourceFor(alloc, a);
            },
            .backspace => {
                var end = self.filter_text.items.len;
                while (end > 0) {
                    end -= 1;
                    if (self.filter_text.items[end] & 0xc0 != 0x80) break;
                }
                self.filter_text.shrinkRetainingCapacity(end);
            },
            .char => |ch| {
                if (event.ctrl or ch < 0x20) return .none;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(ch, &buf) catch return .none;
                try self.filter_text.appendSlice(self.alloc, buf[0..n]);
            },
            else => {},
        }
        // A new filter starts every list at its first row.
        var it = self.local_values.view.valueIterator();
        while (it.next()) |flags| flags.cursor = 0;
        self.scroll_row = 0;
        return .none;
    }

    /// Source-bound tables and logs search through `_reirin/visual/query`.
    fn querySourceFor(self: *ViewerState, alloc: Allocator, a: Allocator) !ViewerIntent {
        const node = if (try self.filterTarget(a)) |target| target.node else firstSourced(self.root(), 0) orelse return .none;
        if (draw.field(node, "rows") != null or draw.field(node, "entries") != null) return .none;
        const source = str(node, "source") orelse return .none;
        const owned_source = try alloc.dupe(u8, source);
        errdefer alloc.free(owned_source);
        return .{ .query_source = .{ .source = owned_source, .search = try alloc.dupe(u8, self.filter_text.items), .offset = 0 } };
    }

    fn cycleSort(self: *ViewerState, f: ?scene.Focusable, reverse: bool) Error!void {
        const focus = f orelse return;
        if (focus.kind != .table or !(boolean(focus.node, "sortable") orelse true)) return;
        const columns = items(focus.node, "columns");
        if (columns.len == 0) return;
        const flags = try self.local_values.flagsPtr(self.alloc, focus.node_key);
        if (reverse) {
            if (flags.sort_col == null) flags.sort_col = 0;
            flags.sort_desc = !flags.sort_desc;
            return;
        }
        flags.sort_col = if (flags.sort_col) |c| (if (c + 1 < columns.len) c + 1 else null) else 0;
        flags.sort_desc = false;
    }

    fn toggleRender(self: *ViewerState, alloc: Allocator, a: Allocator) !ViewerIntent {
        if (self.rasterActive()) {
            self.render_mode = .text;
            try self.setError(null);
            return .none;
        }
        if (!self.rasterAvailable()) {
            self.render_mode = .text;
            try self.setError(i18n.ui_misc.text(self.locale, .visual_graphics_unavailable));
            return .none;
        }
        self.render_mode = .raster;
        try self.setError(null);
        const id = (try scene.rasterCandidate(a, self.root(), &self.local_values, self.last_raster_cells[0])) orelse return .none;
        if (self.cached_raster_node) |cached| if (std.mem.eql(u8, cached, id)) return .none;
        return self.rasterRequest(alloc, id, self.last_raster_cells);
    }

    fn rasterRequest(self: *ViewerState, alloc: Allocator, id: []const u8, cells: [2]usize) !ViewerIntent {
        try replaceOwned(self.alloc, &self.requested_raster_node, id);
        return .{ .request_raster = .{
            .node_id = try alloc.dupe(u8, id),
            .width_px = @intCast(@min(cells[0] * self.cell_px[0], std.math.maxInt(u32))),
            .height_px = @intCast(@min(cells[1] * self.cell_px[1], std.math.maxInt(u32))),
        } };
    }

    // --- submit ---

    /// The control whose action `s` submits: the first primary submit
    /// button, else the first submit button.
    fn primarySubmit(self: *const ViewerState, a: Allocator) Error!?Value {
        var first: ?Value = null;
        for (try collectControls(a, self.root())) |item| {
            if (!std.mem.eql(u8, str(item, "kind") orelse "", "button")) continue;
            if (boolean(item, "disabled") orelse false) continue;
            const action = draw.field(item, "action") orelse continue;
            if (!std.mem.eql(u8, str(action, "kind") orelse "", "submit")) continue;
            if (std.mem.eql(u8, str(item, "variant") orelse "", "primary")) return item;
            if (first == null) first = item;
        }
        return first;
    }

    fn askSubmit(self: *ViewerState, a: Allocator) Error!void {
        if (self.mode == .passive) {
            try self.setError(i18n.ui_misc.text(self.locale, .visual_read_only));
            return;
        }
        const item = (try self.primarySubmit(a)) orelse {
            try self.setError(i18n.ui_misc.text(self.locale, .visual_no_submit_action));
            return;
        };
        self.confirm_submit = true;
        const label = try draw.sanitize(a, submitLabel(self.locale, item));
        const message = try i18n.ui_misc.allocPrint(a, self.locale, .visual_confirm_submit, .{label});
        try self.setError(message);
    }

    fn submitPrimary(self: *ViewerState, alloc: Allocator, a: Allocator) !ViewerIntent {
        try self.setError(null);
        const item = (try self.primarySubmit(a)) orelse return .none;
        return self.actionIntent(alloc, a, draw.field(item, "action").?, item, &.{});
    }

    /// Turns an ActionSpec into an intent. `extras` are merged over the
    /// action payload; `include_state` adds every control's current value.
    fn actionIntent(self: *ViewerState, alloc: Allocator, a: Allocator, action: Value, item: Value, extras: []const struct { []const u8, Value }) !ViewerIntent {
        const kind = str(action, "kind") orelse "dispatch";
        var payload: std.json.ObjectMap = .empty;
        if (draw.field(action, "payload")) |base| if (base == .object) {
            var it = base.object.iterator();
            while (it.next()) |entry| try payload.put(a, entry.key_ptr.*, entry.value_ptr.*);
        };
        for (extras) |extra| try payload.put(a, extra[0], extra[1]);
        if (std.mem.eql(u8, kind, "submit")) {
            if (self.mode == .passive) {
                try self.setError(i18n.ui_misc.text(self.locale, .visual_read_only));
                return .none;
            }
            if (boolean(action, "include_state") orelse false) {
                try payload.put(a, "state", try self.controlState(a));
            }
            const payload_json = try std.json.Stringify.valueAlloc(alloc, Value{ .object = payload }, .{});
            errdefer alloc.free(payload_json);
            const action_id = try alloc.dupe(u8, str(action, "action_id") orelse str(item, "id") orelse "submit");
            errdefer alloc.free(action_id);
            return .{ .submit_action = .{ .action_id = action_id, .label = try alloc.dupe(u8, submitLabelOf(self.locale, action, item)), .payload_json = payload_json } };
        }
        const event = str(action, "event") orelse {
            try self.setError(i18n.ui_misc.text(self.locale, .visual_unavailable_action));
            return .none;
        };
        const payload_json = try std.json.Stringify.valueAlloc(alloc, Value{ .object = payload }, .{});
        errdefer alloc.free(payload_json);
        return .{ .dispatch = .{ .event = try alloc.dupe(u8, event), .payload_json = payload_json } };
    }

    /// Every control's value with local edits applied, keyed by control id.
    fn controlState(self: *const ViewerState, a: Allocator) Error!Value {
        var out: std.json.ObjectMap = .empty;
        for (try collectControls(a, self.root())) |item| {
            const id = str(item, "id") orelse continue;
            const kind = str(item, "kind") orelse "";
            const v: Value = if (std.mem.eql(u8, kind, "toggle") or std.mem.eql(u8, kind, "checkbox"))
                .{ .bool = scene.controlFlag(&self.local_values, item) }
            else if (std.mem.eql(u8, kind, "slider"))
                .{ .float = scene.controlNumber(&self.local_values, item) }
            else if (std.mem.eql(u8, kind, "stepper"))
                .{ .integer = scene.stepperStep(&self.local_values, item) }
            else if (std.mem.eql(u8, kind, "select") or std.mem.eql(u8, kind, "radio") or std.mem.eql(u8, kind, "text_input")) blk: {
                // An interactive submit becomes a transcript user block, so
                // secrets travel only when resolving a blocking interaction.
                if ((boolean(item, "secret") orelse false) and self.mode != .blocking) continue;
                break :blk .{ .string = scene.controlText(&self.local_values, item) };
            } else continue;
            try out.put(a, id, v);
        }
        return .{ .object = out };
    }

    // --- frame ---

    /// Renders one full frame of `rows` × `cols` cells.
    pub fn renderFrame(self: *ViewerState, alloc: Allocator, rows: u16, cols: u16, theme: shared_theme.Theme) !FrameOutput {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const pal = draw.Palette.init(theme);
        const width: usize = cols;
        const height: usize = rows;

        var screen: std.ArrayList([]const u8) = .empty;
        if (width < 20 or height < 6) {
            const too_small = i18n.ui_misc.text(self.locale, .visual_window_too_small);
            const close_hint = i18n.ui_misc.text(self.locale, .visual_hint_close);
            const inline_need = display_width.visibleWidth(too_small) + 2 + display_width.visibleWidth(close_hint);
            var line = draw.Line.init(a, width);
            if (height == 1 or width >= inline_need) {
                try line.putEllipsis(pal.secondary, too_small);
                if (line.room() >= 2 + display_width.visibleWidth(close_hint)) {
                    try line.pad(2);
                    try line.put(pal.tertiary, close_hint);
                }
                try screen.append(a, line.slice());
            } else {
                try line.putEllipsis(pal.secondary, too_small);
                try screen.append(a, line.slice());
                var hint_line = draw.Line.init(a, width);
                try hint_line.putEllipsis(pal.tertiary, close_hint);
                try screen.append(a, hint_line.slice());
            }
            return .{ .text_ansi = try compose(alloc, screen.items, height) };
        }

        const list = try self.focusables(a);
        const focus_i = self.focused(list);
        const focus: ?scene.Focusable = if (focus_i) |i| list[i] else null;

        try self.header(a, &screen, pal, width);
        const banner = try self.bannerText(a, focus);
        if (banner) |b| {
            var line = draw.Line.init(a, width);
            try line.put(pal.accent, "› ");
            try line.putEllipsis(pal.primary, b);
            try screen.append(a, line.slice());
        }
        const footer_rows: usize = 3;
        const body_top = screen.items.len;
        const body_rows = height -| (body_top + footer_rows);
        self.last_body_rows = @max(body_rows, 1);

        const margin: usize = 2;
        const body_width = width -| (2 * margin);
        const raster_on = self.rasterActive();
        // The render mode only matters when this terminal can draw images
        // and the scene has something to draw as one.
        const has_raster = self.rasterAvailable() and (try scene.rasterCandidate(a, self.root(), &self.local_values, body_width)) != null;
        const body = try scene.render(a, self.root(), body_width, pal, &self.local_values, .{
            .focus = if (focus) |f| f.key else null,
            .filter = self.filter_text.items,
            .raster_enabled = raster_on,
            .suppress_title = self.title,
            .raster_ready_id = if (self.cached_raster_seq != null) self.cached_raster_node else null,
        });
        const total = body.len();
        const max_scroll = total -| body_rows;
        if (self.follow_focus) if (body.focus) |row| {
            if (row < self.scroll_row) self.scroll_row = row;
            if (row >= self.scroll_row + body_rows) self.scroll_row = row + 1 - body_rows;
        };
        self.scroll_row = @min(self.scroll_row, max_scroll);
        const pad = try a.alloc(u8, margin);
        @memset(pad, ' ');
        for (0..body_rows) |r| {
            const index = self.scroll_row + r;
            const row = if (index < total) body.items.items[index] else "";
            try screen.append(a, if (row.len == 0) "" else try std.mem.concat(a, u8, &.{ pad, row }));
        }
        try self.footer(a, &screen, pal, width, .{ .list = list, .focus = focus, .total = total, .body_rows = body_rows, .has_raster = has_raster });

        var out: FrameOutput = .{ .text_ansi = try compose(alloc, screen.items, height) };
        errdefer alloc.free(out.text_ansi);

        // Raster viewport: place the cached sequence when the whole rect is
        // on screen, otherwise request it once.
        var placed = false;
        if (raster_on) if (body.raster) |rect| {
            self.last_raster_cells = .{ rect.cols, rect.rows };
            const id = try scene.rasterCandidate(a, self.root(), &self.local_values, body_width);
            if (id) |node_id| {
                const ready = if (self.cached_raster_node) |n| std.mem.eql(u8, n, node_id) and self.cached_raster_seq != null else false;
                const visible = rect.line >= self.scroll_row and rect.line + rect.rows <= self.scroll_row + body_rows;
                if (ready and visible) {
                    const row = body_top + (rect.line - self.scroll_row) + 1;
                    const col = margin + rect.col + 1;
                    var raw: std.ArrayList(u8) = .empty;
                    errdefer raw.deinit(alloc);
                    if (self.graphics_caps.kitty_graphics) try raw.appendSlice(alloc, kitty_delete_all);
                    try raw.print(alloc, "\x1b7\x1b[{d};{d}H", .{ row, col });
                    try raw.appendSlice(alloc, self.cached_raster_seq.?);
                    try raw.appendSlice(alloc, "\x1b8");
                    out.overlay_graphics_raw = try raw.toOwnedSlice(alloc);
                    placed = true;
                } else if (!ready) {
                    const already = if (self.requested_raster_node) |r| std.mem.eql(u8, r, node_id) else false;
                    if (!already) out.intent = try self.rasterRequest(alloc, node_id, .{ rect.cols, rect.rows });
                }
            }
        };
        if (!placed and self.raster_placed and self.graphics_caps.kitty_graphics) {
            out.overlay_graphics_raw = try alloc.dupe(u8, kitty_delete_all);
        }
        self.raster_placed = placed;
        return out;
    }

    /// Bold title, the summary in the dim tone, then a blank row: whitespace
    /// separates chrome from content, no rules or badges.
    fn header(self: *const ViewerState, a: Allocator, screen: *std.ArrayList([]const u8), pal: draw.Palette, width: usize) Error!void {
        if (self.title.len > 0 or self.streaming) {
            const note = if (self.streaming) i18n.ui_misc.text(self.locale, .visual_card_streaming) else "";
            const note_w = if (note.len > 0) 2 + display_width.visibleWidth(note) else 0;
            const keep_note = note.len > 0 and 2 + @min(display_width.visibleWidth(self.title), 24) + note_w <= width;
            var line = draw.Line.init(a, width);
            try line.pad(2);
            if (self.title.len > 0) {
                var title_line = draw.Line.init(a, line.room() -| (if (keep_note) note_w else 0));
                try title_line.putEllipsis(pal.title, self.title);
                try line.putLine(title_line.slice());
            }
            if (keep_note) {
                if (self.title.len > 0) try line.pad(2);
                try line.put(pal.accent, note);
            }
            try screen.append(a, line.slice());
        }
        if (self.summary.len > 0 and !std.mem.eql(u8, self.summary, self.title)) {
            var summary = draw.Line.init(a, @min(width, draw.readable_measure_cells + 2));
            try summary.pad(2);
            try summary.putEllipsis(pal.tertiary, self.summary);
            try screen.append(a, summary.slice());
        }
        try screen.append(a, "");
    }

    fn bannerText(self: *const ViewerState, a: Allocator, focus: ?scene.Focusable) Error!?[]const u8 {
        if (self.filter_editing) return try i18n.ui_misc.allocPrint(a, self.locale, .visual_filter_editing, .{self.filter_text.items});
        if (self.text_editing) {
            if (focus) |f| if (f.kind == .control) {
                return try i18n.ui_misc.allocPrint(a, self.locale, .visual_editing, .{str(f.item, "label") orelse str(f.item, "id") orelse ""});
            };
        }
        if (self.error_banner) |b| return b;
        if (self.filter_text.items.len > 0) return try i18n.ui_misc.allocPrint(a, self.locale, .visual_filter, .{self.filter_text.items});
        return null;
    }

    const FooterInput = struct {
        list: []const scene.Focusable,
        focus: ?scene.Focusable,
        total: usize,
        body_rows: usize,
        has_raster: bool,
    };

    /// The one footer: a blank row, the status row, and the key hints. The
    /// status row names the focused submit control's exact label, never a
    /// scene substitute: it is the anti-spoofing surface.
    fn footer(self: *const ViewerState, a: Allocator, screen: *std.ArrayList([]const u8), pal: draw.Palette, width: usize, in: FooterInput) Error!void {
        try screen.append(a, "");
        const total = in.total;
        const body_rows = in.body_rows;
        const mode_word = if (in.has_raster) self.modeLabel() else "";
        const position = if (total > body_rows)
            try std.fmt.allocPrint(a, "{d}-{d}/{d}", .{ self.scroll_row + 1, @min(self.scroll_row + body_rows, total), total })
        else
            "";
        var lead: []const u8 = "";
        var lead_style = pal.tertiary;
        var subject: []const u8 = "";
        var subject_style = pal.secondary;
        if (in.focus) |f| {
            const action: ?Value = if (f.kind == .control) draw.field(f.item, "action") else null;
            if (action != null and std.mem.eql(u8, str(action.?, "kind") orelse "", "submit")) {
                lead = i18n.ui_misc.text(self.locale, .visual_enter_submits);
                lead_style = pal.accent;
                subject = try std.fmt.allocPrint(a, "\"{s}\"", .{try draw.sanitize(a, submitLabelOf(self.locale, action.?, f.item))});
                subject_style = pal.primary;
            } else {
                subject = try draw.sanitize(a, if (f.kind == .control) str(f.item, "label") orelse str(f.item, "id") orelse "" else focusName(self.locale, f));
            }
        }
        // Metadata shows whole or drops whole, position first, so the exact
        // submit label keeps the room it needs.
        const left_w = 2 + display_width.visibleWidth(lead) + display_width.visibleWidth(subject);
        // The right group is `position    Mode` plus a 2-cell margin.
        const mode_w = display_width.visibleWidth(mode_word);
        var show_position = position.len > 0;
        var show_mode = mode_w > 0;
        if (show_position and left_w + 4 + position.len + (if (show_mode) 4 + mode_w else 0) + 2 > width) show_position = false;
        if (show_mode and left_w + 4 + mode_w + 2 > width) show_mode = false;
        var right_w: usize = 0;
        if (show_position) right_w += position.len;
        if (show_position and show_mode) right_w += 4;
        if (show_mode) right_w += mode_w;
        if (right_w > 0) right_w += 2;
        var left = draw.Line.init(a, width -| (right_w + if (right_w > 0) @as(usize, 4) else 2));
        if (lead.len > 0) try left.put(lead_style, lead);
        if (subject.len > 0) try left.putEllipsis(subject_style, subject);
        var line = draw.Line.init(a, width);
        try line.pad(2);
        try line.putLine(left.slice());
        if (right_w > 0) try line.padTo(width -| right_w);
        if (show_position) {
            try line.put(pal.tertiary, position);
            if (show_mode) try line.pad(4);
        }
        if (show_mode) try line.put(pal.tertiary, mode_word);
        try screen.append(a, line.slice());

        // Only keys that do something here, most important first; groups
        // that do not fit drop whole.
        var groups: std.ArrayList([]const u8) = .empty;
        try groups.append(a, i18n.ui_misc.text(self.locale, .visual_hint_close));
        if (in.list.len > 0) try groups.append(a, i18n.ui_misc.text(self.locale, .visual_hint_focus));
        if (in.focus) |f| if (activatable(f)) try groups.append(a, i18n.ui_misc.text(self.locale, .visual_hint_activate));
        const moves_focus = if (in.focus) |f| f.kind != .tabs and f.kind != .collapse else false;
        if (total > body_rows or moves_focus) try groups.append(a, i18n.ui_misc.text(self.locale, .visual_hint_move));
        if (in.focus) |f| if (adjustable(f)) try groups.append(a, i18n.ui_misc.text(self.locale, .visual_hint_adjust));
        if (hasFilterable(self.root(), 0)) try groups.append(a, i18n.ui_misc.text(self.locale, .visual_hint_filter));
        if (self.mode != .passive and (try self.primarySubmit(a)) != null) try groups.append(a, i18n.ui_misc.text(self.locale, .visual_hint_submit));
        if (in.has_raster) try groups.append(
            a,
            if (self.rasterActive())
                i18n.ui_misc.text(self.locale, .visual_hint_text)
            else
                i18n.ui_misc.text(self.locale, .visual_hint_image),
        );

        var hints = draw.Line.init(a, width);
        try hints.pad(2);
        const gap: usize = if (width >= 100) 5 else 2;
        for (groups.items, 0..) |group, i| {
            const need = display_width.visibleWidth(group) + (if (i > 0) gap else 0);
            if (hints.cells + need > width) break;
            if (i > 0) try hints.pad(gap);
            try hints.put(pal.tertiary, group);
        }
        try screen.append(a, hints.slice());
    }
};

/// Positions every row explicitly and erases to the line end, so the frame
/// never depends on wrapping.
fn compose(alloc: Allocator, screen: []const []const u8, height: usize) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "\x1b[?25l");
    for (0..height) |r| {
        try out.print(alloc, "\x1b[{d};1H", .{r + 1});
        if (r < screen.len) try out.appendSlice(alloc, screen[r]);
        try out.appendSlice(alloc, "\x1b[K");
    }
    return out.toOwnedSlice(alloc);
}

/// Whether Enter or Space does something on the focused element.
fn activatable(f: scene.Focusable) bool {
    return switch (f.kind) {
        .tabs, .collapse, .log_view, .tree => true,
        .table => (boolean(f.node, "selectable") orelse true) and draw.field(f.node, "select_action") != null,
        .graph_node => draw.field(f.node, "select_action") != null,
        .canvas_hit => draw.field(f.node, "click_action") != null,
        .control => blk: {
            if (boolean(f.item, "disabled") orelse false) break :blk false;
            const kind = str(f.item, "kind") orelse "";
            for ([_][]const u8{ "toggle", "checkbox", "text_input", "stepper" }) |k| if (std.mem.eql(u8, kind, k)) break :blk true;
            break :blk draw.field(f.item, "action") != null;
        },
    };
}

/// Whether h/l (or the arrows) change the focused element.
fn adjustable(f: scene.Focusable) bool {
    return switch (f.kind) {
        .tabs, .collapse, .tree => true,
        .control => blk: {
            const kind = str(f.item, "kind") orelse "";
            for ([_][]const u8{ "slider", "select", "radio", "stepper", "toggle", "checkbox" }) |k| if (std.mem.eql(u8, kind, k)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

fn focusName(locale: i18n.Locale, f: scene.Focusable) []const u8 {
    return switch (f.kind) {
        .tabs => i18n.ui_misc.text(locale, .visual_focus_tabs),
        .collapse => str(f.node, "title") orelse i18n.ui_misc.text(locale, .visual_focus_section),
        .table => str(f.node, "title") orelse i18n.ui_misc.text(locale, .visual_focus_table),
        .log_view => str(f.node, "title") orelse i18n.ui_misc.text(locale, .visual_focus_log),
        .tree => str(f.node, "title") orelse i18n.ui_misc.text(locale, .visual_focus_tree),
        .graph_node => str(f.item, "label") orelse str(f.item, "id") orelse i18n.ui_misc.text(locale, .visual_focus_node),
        .canvas_hit => str(f.item, "label") orelse str(f.item, "hit_id") orelse i18n.ui_misc.text(locale, .visual_focus_target),
        .control => str(f.item, "label") orelse i18n.ui_misc.text(locale, .visual_focus_control),
    };
}

fn submitLabel(locale: i18n.Locale, item: Value) []const u8 {
    return submitLabelOf(locale, draw.field(item, "action") orelse .null, item);
}

/// A submit's label is the action's own `label`, else the control label.
fn submitLabelOf(locale: i18n.Locale, action: Value, item: Value) []const u8 {
    return str(action, "label") orelse str(item, "label") orelse str(item, "id") orelse i18n.ui_misc.text(locale, .visual_submit_default);
}

fn replaceOwned(alloc: Allocator, slot: *?[]u8, value: []const u8) Error!void {
    const copy = try alloc.dupe(u8, value);
    if (slot.*) |old| alloc.free(old);
    slot.* = copy;
}

/// Every control item in the scene, visible or not.
fn collectControls(a: Allocator, node: Value) Error![]const Value {
    var out: std.ArrayList(Value) = .empty;
    try controlsInto(a, &out, node, 0);
    return out.items;
}

fn controlsInto(a: Allocator, out: *std.ArrayList(Value), node: Value, depth: usize) Error!void {
    if (depth > 32) return;
    const kind = scene.nodeType(node) orelse return;
    switch (kind) {
        .controls => try out.appendSlice(a, items(node, "items")),
        .stack, .grid => for (items(node, "children")) |child| try controlsInto(a, out, child, depth + 1),
        .split => {
            if (draw.field(node, "primary")) |p| try controlsInto(a, out, p, depth + 1);
            if (draw.field(node, "secondary")) |s| try controlsInto(a, out, s, depth + 1);
        },
        .tabs => for (items(node, "tabs")) |tab| {
            if (draw.field(tab, "content")) |content| try controlsInto(a, out, content, depth + 1);
        },
        .collapse => if (draw.field(node, "content")) |content| try controlsInto(a, out, content, depth + 1),
        else => {},
    }
}

fn hasFilterable(node: Value, depth: usize) bool {
    return firstFilterable(node, depth) != null;
}

fn firstFilterable(node: Value, depth: usize) ?Value {
    if (depth > 32) return null;
    const kind = scene.nodeType(node) orelse return null;
    switch (kind) {
        .table, .log_view => return node,
        .stack, .grid => for (items(node, "children")) |child| {
            if (firstFilterable(child, depth + 1)) |f| return f;
        },
        .split => {
            if (draw.field(node, "primary")) |p| if (firstFilterable(p, depth + 1)) |f| return f;
            if (draw.field(node, "secondary")) |s| if (firstFilterable(s, depth + 1)) |f| return f;
        },
        .tabs => for (items(node, "tabs")) |tab| {
            if (draw.field(tab, "content")) |content| if (firstFilterable(content, depth + 1)) |f| return f;
        },
        .collapse => if (draw.field(node, "content")) |content| return firstFilterable(content, depth + 1),
        else => {},
    }
    return null;
}

fn firstSourced(node: Value, depth: usize) ?Value {
    const f = firstFilterable(node, depth) orelse return null;
    return if (str(f, "source") != null) f else null;
}

const fixtures = @import("fixtures.zig");

const TestViewer = struct {
    arena: std.heap.ArenaAllocator,
    v: ViewerState,

    fn init(mode: []const u8) !TestViewer {
        return initLocale(mode, .en);
    }

    fn initLocale(mode: []const u8, locale: i18n.Locale) !TestViewer {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const block = try fixtures.block(arena.allocator(), fixtures.all_nodes_scene, mode);
        return .{ .arena = arena, .v = try ViewerState.init(std.testing.allocator, block, locale) };
    }

    fn deinit(self: *TestViewer) void {
        self.v.deinit();
        self.arena.deinit();
    }

    fn key(self: *TestViewer, k: Key) !ViewerIntent {
        return self.v.handleKey(std.testing.allocator, .{ .key = k });
    }

    fn char(self: *TestViewer, ch: u21) !ViewerIntent {
        return self.key(.{ .char = ch });
    }

    /// Presses Tab until the focus sits on `focus_key`.
    fn focusOn(self: *TestViewer, focus_key: []const u8) !void {
        for (0..64) |_| {
            if (self.v.focus_key) |k| if (std.mem.eql(u8, k, focus_key)) return;
            const intent = try self.key(.tab);
            intent.deinit(std.testing.allocator);
        }
        return error.TestUnexpectedResult;
    }

    fn frameText(self: *TestViewer, rows: u16, cols: u16, theme: shared_theme.Theme) ![]const u8 {
        const frame = try self.v.renderFrame(std.testing.allocator, rows, cols, theme);
        defer frame.deinit(std.testing.allocator);
        const a = self.arena.allocator();
        return fixtures.joined(a, try fixtures.plainRows(a, frame.text_ansi));
    }

    /// The whole scrollable body at `cols`, by paging through it.
    fn fullText(self: *TestViewer, cols: u16) ![]const u8 {
        const a = self.arena.allocator();
        var all: std.ArrayList(u8) = .empty;
        self.v.scroll_row = 0;
        self.v.follow_focus = false;
        for (0..64) |_| {
            try all.appendSlice(a, try self.frameText(40, cols, draw.neutral_theme));
            const before = self.v.scroll_row;
            self.v.scroll_row += self.v.last_body_rows;
            self.v.follow_focus = false;
            const probe = try self.v.renderFrame(std.testing.allocator, 40, cols, draw.neutral_theme);
            probe.deinit(std.testing.allocator);
            if (self.v.scroll_row == before) break;
        }
        return all.items;
    }
};

test "viewer frames every node type at 120x40 and 60x20 within bounds" {
    var t = try TestViewer.init("interactive");
    defer t.deinit();
    const text_120 = try t.fullText(120);
    const needles = [_][]const u8{
        "Architecture review", "Registry loading paths", "! Hot path", "Files", "degraded",
        "registry.zig",        "[WRN]",
        "└─",
        "11 │",
        "[Graph]",             "registry",
        "▾ Latency",
        "┤",
        "█",
        "Room A",              "Profiler flame graph",
        "[✓] Verbose",
        "━●─",
        "(●) Ascending",
        "‹ All files ›",
        "[◀ Step 2/5 ▶]",
        "[ Apply ]",
    };
    for (needles) |needle| {
        if (std.mem.find(u8, text_120, needle) == null) {
            std.debug.print("missing {s}\n{s}\n", .{ needle, text_120 });
            return error.TestUnexpectedResult;
        }
    }
    for ([_][2]u16{ .{ 40, 120 }, .{ 20, 60 } }) |size| {
        const frame = try t.v.renderFrame(std.testing.allocator, size[0], size[1], shared_theme.reirin_dark);
        defer frame.deinit(std.testing.allocator);
        try std.testing.expect(frame.overlay_graphics_raw == null);
        try std.testing.expect(std.mem.find(u8, frame.text_ansi, "\x1b_G") == null);
        try std.testing.expect(std.mem.find(u8, frame.text_ansi, "\x1bP") == null);
        const rows = try fixtures.plainRows(t.arena.allocator(), frame.text_ansi);
        try std.testing.expectEqual(@as(usize, size[0]), rows.len);
        for (rows) |row| try std.testing.expect(display_width.visibleWidth(row) <= size[1]);
    }
    // The diff lives in the inactive tab until the tab switches.
    try t.focusOn("tabs");
    (try t.char('h')).deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, try t.fullText(60), "+new line") != null);
    try std.testing.expectEqualStrings("t_diff", t.v.active_tab_id.?);
}

test "viewer neutral and NO_COLOR frames carry no color and keep content" {
    var t = try TestViewer.init("interactive");
    defer t.deinit();
    const colored = try t.v.renderFrame(std.testing.allocator, 40, 120, shared_theme.reirin_dark);
    defer colored.deinit(std.testing.allocator);
    const neutral = try t.v.renderFrame(std.testing.allocator, 40, 120, draw.neutral_theme);
    defer neutral.deinit(std.testing.allocator);
    try std.testing.expect(fixtures.hasSgr(colored.text_ansi));
    try std.testing.expect(!fixtures.hasSgr(neutral.text_ansi));
    const a = t.arena.allocator();
    try std.testing.expectEqualStrings(
        try fixtures.joined(a, try fixtures.plainRows(a, colored.text_ansi)),
        try fixtures.joined(a, try fixtures.plainRows(a, neutral.text_ansi)),
    );
    shared_theme.setColorSupport(.none);
    defer shared_theme.setColorSupport(.full);
    const no_color = try t.v.renderFrame(std.testing.allocator, 40, 120, shared_theme.reirin_dark);
    defer no_color.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(neutral.text_ansi, no_color.text_ansi);
}

test "viewer focus cycles with Tab and Shift+Tab and the footer names the focus" {
    var t = try TestViewer.init("interactive");
    defer t.deinit();
    (try t.key(.tab)).deinit(std.testing.allocator);
    const first = try std.testing.allocator.dupe(u8, t.v.focus_key.?);
    defer std.testing.allocator.free(first);
    (try t.key(.tab)).deinit(std.testing.allocator);
    try std.testing.expect(!std.mem.eql(u8, first, t.v.focus_key.?));
    (try t.v.handleKey(std.testing.allocator, .{ .key = .tab, .shift = true })).deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(first, t.v.focus_key.?);
    // The first element starts focused; going back past it wraps to the last.
    (try t.key(.backtab)).deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("files", t.v.focus_key.?);
    (try t.key(.backtab)).deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("form/apply", t.v.focus_key.?);
    const text = try t.frameText(40, 120, draw.neutral_theme);
    try std.testing.expect(std.mem.find(u8, text, "Enter submits \"Apply settings to registry\"") != null);
}

test "viewer slider, toggle, select, and stepper keys edit local values" {
    var t = try TestViewer.init("interactive");
    defer t.deinit();
    try t.focusOn("form/depth");
    (try t.char('l')).deinit(std.testing.allocator);
    (try t.key(.right)).deinit(std.testing.allocator);
    (try t.char('h')).deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(f64, 4), t.v.local_values.value("depth").?.number);
    for (0..20) |_| (try t.char('l')).deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(f64, 10), t.v.local_values.value("depth").?.number);

    try t.focusOn("form/cache");
    const toggled = try t.key(.enter);
    defer toggled.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("set_cache", toggled.dispatch.event);
    try std.testing.expect(std.mem.find(u8, toggled.dispatch.payload_json, "\"value\":true") != null);
    try std.testing.expect(t.v.local_values.value("cache").?.flag);
    try std.testing.expect(std.mem.find(u8, try t.frameText(40, 120, draw.neutral_theme), "› Use cache    ● on") != null);

    try t.focusOn("form/scope");
    (try t.char(' ')).deinit(std.testing.allocator);
    (try t.char('l')).deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("hot", t.v.local_values.value("scope").?.text);

    try t.focusOn("form/step");
    const stepped = try t.char('l');
    defer stepped.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("step", stepped.dispatch.event);
    try std.testing.expect(std.mem.find(u8, stepped.dispatch.payload_json, "\"step\":3") != null);
    try std.testing.expect(std.mem.find(u8, try t.frameText(40, 120, draw.neutral_theme), "[◀ Step 3/5 ▶]") != null);
}

test "viewer submit carries the exact label and needs confirmation for s" {
    var t = try TestViewer.init("blocking");
    defer t.deinit();
    try t.focusOn("form/apply");
    const direct = try t.key(.enter);
    defer direct.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("apply_settings", direct.submit_action.action_id);
    try std.testing.expectEqualStrings("Apply settings to registry", direct.submit_action.label);
    try std.testing.expect(std.mem.find(u8, direct.submit_action.payload_json, "\"depth\":3") != null);
    try std.testing.expect(std.mem.find(u8, direct.submit_action.payload_json, "\"token\":\"hunter2\"") != null);

    try std.testing.expect(try t.char('s') == .none);
    try std.testing.expect(t.v.confirm_submit);
    try std.testing.expect(std.mem.find(u8, try t.frameText(40, 120, draw.neutral_theme), "Submit \"Apply settings to registry\"?") != null);
    const confirmed = try t.char('s');
    defer confirmed.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Apply settings to registry", confirmed.submit_action.label);

    // Any other key cancels the confirmation.
    try std.testing.expect(try t.char('s') == .none);
    try std.testing.expect(try t.char('x') == .none);
    try std.testing.expect(!t.v.confirm_submit);
}

test "viewer submits from interactive mode omit secrets and passive mode refuses" {
    var t = try TestViewer.init("interactive");
    defer t.deinit();
    try t.focusOn("form/apply");
    const intent = try t.key(.enter);
    defer intent.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, intent.submit_action.payload_json, "hunter2") == null);

    var p = try TestViewer.init("passive");
    defer p.deinit();
    try p.focusOn("form/apply");
    try std.testing.expect(try p.key(.enter) == .none);
    try std.testing.expect(try p.char('s') == .none);
    try std.testing.expect(p.v.error_banner != null);
}

test "viewer masks secret text inputs while editing" {
    var t = try TestViewer.init("blocking");
    defer t.deinit();
    try t.focusOn("form/token");
    (try t.key(.enter)).deinit(std.testing.allocator);
    try std.testing.expect(t.v.text_editing);
    // q types into the input rather than closing.
    try std.testing.expect(try t.char('q') == .none);
    (try t.key(.backspace)).deinit(std.testing.allocator);
    (try t.char('Z')).deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("hunter2Z", t.v.local_values.value("token").?.text);
    const text = try t.frameText(40, 120, draw.neutral_theme);
    try std.testing.expect(std.mem.find(u8, text, "hunter2") == null);
    try std.testing.expect(std.mem.find(u8, text, "[••••••••]") != null);
    try std.testing.expect(try t.key(.enter) == .none);
    try std.testing.expect(!t.v.text_editing);
}

test "viewer filter narrows the table and Escape clears it" {
    var t = try TestViewer.init("interactive");
    defer t.deinit();
    try std.testing.expect(try t.char('/') == .none);
    try std.testing.expect(t.v.filter_editing);
    try std.testing.expectEqualStrings("files", t.v.focus_key.?);
    for ("cache") |ch| try std.testing.expect(try t.char(ch) == .none);
    const text = try t.frameText(40, 120, draw.neutral_theme);
    try std.testing.expect(std.mem.find(u8, text, "Filter: cache_") != null);
    try std.testing.expect(std.mem.find(u8, text, "1 of 3 rows match") != null);
    try std.testing.expect(std.mem.find(u8, text, "loader.zig") == null);
    try std.testing.expect(try t.key(.enter) == .none);
    try std.testing.expect(!t.v.filter_editing);
    try std.testing.expectEqualStrings("cache", t.v.filter_text.items);

    // Selecting the filtered row dispatches with that row.
    const picked = try t.key(.enter);
    defer picked.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("pick_file", picked.dispatch.event);
    try std.testing.expect(std.mem.find(u8, picked.dispatch.payload_json, "cache.zig") != null);
    try std.testing.expect(std.mem.find(u8, picked.dispatch.payload_json, "\"from\":\"table\"") != null);

    try std.testing.expect(try t.char('/') == .none);
    try std.testing.expect(try t.key(.escape) == .none);
    try std.testing.expectEqual(@as(usize, 0), t.v.filter_text.items.len);
    try std.testing.expect(try t.key(.escape) == .close);
}

test "viewer table cursor and sort move the selection caret" {
    var t = try TestViewer.init("interactive");
    defer t.deinit();
    try t.focusOn("files");
    (try t.char('j')).deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, try t.frameText(40, 120, draw.neutral_theme), "› loader.zig") != null);
    (try t.char('o')).deinit(std.testing.allocator);
    (try t.char('k')).deinit(std.testing.allocator);
    const text = try t.frameText(40, 120, draw.neutral_theme);
    try std.testing.expect(std.mem.find(u8, text, "Name ▲") != null);
    try std.testing.expect(std.mem.find(u8, text, "› cache.zig") != null);
}

test "viewer graph node focus dispatches its select action" {
    var t = try TestViewer.init("interactive");
    defer t.deinit();
    try t.focusOn("graph/b");
    const text = try t.frameText(40, 120, draw.neutral_theme);
    try std.testing.expect(std.mem.find(u8, text, "downstream  cache") != null);
    try std.testing.expectEqualStrings("b", t.v.selected_node_id.?);
    const intent = try t.key(.enter);
    defer intent.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("inspect_node", intent.submit_action.action_id);
    try std.testing.expect(std.mem.find(u8, intent.submit_action.payload_json, "\"node\":\"b\"") != null);
}

test "viewer canvas targets dispatch the click action" {
    var t = try TestViewer.init("interactive");
    defer t.deinit();
    try t.focusOn("floor/pillar");
    const intent = try t.char(' ');
    defer intent.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("hit", intent.dispatch.event);
    try std.testing.expect(std.mem.find(u8, intent.dispatch.payload_json, "\"hit_id\":\"pillar\"") != null);
}

test "viewer g toggles render mode and places rasters outside the text frame" {
    var t = try TestViewer.init("interactive");
    defer t.deinit();
    try std.testing.expect(try t.char('g') == .none);
    try std.testing.expectEqual(RenderMode.text, t.v.render_mode);
    try std.testing.expect(t.v.error_banner != null);

    t.v.graphics_caps = .{ .kitty_graphics = true };
    const request = try t.char('g');
    defer request.deinit(std.testing.allocator);
    try std.testing.expectEqual(RenderMode.raster, t.v.render_mode);
    try std.testing.expectEqualStrings("heat", request.request_raster.node_id);
    try std.testing.expect(request.request_raster.width_px > 0 and request.request_raster.height_px > 0);
    try std.testing.expectEqualStrings("Image", t.v.modeLabel());

    const seq = try std.testing.allocator.dupe(u8, "\x1b_Ga=T,f=100;AAAA\x1b\\");
    try t.v.setRaster("heat", seq);
    // Scroll the heatmap viewport into view.
    var placed: ?[]u8 = null;
    defer if (placed) |p| std.testing.allocator.free(p);
    for (0..40) |_| {
        const frame = try t.v.renderFrame(std.testing.allocator, 40, 120, shared_theme.reirin_dark);
        defer std.testing.allocator.free(frame.text_ansi);
        frame.intent.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.find(u8, frame.text_ansi, "\x1b_G") == null);
        if (frame.overlay_graphics_raw) |raw| {
            if (std.mem.find(u8, raw, "a=T") != null) {
                placed = raw;
                break;
            }
            std.testing.allocator.free(raw);
        }
        t.v.follow_focus = false;
        t.v.scroll_row += 4;
    }
    try std.testing.expect(placed != null);
    try std.testing.expect(std.mem.startsWith(u8, placed.?, kitty_delete_all ++ "\x1b7\x1b["));

    try std.testing.expect(try t.char('g') == .none);
    try std.testing.expectEqual(RenderMode.text, t.v.render_mode);
    const after = try t.v.renderFrame(std.testing.allocator, 40, 120, shared_theme.reirin_dark);
    defer after.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(kitty_delete_all, after.overlay_graphics_raw.?);
    try std.testing.expect(std.mem.find(u8, try fixtures.joined(t.arena.allocator(), try fixtures.plainRows(t.arena.allocator(), after.text_ansi)), "Text") != null);
}

test "viewer close keys, collapse toggle, and scene updates keep focus" {
    var t = try TestViewer.init("interactive");
    defer t.deinit();
    try std.testing.expect(try t.char('q') == .close);
    try t.focusOn("more");
    (try t.key(.enter)).deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, try t.fullText(120), "▸ Latency") != null);
    try t.v.setScene(fixtures.all_nodes_scene, 8);
    try std.testing.expectEqual(@as(u64, 8), t.v.state_rev);
    try std.testing.expectEqualStrings("more", t.v.focus_key.?);
}

test "viewer source-bound tables query on filter and render fetched rows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene_json =
        \\{"type":"table","id":"big","source":"events","columns":[{"key":"name","label":"Name"}]}
    ;
    var v = try ViewerState.init(std.testing.allocator, try fixtures.block(arena.allocator(), scene_json, "passive"), .en);
    defer v.deinit();
    try std.testing.expect(try v.handleKey(std.testing.allocator, .{ .key = .{ .char = '/' } }) == .none);
    _ = try v.handleKey(std.testing.allocator, .{ .key = .{ .char = 'x' } });
    const query = try v.handleKey(std.testing.allocator, .{ .key = .enter });
    defer query.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("events", query.query_source.source);
    try std.testing.expectEqualStrings("x", query.query_source.search);
    try v.setQueryResult("events", "{\"rows\":[{\"name\":\"xylophone\"}],\"total\":1}");
    const frame = try v.renderFrame(std.testing.allocator, 20, 60, draw.neutral_theme);
    defer frame.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, frame.text_ansi, "xylophone") != null);
}

test "viewer localizes chrome, banners, mode labels, and small-window hint for zh" {
    var t = try TestViewer.initLocale("interactive", .zh);
    defer t.deinit();

    // Small window shows both localized warning and localized close hint.
    const small = try t.frameText(4, 60, draw.neutral_theme);
    try std.testing.expect(std.mem.find(u8, small, "窗口太小") != null);
    try std.testing.expect(std.mem.find(u8, small, "esc/q 关闭") != null);
    const narrow = try t.frameText(10, 16, draw.neutral_theme);
    try std.testing.expect(std.mem.find(u8, narrow, "窗口太小") != null);
    try std.testing.expect(std.mem.find(u8, narrow, "esc/q 关闭") != null);

    // Footer hints and submit anti-spoofing lead are localized.
    try t.focusOn("form/apply");
    const footer_text = try t.frameText(40, 120, draw.neutral_theme);
    try std.testing.expect(std.mem.find(u8, footer_text, "Enter 提交 \"Apply settings to registry\"") != null);
    try std.testing.expect(std.mem.find(u8, footer_text, "esc/q 关闭") != null);
    try std.testing.expect(std.mem.find(u8, footer_text, "tab 焦点") != null);
    try std.testing.expect(std.mem.find(u8, footer_text, "s 提交") != null);

    // Submit confirmation banner is localized.
    try std.testing.expect(try t.char('s') == .none);
    try std.testing.expect(std.mem.find(u8, try t.frameText(40, 120, draw.neutral_theme), "确认提交“Apply settings to registry”？（Enter/s）") != null);
    (try t.char('x')).deinit(std.testing.allocator);

    // Filter banner is localized.
    try std.testing.expect(try t.char('/') == .none);
    try std.testing.expect(try t.char('a') == .none);
    try std.testing.expect(std.mem.find(u8, try t.frameText(40, 120, draw.neutral_theme), "筛选：a_") != null);
    (try t.key(.escape)).deinit(std.testing.allocator);

    // Graphics unavailable banner and mode labels are localized.
    try std.testing.expect(try t.char('g') == .none);
    try std.testing.expectEqualStrings("图形模式不可用", t.v.error_banner.?);
    try std.testing.expectEqualStrings("文本", t.v.modeLabel());
    t.v.graphics_caps = .{ .kitty_graphics = true };
    t.v.render_mode = .raster;
    try std.testing.expectEqualStrings("图像", t.v.modeLabel());

    // Passive read-only banner is localized.
    var p = try TestViewer.initLocale("passive", .zh);
    defer p.deinit();
    try std.testing.expect(try p.char('s') == .none);
    try std.testing.expectEqualStrings("只读视图", p.v.error_banner.?);
}
