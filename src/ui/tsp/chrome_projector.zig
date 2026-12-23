//! Projects Reirin chrome (the `dock` and `layer` regions of the inline
//! surface, and full screen views) into minimal incremental TSP frame ops,
//! and decodes the pointer and control events Tern sends back for them.
//!
//! Each frame is built as a small node tree. The projector keeps the last
//! emitted tree of every region together with its Wyhash, so an unchanged
//! frame emits zero ops. Changed trees are diffed by node id: kept nodes are
//! patched with `text` and `set` ops (only the props that changed), new
//! nodes are added in place and stale ones deleted. `dock.ed` therefore
//! stays mounted across keystrokes, preserving Tern's IME, selection and
//! scroll state.
//!
//! Op sinks are duck typed: `pushRawOp(op_json: []const u8) !void`, called
//! once per op with bytes that are valid only for the duration of the call.

const std = @import("std");
const MotionLevel = @import("../../core/config/motion_level.zig").MotionLevel;
const transcript_projector = @import("transcript_projector.zig");
const Allocator = std.mem.Allocator;

// View models. Plain data; every string is borrowed for the sync call.

pub const EditorDecor = struct { from_u16: usize, to_u16: usize, style: []const u8 };

pub const StatusSeg = struct {
    id: []const u8,
    text: []const u8,
    icon: ?[]const u8 = null,
    tone: ?[]const u8 = null,
    side_right: bool = false,
    priority: i32 = 0,
    min_w: ?[]const u8 = null,
    click_act: ?[]const u8 = null,
};

pub const ActivityItem = struct { label: []const u8, detail: []const u8 = "", tone: ?[]const u8 = null, age_ms: ?i64 = null };

pub const DockModel = struct {
    motion_level: MotionLevel = .full,
    activity_marker: []const u8 = "·",
    activity_label: ?[]const u8 = null,
    activity_age_ms: ?i64 = null,
    activity_skip_label: ?[]const u8 = null,
    activities: []const ActivityItem = &.{},
    /// Reconnect, unreachable, compaction or danger warning.
    banner_tone: ?[]const u8 = null,
    banner_text: ?[]const u8 = null,
    queued_prompts: []const []const u8 = &.{},
    composer_visible: bool = true,
    editor_text: []const u8 = "",
    editor_cursor_u16: usize = 0,
    editor_anchor_u16: ?usize = null,
    editor_decor: []const EditorDecor = &.{},
    editor_ghost: []const u8 = "",
    editor_placeholder: []const u8 = "Ask anything",
    editor_sendable: bool = true,
    editor_readonly: bool = false,
    editor_focused: bool = true,
    status_segs: []const StatusSeg = &.{},
};

pub const CompletionItem = struct { id: []const u8, label: []const u8, detail: []const u8 = "", value: []const u8 = "", icon: ?[]const u8 = null };

pub const ApprovalModel = struct {
    interaction_id: []const u8,
    tool_name: []const u8,
    title: []const u8,
    target: []const u8,
    target_kind: []const u8 = "command",
    question: []const u8,
    allow_always: bool = true,
    selected_scope: []const u8 = "once",
    detail_text: ?[]const u8 = null,
    diff_path: ?[]const u8 = null,
    diff_text: ?[]const u8 = null,
};

pub const QuestionOption = struct { id: []const u8, label: []const u8, detail: []const u8 = "", selected: bool = false };

pub const QuestionModel = struct {
    interaction_id: []const u8,
    title: []const u8,
    prompt: []const u8,
    multi: bool = false,
    secret: bool = false,
    options: []const QuestionOption = &.{},
    freeform_text: []const u8 = "",
    freeform_cursor_u16: usize = 0,
    allow_other: bool = false,
    submit_label: []const u8 = "Submit",
};

pub const CatalogRow = struct {
    id: []const u8,
    label: []const u8,
    detail: []const u8 = "",
    value: []const u8 = "",
    icon: ?[]const u8 = null,
    tone: ?[]const u8 = null,
    selected: bool = false,
    disabled: bool = false,
};

pub const CatalogTab = struct { id: []const u8, label: []const u8, active: bool = false };

pub const CatalogKind = enum { picker, prefs, compact };

pub const CatalogModel = struct {
    kind: CatalogKind,
    title: []const u8,
    query: []const u8 = "",
    query_cursor_u16: usize = 0,
    tabs: []const CatalogTab = &.{},
    rows: []const CatalogRow = &.{},
    selected_id: ?[]const u8 = null,
    preview_md: ?[]const u8 = null,
    empty_text: []const u8 = "No items",
};

pub const CompletionModel = struct {
    filter: []const u8,
    items: []const CompletionItem,
    selected_id: ?[]const u8,
    loading: bool = false,
};

pub const LayerModel = union(enum) {
    none,
    completion: CompletionModel,
    approval: ApprovalModel,
    question: QuestionModel,
    catalog: CatalogModel,
};

const TranscriptScreen = struct {
    title: []const u8,
    blocks: []const std.json.Value,
    supports_sections: bool = true,
};

pub const ScreenModel = union(enum) {
    none,
    visual: struct { visual_id: []const u8, title: []const u8, body_node_json: []const u8 },
    full_transcript: TranscriptScreen,
    crew: struct {
        active_tab: []const u8,
        tabs: []const CatalogTab,
        /// Props object of a `stats` node, emitted verbatim.
        stats_json: ?[]const u8 = null,
        /// Registered blob id of an image shown above the rows.
        image_blob: ?[]const u8 = null,
        rows: []const CatalogRow = &.{},
    },
    file_approval: ApprovalModel,
};

/// Open parameters of the surface that hosts `buildScreenFrameOps` frames.
pub const screen_mode = "screen";
pub const screen_font = "sans";

pub const Options = struct {
    /// Id of the inline surface; the `dock` and `layer` regions are its children.
    sf_id: []const u8,
    /// Hello feature `aside`: a `prefs` node in `layer` docks beside the pane.
    supports_aside: bool = false,
    reduce_motion: bool = false,
    supports_spinner: bool = true,
    supports_shimmer: bool = true,
};

// Node tree.

const Node = struct {
    id: []const u8,
    k: []const u8 = "col",
    /// Props JSON object, excluding the primary text.
    props: []const u8 = "{}",
    /// Primary text, patched with `text` ops.
    text: ?[]const u8 = null,
    children: []const Node = &.{},
    /// Verbatim screen node JSON; an archive block is replaced if this changes.
    raw: ?[]const u8 = null,
    /// A ticking `elapsed`: props are only re-sent when `age` moves backwards.
    sticky: bool = false,

    pub fn jsonStringify(n: Node, jw: anytype) !void {
        if (n.raw) |raw| return jw.print("{s}", .{raw});
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(n.id);
        try jw.objectField("k");
        try jw.write(n.k);
        try jw.objectField("p");
        if (n.text) |text| {
            try jw.beginWriteRaw();
            try jw.writer.writeAll("{\"text\":");
            try std.json.Stringify.encodeJsonString(text, .{}, jw.writer);
            if (n.props.len > 2) try jw.writer.writeByte(',');
            try jw.writer.writeAll(n.props[1..]);
            jw.endWriteRaw();
        } else try jw.print("{s}", .{n.props});
        if (n.children.len > 0) {
            try jw.objectField("c");
            try jw.write(n.children);
        }
        try jw.endObject();
    }
};

const Tree = struct {
    arena: std.heap.ArenaAllocator,
    root: Node,
    hash: u64,
};

fn hashInto(h: *std.hash.Wyhash, n: Node) void {
    h.update(n.id);
    h.update(&.{0});
    h.update(n.k);
    h.update(&.{0});
    if (!n.sticky) h.update(n.props);
    h.update(&.{0});
    if (n.text) |t| {
        h.update(&.{1});
        h.update(t);
    }
    if (n.raw) |r| h.update(r);
    h.update(std.mem.asBytes(&n.children.len));
    for (n.children) |c| hashInto(h, c);
}

fn hashNode(n: Node) u64 {
    var h = std.hash.Wyhash.init(0);
    hashInto(&h, n);
    return h.final();
}

fn containsId(n: Node, id: []const u8) bool {
    if (std.mem.eql(u8, n.id, id)) return true;
    for (n.children) |c| if (containsId(c, id)) return true;
    return false;
}

// Op emission and diffing.

const Ctx = struct {
    gpa: Allocator,
    scratch: Allocator,
    focus_want: ?[]const u8 = null,
    focus_added: bool = false,
};

fn emitOp(gpa: Allocator, sink: anytype, op: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(gpa, op, .{});
    defer gpa.free(bytes);
    try sink.pushRawOp(bytes);
}

fn addNode(ctx: *Ctx, sink: anytype, n: *const Node, parent: []const u8, before: ?[]const u8) !void {
    if (ctx.focus_want) |want| {
        if (containsId(n.*, want)) ctx.focus_added = true;
    }
    try emitOp(ctx.gpa, sink, .{ "add", n.id, parent, before, n.* });
}

fn valueEql(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |x| x == b.bool,
        .integer => |x| x == b.integer,
        .float => |x| x == b.float,
        .number_string => |x| std.mem.eql(u8, x, b.number_string),
        .string => |x| std.mem.eql(u8, x, b.string),
        .array => |x| blk: {
            if (x.items.len != b.array.items.len) break :blk false;
            for (x.items, b.array.items) |p, q| if (!valueEql(p, q)) break :blk false;
            break :blk true;
        },
        .object => |x| blk: {
            if (x.count() != b.object.count()) break :blk false;
            var it = x.iterator();
            while (it.next()) |e| {
                const other = b.object.get(e.key_ptr.*) orelse break :blk false;
                if (!valueEql(e.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

/// Emits `set` with only the changed keys; removed keys are sent as null.
fn emitSet(ctx: *Ctx, sink: anytype, n: *const Node, old_props: []const u8) !void {
    const old_v = try std.json.parseFromSliceLeaky(std.json.Value, ctx.scratch, old_props, .{});
    const new_v = try std.json.parseFromSliceLeaky(std.json.Value, ctx.scratch, n.props, .{});
    if (old_v != .object or new_v != .object) return error.InvalidProps;
    if (n.sticky) {
        const old_age = old_v.object.get("age") orelse return;
        const new_age = new_v.object.get("age") orelse return;
        if (old_age == .integer and new_age == .integer and new_age.integer >= old_age.integer) return;
    }

    var out: std.Io.Writer.Allocating = .init(ctx.gpa);
    defer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginArray();
    try jw.write("set");
    try jw.write(n.id);
    try jw.beginObject();
    var changed = false;
    var it = new_v.object.iterator();
    while (it.next()) |e| {
        if (old_v.object.get(e.key_ptr.*)) |old| {
            if (valueEql(old, e.value_ptr.*)) continue;
        }
        try jw.objectField(e.key_ptr.*);
        try jw.write(e.value_ptr.*);
        changed = true;
    }
    var old_it = old_v.object.iterator();
    while (old_it.next()) |e| {
        if (new_v.object.contains(e.key_ptr.*)) continue;
        try jw.objectField(e.key_ptr.*);
        try jw.write(@as(?u8, null));
        changed = true;
    }
    try jw.endObject();
    try jw.endArray();
    if (changed) try sink.pushRawOp(out.written());
}

fn diffText(ctx: *Ctx, sink: anytype, id: []const u8, old: ?[]const u8, new: ?[]const u8) !void {
    const o = old orelse "";
    const n = new orelse "";
    if (std.mem.eql(u8, o, n)) return;
    if (n.len > o.len and std.mem.startsWith(u8, n, o)) {
        try emitOp(ctx.gpa, sink, .{ "text", id, "append", n[o.len..] });
    } else {
        try emitOp(ctx.gpa, sink, .{ "text", id, "replace", n });
    }
}

/// `old` and `new` share id and kind. Text goes first so a following
/// `cursor` is clamped against the new text. The error set is explicit
/// because diffing recurses through `diffChildren`.
fn diffNode(ctx: *Ctx, sink: anytype, old: *const Node, new: *const Node) anyerror!void {
    try diffText(ctx, sink, new.id, old.text, new.text);
    if (!std.mem.eql(u8, old.props, new.props)) try emitSet(ctx, sink, new, old.props);
    try diffChildren(ctx, sink, old, new);
}

fn canReuse(old: *const Node, new: *const Node) bool {
    if (!std.mem.eql(u8, old.id, new.id) or !std.mem.eql(u8, old.k, new.k)) return false;
    if (old.raw) |raw| return if (new.raw) |next| std.mem.eql(u8, raw, next) else false;
    return new.raw == null;
}

fn sameShape(a: []const Node, b: []const Node) bool {
    if (a.len != b.len) return false;
    for (a, b) |*x, *y| {
        if (!canReuse(x, y)) return false;
    }
    return true;
}

fn diffChildren(ctx: *Ctx, sink: anytype, old: *const Node, new: *const Node) !void {
    const olds = old.children;
    const news = new.children;
    if (sameShape(olds, news)) {
        for (olds, news) |*o, *n| try diffNode(ctx, sink, o, n);
        return;
    }

    var index: std.StringHashMapUnmanaged(usize) = .empty;
    for (olds, 0..) |c, i| try index.put(ctx.scratch, c.id, i);
    const match = try ctx.scratch.alloc(?usize, news.len);
    const kept = try ctx.scratch.alloc(bool, olds.len);
    @memset(kept, false);
    for (news, match) |*n, *m| {
        m.* = null;
        const i = index.get(n.id) orelse continue;
        if (!canReuse(&olds[i], n)) continue;
        m.* = i;
        kept[i] = true;
    }
    for (olds, kept) |c, keep| {
        if (!keep) try emitOp(ctx.gpa, sink, .{ "del", c.id });
    }

    var ordered = true;
    var last: ?usize = null;
    for (match) |m| {
        const i = m orelse continue;
        if (last) |l| {
            if (i < l) ordered = false;
        }
        last = i;
    }

    // Walk backwards so every `before` names a node that is already placed.
    var next: ?[]const u8 = null;
    var i = news.len;
    while (i > 0) {
        i -= 1;
        const n = &news[i];
        if (match[i] == null) {
            try addNode(ctx, sink, n, new.id, next);
        } else if (!ordered) {
            try emitOp(ctx.gpa, sink, .{ "move", n.id, new.id, next });
        }
        next = n.id;
    }
    for (news, match) |*n, m| {
        if (m) |oi| try diffNode(ctx, sink, &olds[oi], n);
    }
}

// Builders.

const Span = struct { t: []const u8, s: ?[]const u8 = null };
const Actions = struct { click: []const u8 };
const MinW = struct { w: []const u8 };
const Lines = struct { lines: u32 };
const TabItem = struct { id: []const u8, label: []const u8 };
const Scope = struct { id: []const u8, label: []const u8 };

const scopes_all = [_]Scope{
    .{ .id = "once", .label = "Once" },
    .{ .id = "session", .label = "This session" },
    .{ .id = "always", .label = "Always" },
};

fn props(a: Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
}

fn childId(a: Allocator, parent: []const u8, id: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ parent, ".", id });
}

fn nonEmpty(s: []const u8) ?[]const u8 {
    return if (s.len == 0) null else s;
}

fn spansNode(a: Allocator, id: []const u8, spans: []const Span) !Node {
    return .{ .id = id, .k = "text", .props = try props(a, .{ .spans = spans }) };
}

fn tabItems(a: Allocator, tabs: []const CatalogTab) !struct { items: []const TabItem, active: ?[]const u8 } {
    const items = try a.alloc(TabItem, tabs.len);
    var active: ?[]const u8 = null;
    for (tabs, items) |t, *item| {
        item.* = .{ .id = t.id, .label = t.label };
        if (t.active) active = t.id;
    }
    return .{ .items = items, .active = active };
}

fn buildDock(a: Allocator, d: DockModel, layer: LayerModel, opts: Options) !Node {
    var kids: std.ArrayList(Node) = .empty;
    if (d.activity_label) |label| {
        var row: std.ArrayList(Node) = .empty;
        const level = if (opts.reduce_motion or layer == .approval or layer == .question) .off else d.motion_level;
        const shimmer = level == .full and opts.supports_shimmer;
        const spin = level != .off and !shimmer and opts.supports_spinner;
        // Only one moving indicator: subtle animates the glyph; full sweeps the label.
        try row.append(a, if (spin)
            .{ .id = "dock.act.sp", .k = "spinner", .props = try props(a, .{ .style = "dots", .tone = "accent" }) }
        else
            .{ .id = "dock.act.sp", .k = "text", .props = try props(a, .{ .text = d.activity_marker, .tone = "accent" }) });
        try row.append(a, if (shimmer)
            .{ .id = "dock.act.sh", .k = "shimmer", .props = try props(a, .{ .text = label }) }
        else
            .{ .id = "dock.act.sh", .k = "text", .props = try props(a, .{ .text = label, .tone = "muted" }) });
        if (d.activity_age_ms) |age| {
            try row.append(a, .{ .id = "dock.act.el", .k = "elapsed", .props = try props(a, .{ .age = age }), .sticky = true });
        }
        if (d.activity_skip_label) |skip_label| {
            try row.append(a, .{
                .id = "dock.act.skip",
                .k = "button",
                .props = try props(a, .{ .text = skip_label, .variant = "quiet", .size = "sm", .actions = Actions{ .click = "dock:skip" } }),
            });
        }
        try kids.append(a, .{ .id = "dock.act", .k = "row", .props = try props(a, .{ .gap = "sm", .@"align" = "center", .role = "reirin.dock-item" }), .children = row.items });
    }
    if (d.activities.len > 0) {
        const rows = try a.alloc(Node, d.activities.len);
        for (d.activities, rows, 0..) |act, *row, i| {
            const id = try std.fmt.allocPrint(a, "dock.acts.{d}", .{i});
            var parts: std.ArrayList(Node) = .empty;
            var spans: std.ArrayList(Span) = .empty;
            try spans.append(a, .{ .t = act.label, .s = act.tone });
            if (act.detail.len > 0) try spans.appendSlice(a, &.{ .{ .t = " " }, .{ .t = act.detail, .s = "muted" } });
            try parts.append(a, try spansNode(a, try childId(a, id, "t"), spans.items));
            if (act.age_ms) |age| {
                try parts.append(a, .{ .id = try childId(a, id, "el"), .k = "elapsed", .props = try props(a, .{ .age = age }), .sticky = true });
            }
            row.* = .{ .id = id, .k = "row", .props = try props(a, .{ .gap = "sm" }), .children = parts.items };
        }
        try kids.append(a, .{ .id = "dock.acts", .props = try props(a, .{ .gap = "xs", .role = "reirin.dock-item" }), .children = rows });
    }
    if (d.banner_text) |text| {
        const tone = d.banner_tone orelse "warning";
        if (std.mem.eql(u8, tone, "warning") or std.mem.eql(u8, tone, "error")) {
            const body = try a.dupe(Node, &.{.{ .id = "dock.ban.t", .k = "text", .props = try props(a, .{ .text = text }) }});
            try kids.append(a, .{ .id = "dock.ban", .k = "card", .props = try props(a, .{ .tone = tone, .role = "reirin.dock-item" }), .children = body });
        } else {
            try kids.append(a, .{ .id = "dock.ban", .k = "text", .props = try props(a, .{ .text = text, .tone = "muted", .role = "reirin.dock-item" }) });
        }
    }
    if (d.queued_prompts.len > 0) {
        const lines = try a.alloc(Node, d.queued_prompts.len);
        for (d.queued_prompts, lines, 0..) |prompt, *line, i| {
            line.* = try spansNode(a, try std.fmt.allocPrint(a, "dock.q.{d}", .{i}), &.{ .{ .t = "Queued ", .s = "dim" }, .{ .t = prompt, .s = "muted" } });
        }
        try kids.append(a, .{ .id = "dock.q", .props = try props(a, .{ .gap = "xs", .role = "reirin.dock-item" }), .children = lines });
    }
    if (d.composer_visible) {
        const Decor = struct { from: usize, to: usize, s: []const u8 };
        const EdBtn = struct { act: []const u8, icon: []const u8, variant: []const u8, title: []const u8 };
        const decor = try a.alloc(Decor, d.editor_decor.len);
        for (d.editor_decor, decor) |src, *dst| dst.* = .{ .from = src.from_u16, .to = src.to_u16, .s = src.style };
        const btns = [_]EdBtn{.{ .act = "send", .icon = "arrow-up", .variant = "primary", .title = "Send" }};
        try kids.append(a, .{ .id = "dock.ed", .k = "editor", .text = d.editor_text, .props = try props(a, .{
            .cursor = d.editor_cursor_u16,
            .anchor = d.editor_anchor_u16,
            .decor = decor,
            .ghost = d.editor_ghost,
            .placeholder = d.editor_placeholder,
            .sendable = d.editor_sendable,
            .readonly = d.editor_readonly,
            .variant = "field",
            .maxLines = @as(u32, 8),
            .role = "reirin.composer",
            .buttons = if (d.editor_sendable) @as(?[]const EdBtn, &btns) else null,
        }) });
    }
    if (d.status_segs.len > 0) {
        const segs = try a.alloc(Node, d.status_segs.len);
        for (d.status_segs, segs) |s, *seg| {
            seg.* = .{ .id = try childId(a, "dock.bar", s.id), .k = "seg", .props = try props(a, .{
                .text = s.text,
                .icon = s.icon,
                .tone = s.tone,
                .side = if (s.side_right) @as(?[]const u8, "right") else null,
                .priority = s.priority,
                .min = if (s.min_w) |w| @as(?MinW, .{ .w = w }) else null,
                .actions = if (s.click_act) |act| @as(?Actions, .{ .click = act }) else null,
            }) };
        }
        try kids.append(a, .{ .id = "dock.bar", .k = "status", .props = try props(a, .{ .transparent = true, .role = "reirin.status" }), .children = segs });
    }
    return .{ .id = "dock", .children = kids.items };
}

fn approvalNode(a: Allocator, id: []const u8, m: ApprovalModel) !Node {
    var kids: std.ArrayList(Node) = .empty;
    if (m.detail_text) |detail| try kids.append(a, .{ .id = try childId(a, id, "detail"), .k = "md", .text = detail });
    if (m.diff_text) |diff| {
        try kids.append(a, .{ .id = try childId(a, id, "diff"), .k = "diff", .props = try props(a, .{ .path = m.diff_path, .text = diff }) });
    }
    return .{ .id = id, .k = "tool", .children = kids.items, .props = try props(a, .{
        .name = nonEmpty(m.tool_name),
        .title = m.title,
        .target = nonEmpty(m.target),
        .targetKind = m.target_kind,
        .status = "ask",
        .confirm = "scopes",
        .ask = .{
            .text = nonEmpty(m.question),
            .scope = m.selected_scope,
            .scopes = if (m.allow_always) scopes_all[0..] else scopes_all[0..2],
        },
    }) };
}

fn completionLayer(a: Allocator, c: CompletionModel) !Node {
    const items = try a.alloc(Node, c.items.len);
    for (c.items, items) |item, *node| {
        node.* = .{ .id = try childId(a, "layer.comp", item.id), .k = "item", .props = try props(a, .{
            .label = item.label,
            .detail = nonEmpty(item.detail),
            .value = nonEmpty(item.value),
            .icon = item.icon,
        }) };
    }
    const selected = if (c.selected_id) |id| try childId(a, "layer.comp", id) else null;
    const list = try a.dupe(Node, &.{.{ .id = "layer.comp", .k = "list", .children = items, .props = try props(a, .{
        .filter = c.filter,
        .selected = selected,
        .max = Lines{ .lines = 8 },
        .empty = if (c.loading) @as(?[]const Span, &.{.{ .t = "Loading", .s = "muted" }}) else null,
    }) }});
    return .{ .id = "layer.ov", .k = "overlay", .children = list, .props = try props(a, .{
        .anchor = .{ .caret = "dock.ed" },
        .size = "sm",
    }) };
}

fn questionHasInput(q: QuestionModel) bool {
    return q.allow_other or q.secret or q.options.len == 0;
}

fn questionLayer(a: Allocator, q: QuestionModel) !Node {
    var kids: std.ArrayList(Node) = .empty;
    try kids.append(a, .{ .id = "layer.q.md", .k = "md", .text = q.prompt });
    if (q.options.len > 0) {
        const items = try a.alloc(Node, q.options.len);
        var selected: ?[]const u8 = null;
        for (q.options, items) |opt, *node| {
            const id = try childId(a, "layer.q.list", opt.id);
            if (opt.selected and !q.multi and selected == null) selected = id;
            node.* = .{ .id = id, .k = "item", .props = try props(a, .{
                .label = opt.label,
                .detail = nonEmpty(opt.detail),
                .icon = if (q.multi) @as(?[]const u8, if (opt.selected) "check" else "circle") else null,
            }) };
        }
        try kids.append(a, .{ .id = "layer.q.list", .k = "list", .children = items, .props = try props(a, .{ .selected = selected }) });
    }
    if (questionHasInput(q)) {
        try kids.append(a, .{ .id = "layer.q.in", .k = "input", .text = q.freeform_text, .props = try props(a, .{
            .cursor = q.freeform_cursor_u16,
            .secret = q.secret,
            .placeholder = "Type an answer",
        }) });
    }
    const ok = Node{ .id = "layer.q.ok", .k = "button", .props = try props(a, .{ .text = q.submit_label, .variant = "primary", .keys = &[_][]const u8{"enter"}, .actions = Actions{ .click = "q:submit" } }) };
    // A plain single-select list closes natively on Esc; only typed answers need an explicit Cancel.
    const buttons = if (q.options.len > 0 and !q.multi and !questionHasInput(q))
        try a.dupe(Node, &.{ok})
    else
        try a.dupe(Node, &.{
            .{ .id = "layer.q.cancel", .k = "button", .props = try props(a, .{ .text = "Cancel", .variant = "quiet", .keys = &[_][]const u8{"esc"}, .actions = Actions{ .click = "q:cancel" } }) },
            ok,
        });
    try kids.append(a, .{ .id = "layer.q.btns", .k = "buttons", .children = buttons });
    const body = try a.dupe(Node, &.{.{ .id = "layer.q", .children = kids.items }});
    return .{ .id = "layer.q.ov", .k = "overlay", .children = body, .props = try props(a, .{
        .anchor = "bottom",
        .size = "md",
        .head = nonEmpty(q.title),
        .modal = true,
    }) };
}

fn catalogList(a: Allocator, c: CatalogModel) !Node {
    const items = try a.alloc(Node, c.rows.len);
    var selected: ?[]const u8 = null;
    for (c.rows, items) |row, *node| {
        const id = try childId(a, "layer.cat.list", row.id);
        const is_selected = if (c.selected_id) |sel| std.mem.eql(u8, sel, row.id) else row.selected;
        if (is_selected and selected == null) selected = id;
        node.* = .{ .id = id, .k = "item", .props = try props(a, .{
            .label = row.label,
            .detail = nonEmpty(row.detail),
            .value = nonEmpty(row.value),
            .icon = row.icon,
            .tone = row.tone,
            .disabled = if (row.disabled) @as(?bool, true) else null,
        }) };
    }
    return .{ .id = "layer.cat.list", .k = "list", .children = items, .props = try props(a, .{
        .selected = selected,
        .filter = c.query,
        .empty = &[_]Span{.{ .t = c.empty_text, .s = "muted" }},
        .max = Lines{ .lines = 12 },
    }) };
}

fn catalogBody(a: Allocator, c: CatalogModel, with_query: bool) ![]const Node {
    var kids: std.ArrayList(Node) = .empty;
    if (with_query) {
        try kids.append(a, .{ .id = "layer.cat.q", .k = "input", .text = c.query, .props = try props(a, .{
            .cursor = c.query_cursor_u16,
            .placeholder = "Search",
            .icon = "search",
        }) });
        if (c.tabs.len > 0) {
            const tabs = try tabItems(a, c.tabs);
            try kids.append(a, .{ .id = "layer.cat.tabs", .k = "tabs", .props = try props(a, .{ .items = tabs.items, .active = tabs.active }) });
        }
    }
    try kids.append(a, try catalogList(a, c));
    if (c.preview_md) |md| try kids.append(a, .{ .id = "layer.cat.md", .k = "md", .text = md });
    return kids.items;
}

fn prefsLayer(a: Allocator, c: CatalogModel) !Node {
    const Control = struct { k: []const u8 = "action", act: []const u8 = "select", label: []const u8 };
    const Row = struct { id: []const u8, label: []const u8, hint: ?[]const u8, disabled: ?[]const u8, control: Control };
    const Section = struct { id: []const u8, rows: []const Row };
    const rows = try a.alloc(Row, c.rows.len);
    for (c.rows, rows) |src, *row| row.* = .{
        .id = src.id,
        .label = src.label,
        .hint = nonEmpty(src.detail),
        .disabled = if (src.disabled) "Unavailable" else null,
        .control = .{ .label = if (src.value.len > 0) src.value else "Select" },
    };
    const tabs = try tabItems(a, c.tabs);
    var kids: std.ArrayList(Node) = .empty;
    if (c.preview_md) |md| try kids.append(a, .{ .id = "layer.prefs.md", .k = "md", .text = md });
    return .{ .id = "layer.prefs", .k = "prefs", .children = kids.items, .props = try props(a, .{
        .title = c.title,
        .pages = tabs.items,
        .page = tabs.active,
        .query = c.query,
        .cursor = c.query_cursor_u16,
        .sections = &[_]Section{.{ .id = "rows", .rows = rows }},
        .focus = c.selected_id,
    }) };
}

fn catalogLayer(a: Allocator, c: CatalogModel, supports_aside: bool) !Node {
    return switch (c.kind) {
        .prefs => if (supports_aside) try prefsLayer(a, c) else .{
            .id = "layer.cat.ov",
            .k = "overlay",
            .children = try catalogBody(a, c, true),
            .props = try props(a, .{ .side = "right", .size = 0.45, .head = c.title }),
        },
        .picker => .{
            .id = "layer.cat.ov",
            .k = "overlay",
            .children = try catalogBody(a, c, true),
            .props = try props(a, .{ .anchor = "center", .size = "lg", .modal = true, .head = nonEmpty(c.title) }),
        },
        .compact => .{
            .id = "layer.cat.ov",
            .k = "overlay",
            .children = try catalogBody(a, c, false),
            .props = try props(a, .{ .anchor = "bottom", .size = "md", .head = c.title }),
        },
    };
}

fn buildLayer(a: Allocator, layer: LayerModel, opts: Options) !Node {
    const shell: ?Node = switch (layer) {
        .none => null,
        .completion => |c| try completionLayer(a, c),
        .approval => |m| .{
            .id = "layer.appr.ov",
            .k = "overlay",
            .children = try a.dupe(Node, &.{try approvalNode(a, "layer.appr", m)}),
            .props = try props(a, .{ .anchor = "bottom", .size = "lg" }),
        },
        .question => |q| try questionLayer(a, q),
        .catalog => |c| try catalogLayer(a, c, opts.supports_aside),
    };
    return .{ .id = "layer", .children = if (shell) |s| try a.dupe(Node, &.{s}) else &.{} };
}

fn focusTarget(dock: DockModel, layer: LayerModel, opts: Options) ?[]const u8 {
    return switch (layer) {
        .question => |q| if (questionHasInput(q)) "layer.q.in" else null,
        .catalog => |c| switch (c.kind) {
            .picker => "layer.cat.q",
            .prefs => if (opts.supports_aside) null else "layer.cat.q",
            .compact => null,
        },
        .approval => null,
        .none, .completion => if (dock.composer_visible and dock.editor_focused) "dock.ed" else null,
    };
}

fn chapterTitle(a: Allocator, turn: ?[]const u8, ordinal: usize) ![]const u8 {
    const id = turn orelse return "Session notes";
    // Wire root ids are tN (hN for legacy history). Preserve the root
    // number on paged snapshots and on detached continuations.
    const digits = if (id.len > 1 and (id[0] == 't' or id[0] == 'h')) id[1 .. std.mem.findScalar(u8, id, '-') orelse id.len] else "";
    const number = std.fmt.parseInt(u64, digits, 10) catch ordinal;
    return std.fmt.allocPrint(a, "Turn {d}", .{number});
}

fn chapterNode(a: Allocator, index: usize, transcript: TranscriptScreen, turn: ?[]const u8, ordinal: usize, entries: []const Node) !Node {
    const id = try std.fmt.allocPrint(a, "screen.chapter.{d}", .{index});
    const title = try chapterTitle(a, turn, ordinal);
    if (transcript.supports_sections) return .{
        .id = id,
        .k = "section",
        .props = try props(a, .{ .head = title, .collapsible = true, .collapsed = false, .role = "reirin.transcript-chapter" }),
        .children = entries,
    };
    const children = try a.alloc(Node, entries.len + 1);
    children[0] = try spansNode(a, try childId(a, id, "caption"), &.{.{ .t = title, .s = "title" }});
    @memcpy(children[1..], entries);
    return .{ .id = id, .props = try props(a, .{ .gap = "sm", .role = "reirin.transcript-chapter" }), .children = children };
}

fn buildTranscriptScreen(a: Allocator, transcript: TranscriptScreen) !Node {
    var sections: std.ArrayList(Node) = .empty;
    try sections.append(a, undefined); // Native screen bar owns the title; place the entry count first.
    const entries = try a.alloc(Node, transcript.blocks.len);
    var count: usize = 0;
    var start: usize = 0;
    var previous_turn: ?[]const u8 = null;
    var ordinal: usize = 0;
    for (transcript.blocks, 0..) |block, index| {
        if (block != .object) continue;
        const id = try std.fmt.allocPrint(a, "screen.block.{d}", .{index});
        const raw = try transcript_projector.buildArchiveBlockNodeJson(a, id, block) orelse continue;
        const turn: ?[]const u8 = if (block.object.get("turn_id")) |v| if (v == .string) nonEmpty(v.string) else null else null;
        const changed_turn = !std.mem.eql(u8, turn orelse "", previous_turn orelse "");
        if (changed_turn) {
            if (count > start) try sections.append(a, try chapterNode(a, sections.items.len, transcript, previous_turn, ordinal, entries[start..count]));
            previous_turn = turn;
            if (turn != null) ordinal += 1;
            start = count;
        }
        entries[count] = .{ .id = id, .raw = raw };
        count += 1;
    }
    if (count > start) try sections.append(a, try chapterNode(a, sections.items.len, transcript, previous_turn, ordinal, entries[start..count]));
    const summary = if (count == 0) "No transcript entries" else try std.fmt.allocPrint(a, "{d} {s}", .{ count, if (count == 1) "entry" else "entries" });
    sections.items[0] = try spansNode(a, "screen.sub", &.{.{ .t = summary, .s = "muted" }});
    return .{ .id = "main", .props = try props(a, .{ .role = "reirin.transcript-viewer", .gap = "lg" }), .children = sections.items };
}

fn buildScreen(a: Allocator, model: ScreenModel) !?Node {
    var kids: std.ArrayList(Node) = .empty;
    switch (model) {
        .none => return null,
        .visual => |v| try kids.append(a, .{ .id = "screen.body", .raw = v.body_node_json }),
        .full_transcript => |t| return try buildTranscriptScreen(a, t),
        .crew => |c| {
            const tabs = try tabItems(a, c.tabs);
            try kids.append(a, .{ .id = "screen.tabs", .k = "tabs", .props = try props(a, .{ .items = tabs.items, .active = c.active_tab }) });
            if (c.stats_json) |stats| try kids.append(a, .{ .id = "screen.stats", .k = "stats", .props = stats });
            if (c.image_blob) |blob| try kids.append(a, .{ .id = "screen.img", .k = "image", .props = try props(a, .{ .blob = blob }) });
            const items = try a.alloc(Node, c.rows.len);
            var selected: ?[]const u8 = null;
            for (c.rows, items) |row, *node| {
                const id = try childId(a, "screen.list", row.id);
                if (row.selected and selected == null) selected = id;
                node.* = .{ .id = id, .k = "item", .props = try props(a, .{
                    .label = row.label,
                    .detail = nonEmpty(row.detail),
                    .value = nonEmpty(row.value),
                    .icon = row.icon,
                    .tone = row.tone,
                    .disabled = if (row.disabled) @as(?bool, true) else null,
                }) };
            }
            try kids.append(a, .{ .id = "screen.list", .k = "list", .children = items, .props = try props(a, .{ .selected = selected }) });
        },
        .file_approval => |m| try kids.append(a, try approvalNode(a, "screen.appr", m)),
    }
    return .{ .id = "main", .children = kids.items };
}

/// Emits the frame ops that mount `model` as the `main` region of a fresh
/// screen surface (opened with `screen_mode` and `screen_font`).
pub fn buildScreenFrameOps(alloc: Allocator, screen_sf_id: []const u8, model: ScreenModel, op_sink: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const root = try buildScreen(arena.allocator(), model) orelse return;
    try emitOp(alloc, op_sink, .{ "add", "main", screen_sf_id, @as(?[]const u8, null), root });
}

pub const ChromeProjector = struct {
    dock: ?Tree = null,
    layer: ?Tree = null,
    screen_hash: ?u64 = null,
    archive: ?Tree = null,
    /// Last id sent in a `focus` op (always a static literal).
    focus: ?[]const u8 = null,

    pub fn deinit(self: *ChromeProjector) void {
        self.reset();
    }

    /// Forgets everything mounted, for a reopened or replaced surface.
    pub fn reset(self: *ChromeProjector) void {
        if (self.dock) |*t| t.arena.deinit();
        if (self.layer) |*t| t.arena.deinit();
        self.resetScreen();
        self.* = .{};
    }

    /// Forgets the screen tree after the native surface closes.
    pub fn resetScreen(self: *ChromeProjector) void {
        if (self.archive) |*tree| tree.arena.deinit();
        self.archive = null;
        self.screen_hash = null;
    }

    pub fn sync(self: *ChromeProjector, gpa: Allocator, dock: DockModel, layer: LayerModel, opts: Options, op_sink: anytype) !void {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        var ctx: Ctx = .{ .gpa = gpa, .scratch = scratch.allocator(), .focus_want = focusTarget(dock, layer, opts) };

        {
            var arena = std.heap.ArenaAllocator.init(gpa);
            errdefer arena.deinit();
            const root = try buildDock(arena.allocator(), dock, layer, opts);
            try commit(&ctx, &self.dock, arena, root, opts.sf_id, op_sink);
        }
        {
            var arena = std.heap.ArenaAllocator.init(gpa);
            errdefer arena.deinit();
            const root = try buildLayer(arena.allocator(), layer, opts);
            try commit(&ctx, &self.layer, arena, root, opts.sf_id, op_sink);
        }

        const want = ctx.focus_want orelse return;
        const same = if (self.focus) |f| std.mem.eql(u8, f, want) else false;
        if (same and !ctx.focus_added) return;
        try emitOp(gpa, op_sink, .{ "focus", want });
        self.focus = want;
    }

    /// Takes ownership of `arena` on success.
    fn commit(ctx: *Ctx, slot: *?Tree, arena: std.heap.ArenaAllocator, root: Node, parent: []const u8, op_sink: anytype) !void {
        const hash = hashNode(root);
        if (slot.*) |*old| {
            if (old.hash == hash) {
                var unused = arena;
                unused.deinit();
                return;
            }
            try diffNode(ctx, op_sink, &old.root, &root);
            old.arena.deinit();
        } else {
            try addNode(ctx, op_sink, &root, parent, null);
        }
        slot.* = .{ .arena = arena, .root = root, .hash = hash };
    }

    /// Updates the archive without replacing its chapter nodes, so native
    /// disclosure state survives active transcript updates.
    pub fn syncScreen(self: *ChromeProjector, gpa: Allocator, screen_sf_id: []const u8, model: ScreenModel, op_sink: anytype) !void {
        if (model == .full_transcript) {
            if (self.screen_hash != null) {
                try emitOp(gpa, op_sink, .{ "del", "main" });
                self.screen_hash = null;
            }
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            var ctx: Ctx = .{ .gpa = gpa, .scratch = scratch.allocator() };
            var arena = std.heap.ArenaAllocator.init(gpa);
            errdefer arena.deinit();
            const root = try buildTranscriptScreen(arena.allocator(), model.full_transcript);
            try commit(&ctx, &self.archive, arena, root, screen_sf_id, op_sink);
            return;
        }
        if (self.archive != null) {
            try emitOp(gpa, op_sink, .{ "del", "main" });
            self.resetScreen();
        }
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const root = try buildScreen(arena.allocator(), model);
        const hash: ?u64 = if (root) |r| hashNode(r) else null;
        if (hash == self.screen_hash) return;
        if (self.screen_hash != null) try emitOp(gpa, op_sink, .{ "del", "main" });
        if (root) |r| try emitOp(gpa, op_sink, .{ "add", "main", screen_sf_id, @as(?[]const u8, null), r });
        self.screen_hash = hash;
    }
};

// Events.

pub const Decision = enum { allow, always, deny };

pub const ChromeEvent = union(enum) {
    status_click: []const u8,
    composer_send,
    activity_skip,
    completion_select: []const u8,
    completion_activate: []const u8,
    approval_decision: struct { decision: Decision, scope: ?[]const u8 },
    question_select: []const u8,
    question_activate: []const u8,
    question_submit,
    question_cancel,
    catalog_tab: []const u8,
    catalog_select: []const u8,
    catalog_activate: []const u8,
    catalog_close,
    crew_tab: []const u8,
    crew_select: []const u8,
    focus_request: []const u8,
};

fn field(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn stripPrefix(s: []const u8, prefix: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, s, prefix)) s[prefix.len..] else s;
}

fn isChromeId(id: []const u8) bool {
    for ([_][]const u8{ "dock", "layer", "screen" }) |region| {
        if (std.mem.startsWith(u8, id, region) and (id.len == region.len or id[region.len] == '.')) return true;
    }
    return false;
}

/// Decodes a parsed TSP event aimed at a chrome node. Returned slices borrow
/// from `ev`. Events for other nodes (and editor `edit`/`send`) yield null.
pub fn decodeEvent(ev: std.json.Value) ?ChromeEvent {
    if (ev != .object) return null;
    const o = ev.object;
    const kind = field(o, "ev") orelse return null;
    const id = field(o, "id") orelse return null;
    if (!isChromeId(id)) return null;
    const eql = std.mem.eql;

    if (eql(u8, kind, "focus")) return .{ .focus_request = id };

    if (eql(u8, kind, "select") or eql(u8, kind, "activate")) {
        const activate = eql(u8, kind, "activate");
        const item = field(o, "item") orelse return null;
        if (eql(u8, id, "layer.comp")) {
            const x = stripPrefix(item, "layer.comp.");
            return if (activate) .{ .completion_activate = x } else .{ .completion_select = x };
        }
        if (eql(u8, id, "layer.q.list")) {
            const x = stripPrefix(item, "layer.q.list.");
            return if (activate) .{ .question_activate = x } else .{ .question_select = x };
        }
        if (eql(u8, id, "layer.cat.list") or eql(u8, id, "layer.prefs")) {
            const x = stripPrefix(item, "layer.cat.list.");
            return if (activate) .{ .catalog_activate = x } else .{ .catalog_select = x };
        }
        if (eql(u8, id, "layer.cat.tabs")) return .{ .catalog_tab = item };
        if (eql(u8, id, "screen.tabs")) return .{ .crew_tab = item };
        if (eql(u8, id, "screen.list")) return .{ .crew_select = stripPrefix(item, "screen.list.") };
        return null;
    }

    if (!eql(u8, kind, "action")) return null;
    const act = field(o, "act") orelse return null;
    const value = field(o, "value");
    if (eql(u8, id, "dock.ed") and eql(u8, act, "send")) return .composer_send;
    if (eql(u8, act, "dock:skip")) return .activity_skip;
    if (std.mem.startsWith(u8, id, "dock.bar.")) return .{ .status_click = act };
    if (eql(u8, id, "layer.appr") or eql(u8, id, "screen.appr")) {
        const decision = std.meta.stringToEnum(Decision, act) orelse return null;
        return .{ .approval_decision = .{ .decision = decision, .scope = value } };
    }
    if (eql(u8, id, "layer.prefs")) {
        if (eql(u8, act, "close")) return if (value == null) .catalog_close else null;
        if (eql(u8, act, "page")) return .{ .catalog_tab = value orelse return null };
        if (eql(u8, act, "select")) return .{ .catalog_activate = value orelse return null };
        return null;
    }
    if (eql(u8, act, "q:submit")) return .question_submit;
    if (eql(u8, act, "q:cancel")) return .question_cancel;
    return null;
}

/// Parses `body` into `arena` and decodes it; the result borrows from `arena`.
pub fn decodeEventJson(arena: Allocator, body: []const u8) !?ChromeEvent {
    return decodeEvent(try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}));
}

// Tests.

const testing = std.testing;

const TestSink = struct {
    ops: std.ArrayList([]u8) = .empty,

    fn pushRawOp(self: *TestSink, op: []const u8) !void {
        try self.ops.append(testing.allocator, try testing.allocator.dupe(u8, op));
    }

    fn clear(self: *TestSink) void {
        for (self.ops.items) |op| testing.allocator.free(op);
        self.ops.clearRetainingCapacity();
    }

    fn deinit(self: *TestSink) void {
        self.clear();
        self.ops.deinit(testing.allocator);
    }

    fn any(self: *const TestSink, needle: []const u8) bool {
        for (self.ops.items) |op| if (std.mem.find(u8, op, needle) != null) return true;
        return false;
    }

    fn expectValid(self: *const TestSink) !void {
        for (self.ops.items) |op| {
            const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, op, .{});
            defer parsed.deinit();
            try testing.expect(parsed.value == .array);
        }
    }

    fn expectOps(self: *const TestSink, expected: []const []const u8) !void {
        try testing.expectEqual(expected.len, self.ops.items.len);
        for (expected, self.ops.items) |want, got| try testing.expectEqualStrings(want, got);
    }
};

fn expectDecoded(body: []const u8, want: ChromeEvent) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = (try decodeEventJson(arena.allocator(), body)) orelse return error.TestUnexpectedResult;
    try testing.expectEqualDeep(want, got);
}

const test_opts: Options = .{ .sf_id = "s1" };

test "editor updates patch dock.ed in place" {
    var p: ChromeProjector = .{};
    defer p.deinit();
    var sink: TestSink = .{};
    defer sink.deinit();
    const segs = [_]StatusSeg{.{ .id = "model", .text = "opus", .click_act = "model:pick" }};

    try p.sync(testing.allocator, .{ .editor_text = "hi", .editor_cursor_u16 = 2, .status_segs = &segs }, .none, test_opts, &sink);
    try sink.expectValid();
    try testing.expect(std.mem.startsWith(u8, sink.ops.items[0], "[\"add\",\"dock\",\"s1\",null,"));
    try testing.expect(sink.any("{\"id\":\"dock.ed\",\"k\":\"editor\",\"p\":{\"text\":\"hi\",\"cursor\":2,"));
    try testing.expect(sink.any("\"actions\":{\"click\":\"model:pick\"}"));
    try testing.expectEqualStrings("[\"focus\",\"dock.ed\"]", sink.ops.items[sink.ops.items.len - 1]);

    sink.clear();
    try p.sync(testing.allocator, .{ .editor_text = "hi!", .editor_cursor_u16 = 3, .status_segs = &segs }, .none, test_opts, &sink);
    try sink.expectOps(&.{ "[\"text\",\"dock.ed\",\"append\",\"!\"]", "[\"set\",\"dock.ed\",{\"cursor\":3}]" });

    sink.clear();
    try p.sync(testing.allocator, .{ .editor_text = "hey", .editor_cursor_u16 = 1, .editor_anchor_u16 = 0, .status_segs = &segs }, .none, test_opts, &sink);
    try sink.expectOps(&.{ "[\"text\",\"dock.ed\",\"replace\",\"hey\"]", "[\"set\",\"dock.ed\",{\"cursor\":1,\"anchor\":0}]" });

    sink.clear();
    try p.sync(testing.allocator, .{ .editor_text = "hey", .editor_cursor_u16 = 1, .status_segs = &segs }, .none, test_opts, &sink);
    try sink.expectOps(&.{"[\"set\",\"dock.ed\",{\"anchor\":null}]"});

    sink.clear();
    try p.sync(testing.allocator, .{ .editor_text = "hey", .editor_cursor_u16 = 1, .status_segs = &segs }, .none, test_opts, &sink);
    try sink.expectOps(&.{});

    // A banner appears before the editor without disturbing it.
    try p.sync(testing.allocator, .{ .banner_text = "Reconnecting", .editor_text = "hey", .editor_cursor_u16 = 1, .status_segs = &segs }, .none, test_opts, &sink);
    try testing.expectEqual(@as(usize, 1), sink.ops.items.len);
    try testing.expect(std.mem.startsWith(u8, sink.ops.items[0], "[\"add\",\"dock.ban\",\"dock\",\"dock.ed\","));

    // A ticking elapsed is not re-sent, but a restarted one is.
    sink.clear();
    try p.sync(testing.allocator, .{ .activity_label = "Thinking", .activity_age_ms = 100, .editor_text = "hey", .editor_cursor_u16 = 1 }, .none, test_opts, &sink);
    try testing.expect(sink.any("[\"del\",\"dock.ban\"]"));
    try testing.expect(sink.any("[\"del\",\"dock.bar\"]"));
    try testing.expect(sink.any("[\"add\",\"dock.act\",\"dock\",\"dock.ed\","));
    try testing.expect(sink.any("\"k\":\"shimmer\""));
    try testing.expect(!sink.any("\"k\":\"spinner\""));
    try testing.expect(!sink.any("[\"del\",\"dock.ed\"]"));
    sink.clear();
    try p.sync(testing.allocator, .{ .activity_label = "Thinking", .activity_age_ms = 900, .editor_text = "hey", .editor_cursor_u16 = 1 }, .none, test_opts, &sink);
    try sink.expectOps(&.{});
    try p.sync(testing.allocator, .{ .activity_label = "Running", .activity_age_ms = 5, .editor_text = "hey", .editor_cursor_u16 = 1 }, .none, test_opts, &sink);
    try sink.expectOps(&.{ "[\"set\",\"dock.act.sh\",{\"text\":\"Running\"}]", "[\"set\",\"dock.act.el\",{\"age\":5}]" });

    var dock: DockModel = .{ .motion_level = .subtle, .activity_marker = "▸", .activity_label = "Running", .editor_text = "hey", .editor_cursor_u16 = 1 };
    sink.clear();
    try p.sync(testing.allocator, dock, .none, test_opts, &sink);
    try testing.expect(sink.any("\"k\":\"spinner\""));
    try testing.expect(!sink.any("\"k\":\"shimmer\""));

    sink.clear();
    dock.motion_level = .off;
    try p.sync(testing.allocator, dock, .none, test_opts, &sink);
    try testing.expect(sink.any("\"k\":\"text\",\"p\":{\"text\":\"▸\""));
    try testing.expect(!sink.any("\"k\":\"spinner\""));
    try testing.expect(!sink.any("\"k\":\"shimmer\""));

    sink.clear();
    dock.motion_level = .full;
    try p.sync(testing.allocator, dock, .none, .{ .sf_id = "s1", .reduce_motion = true }, &sink);
    try sink.expectOps(&.{});

    try expectDecoded("{\"ev\":\"action\",\"sf\":\"s1\",\"id\":\"dock.bar.model\",\"act\":\"model:pick\"}", .{ .status_click = "model:pick" });
    try expectDecoded("{\"ev\":\"focus\",\"sf\":\"s1\",\"id\":\"dock.ed\"}", .{ .focus_request = "dock.ed" });
}

test "caret completion overlay and its events" {
    var p: ChromeProjector = .{};
    defer p.deinit();
    var sink: TestSink = .{};
    defer sink.deinit();
    const items = [_]CompletionItem{ .{ .id = "a", .label = "alpha" }, .{ .id = "b", .label = "beta", .detail = "second" } };

    try p.sync(testing.allocator, .{ .editor_text = "/a" }, .none, test_opts, &sink);
    sink.clear();
    try p.sync(testing.allocator, .{ .editor_text = "/a" }, .{ .completion = .{ .filter = "a", .items = &items, .selected_id = "a" } }, test_opts, &sink);
    try sink.expectValid();
    try testing.expectEqual(@as(usize, 1), sink.ops.items.len);
    const op = sink.ops.items[0];
    try testing.expect(std.mem.startsWith(u8, op, "[\"add\",\"layer.ov\",\"layer\",null,"));
    try testing.expect(std.mem.find(u8, op, "\"anchor\":{\"caret\":\"dock.ed\"},\"size\":\"sm\"") != null);
    try testing.expect(std.mem.find(u8, op, "\"id\":\"layer.comp\",\"k\":\"list\",\"p\":{\"filter\":\"a\",\"selected\":\"layer.comp.a\",\"max\":{\"lines\":8}}") != null);
    try testing.expect(std.mem.find(u8, op, "\"id\":\"layer.comp.b\",\"k\":\"item\",\"p\":{\"label\":\"beta\",\"detail\":\"second\"}") != null);

    sink.clear();
    try p.sync(testing.allocator, .{ .editor_text = "/a" }, .{ .completion = .{ .filter = "a", .items = &items, .selected_id = "b" } }, test_opts, &sink);
    try sink.expectOps(&.{"[\"set\",\"layer.comp\",{\"selected\":\"layer.comp.b\"}]"});

    sink.clear();
    try p.sync(testing.allocator, .{ .editor_text = "/a" }, .none, test_opts, &sink);
    try sink.expectOps(&.{"[\"del\",\"layer.ov\"]"});

    try expectDecoded("{\"ev\":\"select\",\"sf\":\"s1\",\"id\":\"layer.comp\",\"item\":\"layer.comp.b\"}", .{ .completion_select = "b" });
    try expectDecoded("{\"ev\":\"activate\",\"sf\":\"s1\",\"id\":\"layer.comp\",\"item\":\"layer.comp.a\"}", .{ .completion_activate = "a" });
}

test "approval uses native tool ask with scopes" {
    var p: ChromeProjector = .{};
    defer p.deinit();
    var sink: TestSink = .{};
    defer sink.deinit();
    const appr: ApprovalModel = .{
        .interaction_id = "i1",
        .tool_name = "bash",
        .title = "Run",
        .target = "rm -rf dist",
        .question = "Let bash run rm?",
        .selected_scope = "session",
        .diff_path = "a.txt",
        .diff_text = "@@ -1 +1 @@\n-a\n+b\n",
    };
    try p.sync(testing.allocator, .{}, .{ .approval = appr }, test_opts, &sink);
    try sink.expectValid();
    try testing.expect(sink.any("\"anchor\":\"bottom\",\"size\":\"lg\""));
    try testing.expect(sink.any("\"id\":\"layer.appr\",\"k\":\"tool\",\"p\":{\"name\":\"bash\",\"title\":\"Run\",\"target\":\"rm -rf dist\",\"targetKind\":\"command\",\"status\":\"ask\",\"confirm\":\"scopes\",\"ask\":{\"text\":\"Let bash run rm?\",\"scope\":\"session\",\"scopes\":[{\"id\":\"once\",\"label\":\"Once\"},{\"id\":\"session\",\"label\":\"This session\"}"));
    try testing.expect(sink.any("{\"id\":\"always\",\"label\":\"Always\"}"));
    try testing.expect(sink.any("\"id\":\"layer.appr.diff\",\"k\":\"diff\""));
    // Approval takes no focus away from the composer.
    try testing.expect(!sink.any("[\"focus\""));

    try expectDecoded("{\"ev\":\"action\",\"sf\":\"s1\",\"id\":\"layer.appr\",\"act\":\"allow\",\"value\":\"once\"}", .{ .approval_decision = .{ .decision = .allow, .scope = "once" } });
    try expectDecoded("{\"ev\":\"action\",\"sf\":\"s1\",\"id\":\"layer.appr\",\"act\":\"always\",\"value\":\"always\"}", .{ .approval_decision = .{ .decision = .always, .scope = "always" } });
    try expectDecoded("{\"ev\":\"action\",\"sf\":\"s1\",\"id\":\"screen.appr\",\"act\":\"deny\"}", .{ .approval_decision = .{ .decision = .deny, .scope = null } });
}

test "question layer focuses its input and decodes controls" {
    var p: ChromeProjector = .{};
    defer p.deinit();
    var sink: TestSink = .{};
    defer sink.deinit();
    const opts = [_]QuestionOption{ .{ .id = "y", .label = "Yes", .selected = true }, .{ .id = "n", .label = "No" } };
    try p.sync(testing.allocator, .{}, .none, test_opts, &sink);
    sink.clear();
    try p.sync(testing.allocator, .{}, .{ .question = .{ .interaction_id = "q1", .title = "Proceed?", .prompt = "Pick one", .options = &opts, .allow_other = true } }, test_opts, &sink);
    try sink.expectValid();
    try testing.expect(sink.any("\"head\":\"Proceed?\",\"modal\":true"));
    try testing.expect(sink.any("\"id\":\"layer.q.list\",\"k\":\"list\",\"p\":{\"selected\":\"layer.q.list.y\"}"));
    try testing.expect(sink.any("\"actions\":{\"click\":\"q:submit\"}"));
    try testing.expectEqualStrings("[\"focus\",\"layer.q.in\"]", sink.ops.items[sink.ops.items.len - 1]);

    sink.clear();
    try p.sync(testing.allocator, .{}, .none, test_opts, &sink);
    try sink.expectOps(&.{ "[\"del\",\"layer.q.ov\"]", "[\"focus\",\"dock.ed\"]" });

    try expectDecoded("{\"ev\":\"select\",\"id\":\"layer.q.list\",\"item\":\"layer.q.list.n\"}", .{ .question_select = "n" });
    try expectDecoded("{\"ev\":\"activate\",\"id\":\"layer.q.list\",\"item\":\"layer.q.list.y\"}", .{ .question_activate = "y" });
    try expectDecoded("{\"ev\":\"action\",\"id\":\"layer.q.ok\",\"act\":\"q:submit\"}", .question_submit);
    try expectDecoded("{\"ev\":\"action\",\"id\":\"layer.q.cancel\",\"act\":\"q:cancel\"}", .question_cancel);

    // A plain single-select list relies on the modal's native Esc; no Cancel button.
    sink.clear();
    try p.sync(testing.allocator, .{}, .{ .question = .{ .interaction_id = "q2", .title = "", .prompt = "Pick one", .options = &opts } }, test_opts, &sink);
    try sink.expectValid();
    try testing.expect(!sink.any("layer.q.cancel"));
    try testing.expect(!sink.any("\"head\""));
    try testing.expect(sink.any("\"id\":\"layer.q.ok\""));
}

test "catalog prefs, picker and screen frames" {
    const tabs = [_]CatalogTab{ .{ .id = "look", .label = "Look", .active = true }, .{ .id = "keys", .label = "Keys" } };
    const rows = [_]CatalogRow{ .{ .id = "dark", .label = "Dark mode", .value = "On" }, .{ .id = "font", .label = "Font", .disabled = true } };
    const cat: CatalogModel = .{ .kind = .prefs, .title = "Settings", .tabs = &tabs, .rows = &rows, .selected_id = "dark" };
    var sink: TestSink = .{};
    defer sink.deinit();

    {
        var p: ChromeProjector = .{};
        defer p.deinit();
        try p.sync(testing.allocator, .{}, .{ .catalog = cat }, .{ .sf_id = "s1", .supports_aside = true }, &sink);
        try sink.expectValid();
        try testing.expect(sink.any("\"id\":\"layer.prefs\",\"k\":\"prefs\",\"p\":{\"title\":\"Settings\",\"pages\":[{\"id\":\"look\",\"label\":\"Look\"},{\"id\":\"keys\",\"label\":\"Keys\"}],\"page\":\"look\""));
        try testing.expect(sink.any("\"control\":{\"k\":\"action\",\"act\":\"select\",\"label\":\"On\"}"));
        try testing.expect(sink.any("\"disabled\":\"Unavailable\""));
        try testing.expect(!sink.any("[\"focus\""));
    }
    sink.clear();
    {
        var p: ChromeProjector = .{};
        defer p.deinit();
        try p.sync(testing.allocator, .{}, .{ .catalog = cat }, test_opts, &sink);
        try sink.expectValid();
        try testing.expect(sink.any("\"id\":\"layer.cat.ov\",\"k\":\"overlay\",\"p\":{\"side\":\"right\",\"size\":0.45,\"head\":\"Settings\"}"));
        try testing.expect(sink.any("\"id\":\"layer.cat.tabs\",\"k\":\"tabs\""));
        try testing.expectEqualStrings("[\"focus\",\"layer.cat.q\"]", sink.ops.items[sink.ops.items.len - 1]);

        sink.clear();
        var picker = cat;
        picker.kind = .picker;
        picker.preview_md = "# Dark";
        try p.sync(testing.allocator, .{}, .{ .catalog = picker }, test_opts, &sink);
        try sink.expectValid();
        try testing.expect(sink.any("[\"set\",\"layer.cat.ov\",{\"anchor\":\"center\",\"size\":\"lg\",\"modal\":true,\"side\":null}]"));
        try testing.expect(sink.any("[\"add\",\"layer.cat.md\",\"layer.cat.ov\",null,{\"id\":\"layer.cat.md\",\"k\":\"md\",\"p\":{\"text\":\"# Dark\"}}]"));
        try testing.expect(!sink.any("[\"del\""));
        try testing.expect(!sink.any("[\"focus\""));
    }

    try expectDecoded("{\"ev\":\"action\",\"id\":\"layer.prefs\",\"act\":\"page\",\"value\":\"keys\"}", .{ .catalog_tab = "keys" });
    try expectDecoded("{\"ev\":\"action\",\"id\":\"layer.prefs\",\"act\":\"close\"}", .catalog_close);
    try expectDecoded("{\"ev\":\"action\",\"id\":\"layer.prefs\",\"act\":\"select\",\"value\":\"dark\"}", .{ .catalog_activate = "dark" });
    try expectDecoded("{\"ev\":\"select\",\"id\":\"layer.prefs\",\"item\":\"font\"}", .{ .catalog_select = "font" });
    try expectDecoded("{\"ev\":\"select\",\"id\":\"layer.cat.tabs\",\"item\":\"keys\"}", .{ .catalog_tab = "keys" });
    try expectDecoded("{\"ev\":\"activate\",\"id\":\"layer.cat.list\",\"item\":\"layer.cat.list.dark\"}", .{ .catalog_activate = "dark" });

    sink.clear();
    const crew_rows = [_]CatalogRow{.{ .id = "w1", .label = "worker", .selected = true }};
    try buildScreenFrameOps(testing.allocator, "scr", .{ .crew = .{ .active_tab = "look", .tabs = &tabs, .stats_json = "{\"items\":[]}", .rows = &crew_rows } }, &sink);
    try buildScreenFrameOps(testing.allocator, "scr", .{ .visual = .{ .visual_id = "v1", .title = "Graph", .body_node_json = "{\"id\":\"v1\",\"k\":\"col\",\"p\":{}}" } }, &sink);
    const transcript = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\[
        \\  {"kind":"user","turn_id":"t4","text":"Explain the cache"},
        \\  {"kind":"assistant","turn_id":"t4","text":"The cache is scoped per session."},
        \\  {"kind":"command_output","turn_id":"t5","command":"zig version","output":"0.16.0","status":"running"}
        \\]
    , .{});
    defer transcript.deinit();
    try buildScreenFrameOps(testing.allocator, "scr", .{ .full_transcript = .{ .title = "Transcript", .blocks = transcript.value.array.items } }, &sink);
    try buildScreenFrameOps(testing.allocator, "scr", .{ .file_approval = .{ .interaction_id = "i", .tool_name = "write", .title = "Write", .target = "a.txt", .target_kind = "path", .question = "Write a.txt?", .diff_text = "+x" } }, &sink);
    try sink.expectValid();
    try testing.expectEqual(@as(usize, 4), sink.ops.items.len);
    try testing.expect(sink.any("{\"id\":\"screen.stats\",\"k\":\"stats\",\"p\":{\"items\":[]}}"));
    try testing.expect(sink.any("[\"add\",\"main\",\"scr\",null,{\"id\":\"main\",\"k\":\"col\",\"p\":{},\"c\":[{\"id\":\"v1\",\"k\":\"col\",\"p\":{}}]}]"));
    try testing.expect(sink.any("\"id\":\"screen.appr\",\"k\":\"tool\""));
    try testing.expect(sink.any("\"k\":\"section\",\"p\":{\"head\":\"Turn 4\",\"collapsible\":true"));
    try testing.expect(sink.any("\"head\":\"Turn 5\""));
    try testing.expect(sink.any("\"t\":\"3 entries\""));
    try testing.expect(sink.any("\"role\":\"reirin.user\""));
    try testing.expect(sink.any("\"k\":\"ansi\",\"p\":{\"text\":\"0.16.0\"}"));
    try testing.expect(!sink.any("\"status\":\"running\""));
    // Screens rely on Tern's native closable bar: no duplicate title row or Close button.
    try testing.expect(!sink.any("screen.close"));
    try testing.expect(!sink.any("screen.head"));
    try testing.expect(!sink.any("screen.title"));

    sink.clear();
    var p: ChromeProjector = .{};
    defer p.deinit();
    const crew: ScreenModel = .{ .crew = .{ .active_tab = "look", .tabs = &tabs, .rows = &crew_rows } };
    try p.syncScreen(testing.allocator, "scr", crew, &sink);
    try p.syncScreen(testing.allocator, "scr", crew, &sink);
    try testing.expectEqual(@as(usize, 1), sink.ops.items.len);
    try p.syncScreen(testing.allocator, "scr", .none, &sink);
    try testing.expectEqualStrings("[\"del\",\"main\"]", sink.ops.items[1]);

    sink.clear();
    const blocks = transcript.value.array.items;
    try p.syncScreen(testing.allocator, "scr", .{ .full_transcript = .{ .title = "Transcript", .blocks = blocks[0..2] } }, &sink);
    sink.clear();
    try p.syncScreen(testing.allocator, "scr", .{ .full_transcript = .{ .title = "Transcript", .blocks = blocks } }, &sink);
    try testing.expect(sink.any("[\"add\",\"screen.chapter.2\",\"main\""));
    try testing.expect(!sink.any("[\"del\""));

    // A text change replaces only its block, preserving native disclosures.
    blocks[1].object.getPtr("text").?.* = .{ .string = "Revised cache details" };
    sink.clear();
    try p.syncScreen(testing.allocator, "scr", .{ .full_transcript = .{ .title = "Transcript", .blocks = blocks } }, &sink);
    try testing.expect(sink.any("[\"del\",\"screen.block.1\"]"));
    try testing.expect(sink.any("Revised cache details"));
    try testing.expect(!sink.any("[\"del\",\"screen.chapter"));

    try expectDecoded("{\"ev\":\"select\",\"id\":\"screen.tabs\",\"item\":\"keys\"}", .{ .crew_tab = "keys" });
    try expectDecoded("{\"ev\":\"select\",\"id\":\"screen.list\",\"item\":\"screen.list.w1\"}", .{ .crew_select = "w1" });

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect((try decodeEventJson(arena.allocator(), "{\"ev\":\"select\",\"id\":\"main\",\"item\":\"x\"}")) == null);
    try testing.expect((try decodeEventJson(arena.allocator(), "{\"ev\":\"focus\",\"id\":\"docker\"}")) == null);
}
