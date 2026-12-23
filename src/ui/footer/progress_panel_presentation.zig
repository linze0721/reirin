//! Plan panel painted directly above the composer while a turn works through
//! intent steps: the compact chain or graph of steps, or the focused tree of
//! steps and delegations. Live children and tools are status-band rows, so
//! the compact panel never repeats them. Pure presentation over an immutable
//! `progress_graph.Snapshot`; core owns the graph and its thread.
const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const progress_graph = @import("../../core/progress/progress_graph.zig");
const activity_status = @import("../../core/output/activity_status.zig");
const display_width = @import("../../core/shared/display_width.zig");
const plan_graph_layout = @import("../plan_graph_layout.zig");
const paper = @import("paper.zig");
const selection_motion = @import("selection_motion.zig");
const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
const shimmer_runtime = @import("../transcript/shimmer_runtime.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const ui_text = i18n.ui_misc;

const Allocator = std.mem.Allocator;
const Snapshot = progress_graph.Snapshot;
const Node = progress_graph.Node;
const motion = @import("../motion.zig");
const ColorCapability = motion.ColorCapability;
const Key = motion.effects.Key;
const Active = motion.effects.Active;

/// Hard cap on panel height; the budget also never exceeds a third of the
/// terminal so the transcript keeps most of the screen.
const max_panel_rows: u16 = 8;
const max_bar_cells: usize = 14;
const min_bar_cells: usize = 3;
/// Agent names stay short so the retained delegation task keeps room.
const max_name_cells: usize = 20;
const static_active_glyph = "●";

const Options = struct {
    width: u16,
    max_rows: u16,
    now_ms: i64,
    /// The frame's motion sample; its color depth styles every row.
    sample: motion.Sample = .{},
    view: View = .{},
    /// Locale for fixed panel labels; plan and agent text stay verbatim.
    locale: i18n.Locale = .en,
    /// Active one-shot effects (`RenderRequestState.effects`), read-only.
    effects: []const Active = &.{},
    /// Bar fill a running `bar_fill` tween grows from (`Tracker.bar_from`).
    bar_from: Fraction = .{},
    /// Loop indicators (spinner, bar pulse) run here only when this panel is
    /// the screen's single animated indicator; otherwise active rows stay static.
    animate_loops: bool = true,
};

/// Caller-owned view state: keyboard focus plus the node keys whose default
/// fold the user flipped. Pure input; the panel never retains it.
pub const View = struct {
    focus: ?Focus = null,
    toggled: []const []const u8 = &.{},
};

/// `cursor` and `scroll` index focus rows (tree rows below the root).
const Focus = struct {
    cursor: u16 = 0,
    scroll: u16 = 0,
};

/// Styled rows, top to bottom. Owned by the caller; free with `deinit`.
pub const PanelRows = struct {
    lines: std.ArrayList([]const u8) = .empty,
    motion: PanelMotion = .{},

    pub fn deinit(self: *PanelRows, alloc: Allocator) void {
        for (self.lines.items) |line| mem_utils.free(alloc, line);
        self.lines.deinit(alloc);
    }

    fn append(self: *PanelRows, alloc: Allocator, row: *std.Io.Writer.Allocating) !void {
        const owned = try row.toOwnedSlice();
        errdefer mem_utils.free(alloc, owned);
        try self.lines.append(alloc, owned);
    }
};

/// Motion the composed rows keep visible. The caller merges both into the
/// frame: the deadline schedules the next change, and publishing `painted`
/// with a committed frame stamps the one-shot effects' starts.
pub const PanelMotion = struct {
    /// Spinners, the pulsing bar edge, and running tweens.
    deadline: motion.clock.Deadline = .{},
    /// One-shot effects (`bar_fill`, `node_appear`, node settle) painted.
    painted: motion.effects.Painted = .{},
};

/// Effect keys on `.progress_node`: the bar keys its target fill (high bit
/// set), so a further step starts a fresh tween; nodes key their hashed
/// graph key (high bit clear), stable across snapshots.
fn barKey(fill: Fraction) Key {
    const packed_fill = (@as(u32, fill.finished & 0x7fff) << 16) | fill.known;
    return .{ .surface = .progress_node, .id = 0x8000_0000 | packed_fill };
}

fn nodeEffectKey(node: *const Node) ?Key {
    const raw = node.key();
    if (raw.len == 0) return null;
    const hash: u32 = @truncate(std.hash.Wyhash.hash(0, raw));
    return .{ .surface = .progress_node, .id = @max(hash & 0x7fff_ffff, 1) };
}

/// Finished (done or failed) over known plan intents: the bar fill.
const Fraction = struct {
    finished: u16 = 0,
    known: u16 = 0,

    fn of(snapshot: *const Snapshot) Fraction {
        return .{ .finished = snapshot.done +| snapshot.failed, .known = snapshot.known };
    }

    fn eql(a: Fraction, b: Fraction) bool {
        return a.finished == b.finished and a.known == b.known;
    }

    /// Strictly more of the bar is filled than in `other`.
    fn exceeds(self: Fraction, other: Fraction) bool {
        if (self.known == 0) return false;
        if (other.known == 0) return self.finished > 0;
        return @as(u32, self.finished) * other.known > @as(u32, other.finished) * self.known;
    }

    /// Filled half cells of a `cells`-wide bar; at rest the fill is whole cells.
    fn halves(self: Fraction, cells: usize) usize {
        if (self.known == 0) return 0;
        return 2 * @min(cells, @as(usize, self.finished) * cells / self.known);
    }
};

/// Nodes below the root `Tracker` remembers. A snapshot with more nodes is
/// tracked up to the cap; nodes past it never settle, and nothing appears
/// after such a snapshot because unseen nodes cannot be told from new ones.
const tracked_capacity = 64;

/// The last observed panel, which the next snapshot's transitions compare
/// against: the bar fill and each node's identity and state. The app keeps
/// one per turn. Observation runs while composing a frame attempt; a queued
/// effect survives a restored attempt unstamped, so the retry still shows it
/// from progress 0.
pub const Tracker = struct {
    generation: u64 = 0,
    turn_id: u64 = 0,
    visible: bool = false,
    bar: Fraction = .{},
    /// Fill the running `bar_fill` grows from.
    bar_from: Fraction = .{},
    nodes: [tracked_capacity]Tracked = undefined,
    len: u8 = 0,
    /// Every node of the last snapshot fit in `nodes`.
    complete: bool = true,

    const Tracked = struct { id: u32, state: progress_graph.NodeState };

    const Transition = struct { effect: motion.spec.EffectId, key: Key };

    const Transitions = struct {
        items: [motion.effects.capacity]Transition = undefined,
        len: u8 = 0,

        pub fn slice(self: *const Transitions) []const Transition {
            return self.items[0..self.len];
        }

        fn add(self: *Transitions, id: motion.spec.EffectId, key: Key, sample: motion.Sample) void {
            // Without color the panel writes no SGR: only the bar's glyphs move.
            if (id != .bar_fill and sample.color == .none) return;
            const effect = motion.spec.resolve(id, sample.level, sample.color) orelse return;
            if (self.len == self.items.len) return;
            self.items[self.len] = .{ .effect = effect, .key = key };
            self.len += 1;
        }
    };

    /// Remembers `snapshot` and returns the effects its changes start: the
    /// bar growing, nodes appearing, and nodes settling. Only a panel that
    /// was already visible animates; its first frame is static.
    pub fn observe(self: *Tracker, snapshot: *const Snapshot, sample: motion.Sample) Transitions {
        var out: Transitions = .{};
        if (snapshot.generation == self.generation and snapshot.turn_id == self.turn_id) return out;
        const shown = visible(snapshot);
        const bar = Fraction.of(snapshot);
        const nodes = snapshot.items();
        if (self.visible and shown and snapshot.turn_id == self.turn_id) {
            if (bar.exceeds(self.bar)) {
                self.bar_from = self.bar;
                out.add(.bar_fill, barKey(bar), sample);
            }
            for (nodes[1..]) |*node| {
                const key = nodeEffectKey(node) orelse continue;
                if (self.find(key.id)) |previous| {
                    if (unsettledState(previous) and !unsettled(node)) out.add(.marker_settle, key, sample);
                } else if (self.complete) {
                    out.add(.node_appear, key, sample);
                }
            }
        }
        if (!bar.eql(self.bar) and !bar.exceeds(self.bar)) self.bar_from = bar;
        self.generation = snapshot.generation;
        self.turn_id = snapshot.turn_id;
        self.visible = shown;
        self.bar = bar;
        self.len = 0;
        self.complete = true;
        for (nodes[@min(nodes.len, 1)..]) |*node| {
            const key = nodeEffectKey(node) orelse continue;
            if (self.len == tracked_capacity) {
                self.complete = false;
                break;
            }
            self.nodes[self.len] = .{ .id = key.id, .state = node.state };
            self.len += 1;
        }
        return out;
    }

    fn find(self: *const Tracker, id: u32) ?progress_graph.NodeState {
        for (self.nodes[0..self.len]) |tracked| if (tracked.id == id) return tracked.state;
        return null;
    }
};

fn unsettledState(state: progress_graph.NodeState) bool {
    return state == .active or state == .queued;
}

/// Eased progress of `effect` on `key` while it runs this frame; records it
/// painted and schedules its next change. Null: paint the resting state.
fn tweenAt(paint: *PanelMotion, options: Options, key: Key, comptime effect: motion.spec.EffectId) ?u16 {
    if (!options.sample.runs(effect)) return null;
    for (options.effects) |active| {
        if (active.effect != effect or !active.key.eql(key)) continue;
        const start = active.startFor(options.sample);
        if (options.sample.tweenDone(effect, start)) return null;
        paint.painted.add(key);
        paint.deadline.tween(options.sample, effect, start);
        return options.sample.tweenProgress(effect, start);
    }
    return null;
}

/// `node_appear`: a new row's text style followed by its foreground eased
/// from muted toward `resting` (or the plain text color when `resting` sets
/// no foreground). Just `resting` when no appear runs on the node.
fn writeTextStyle(writer: *RowWriter, paint: *PanelMotion, options: Options, node: *const Node, resting: []const u8) !void {
    try writer.style(resting);
    if (options.effects.len == 0) return;
    const key = nodeEffectKey(node) orelse return;
    const progress = tweenAt(paint, options, key, .node_appear) orelse return;
    const target = if (shared_theme.sgrForegroundRgb(resting) != null) resting else shared_theme.roleStyle(.primary);
    var buf: [32]u8 = undefined;
    try writer.style(shimmer_runtime.mixStyle(&buf, shared_theme.roleStyle(.muted), target, progress, options.sample.color));
}

/// Node settle over a finished glyph already styled `marker`: full
/// `marker_settle` is bold and eases from the bright text color to the
/// marker; subtle `marker_hold` is bold during its first half.
fn writeSettleStyle(writer: *RowWriter, paint: *PanelMotion, options: Options, node: *const Node, marker: []const u8) !void {
    if (options.effects.len == 0) return;
    const key = nodeEffectKey(node) orelse return;
    if (tweenAt(paint, options, key, .marker_settle)) |progress| {
        var buf: [32]u8 = undefined;
        try writer.style(paper.bold_style);
        try writer.style(shimmer_runtime.mixStyle(&buf, shared_theme.roleStyle(.primary), marker, progress, options.sample.color));
    } else if (tweenAt(paint, options, key, .marker_hold)) |progress| {
        if (progress < 500) try writer.style(paper.bold_style);
    }
}

pub fn rowBudget(terminal_rows: u16) u16 {
    return @min(max_panel_rows, terminal_rows / 3);
}

/// Focused panels may take up to 60% of the terminal.
pub fn focusRowBudget(terminal_rows: u16) u16 {
    return @intCast(@as(u32, terminal_rows) * 3 / 5);
}

/// Tree rows a focused panel can show between its root and hint rows.
pub fn focusBodyRows(max_rows: u16) u16 {
    return @max(1, max_rows -| 2);
}

/// Live work the turn status row cannot carry: the turn root is still
/// running and has a plan with steps, or a delegation in flight. Planning
/// alone shows only on the status row (`Planning  0:03`).
pub fn visible(snapshot: *const Snapshot) bool {
    const nodes = snapshot.items();
    if (nodes.len == 0) return false;
    switch (nodes[0].state) {
        .queued, .active => {},
        .done, .failed => return false,
    }
    return switch (snapshot.plan_status) {
        .ready => nodes.len > 1,
        .planning, .disabled, .failed => delegationLive(nodes),
    };
}

/// The planner is drafting the turn's steps; the status row says so.
pub fn planning(snapshot: *const Snapshot) bool {
    const nodes = snapshot.items();
    if (nodes.len == 0) return false;
    return snapshot.plan_status == .planning and (nodes[0].state == .queued or nodes[0].state == .active);
}

fn delegationLive(nodes: []const Node) bool {
    for (nodes[1..]) |*node| {
        if (node.kind != .subagent) continue;
        switch (node.state) {
            .queued, .active => return true,
            .done, .failed => {},
        }
    }
    return false;
}

/// Rows `compose` produces without composing them.
pub fn rowCount(snapshot: *const Snapshot, max_rows: u16, width: u16, view: View) u16 {
    if (!visible(snapshot) or max_rows == 0) return 0;
    if (chainMode(snapshot, view)) return chainRowCount(snapshot, max_rows, width);
    // Unfocused without a plan: each live child already has its band row.
    if (view.focus == null) return 0;
    const layout = Layout.build(snapshot, max_rows, view);
    return layout.lineCount();
}

/// Compact panels with a plan (or one on the way) show the steps as one
/// chain row; the focused panel keeps the full tree.
fn chainMode(snapshot: *const Snapshot, view: View) bool {
    return view.focus == null and (snapshot.plan_status == .planning or snapshot.plan_status == .ready);
}

/// Delegations are not repeated here: the status band shows each live child.
fn chainRowCount(snapshot: *const Snapshot, max_rows: u16, width: u16) u16 {
    return if (snapshot.plan_status == .planning) 0 else compactGraphRows(snapshot, max_rows, width) orelse 1;
}

/// Distinct children among `nodes`, not calls: repeated `message` calls to one
/// persistent child count once, and each one-off `run` is its own child.
fn distinctChildren(nodes: []const Node) u16 {
    var total: u16 = 0;
    for (nodes, 0..) |*node, index| {
        if (node.kind != .subagent) continue;
        if (seenChild(nodes[0..index], node.agent())) continue;
        total += 1;
    }
    return total;
}

fn seenChild(earlier: []const Node, agent: []const u8) bool {
    if (agent.len == 0) return false;
    for (earlier) |*node| {
        if (node.kind == .subagent and std.mem.eql(u8, node.agent(), agent)) return true;
    }
    return false;
}

/// The planner step the turn is on, one-based among the plan's intents: the
/// first active intent, else the first queued one, else the last. Null
/// before a plan with steps exists.
pub fn currentStep(snapshot: *const Snapshot) ?activity_status.TurnStep {
    if (snapshot.plan_status != .ready) return null;
    var total: u16 = 0;
    var active: ?u16 = null;
    var queued: ?u16 = null;
    for (snapshot.items()) |*node| {
        if (node.kind != .intent) continue;
        total += 1;
        switch (node.state) {
            .active => if (active == null) {
                active = total;
            },
            .queued => if (queued == null) {
                queued = total;
            },
            .done, .failed => {},
        }
    }
    if (total == 0) return null;
    return .{ .index = active orelse queued orelse total, .total = total };
}

const chain_indent = "  ";
const chain_arrow = " → ";
const chain_parallel = " ∥ ";
const separator_cells = 3;

/// Plan intents ordered by layer, plan order within a layer.
const PlanOrder = struct {
    intents: [progress_graph.max_nodes]u16 = undefined,
    len: usize = 0,

    fn build(nodes: []const Node) PlanOrder {
        var order: PlanOrder = .{};
        for (nodes, 0..) |*node, index| {
            if (node.kind != .intent) continue;
            order.intents[order.len] = @intCast(index);
            order.len += 1;
        }
        std.sort.insertion(u16, order.intents[0..order.len], nodes, layerLess);
        return order;
    }

    fn slice(self: *const PlanOrder) []const u16 {
        return self.intents[0..self.len];
    }
};

fn layerLess(nodes: []const Node, a: u16, b: u16) bool {
    return nodes[a].layer < nodes[b].layer;
}

/// Each intent depends on exactly the one before it. Pure chains keep the
/// sequential rendering: no `∥`, no `⊘`, no dependency notes.
fn pureChain(snapshot: *const Snapshot) bool {
    var previous: ?u16 = null;
    for (snapshot.items(), 0..) |*node, index| {
        if (node.kind != .intent) continue;
        const deps = snapshot.dependencies(index);
        if (previous) |prev| {
            if (deps.len != 1 or deps[0] != prev) return false;
        } else if (deps.len != 0) return false;
        previous = @intCast(index);
    }
    return true;
}

fn unsettled(node: *const Node) bool {
    return node.state == .active or node.state == .queued;
}

/// `  ✓ Read → ⠧ Update env ∥ ○ Write trainer → ○ Evaluate`: plan layers in
/// order, parallel steps of one layer joined by `∥`. A pure chain keeps the
/// sequential rendering.
fn writeChainRow(writer: *RowWriter, snapshot: *const Snapshot, options: Options, paint: *PanelMotion) !void {
    try writer.text(chain_indent);
    const nodes = snapshot.items();
    const order = PlanOrder.build(nodes);
    if (pureChain(snapshot)) return writeSequence(writer, nodes, order.slice(), chain_arrow, false, options, paint);
    try writeLayers(writer, nodes, order.slice(), options, paint);
}

/// Every step in order on one row, joined by `separator`. When it does not
/// fit, finished steps before the current one collapse into a leading `…`,
/// then the tail clips.
fn writeSequence(
    writer: *RowWriter,
    nodes: []const Node,
    intents: []const u16,
    separator: []const u8,
    graph: bool,
    options: Options,
    paint: *PanelMotion,
) !void {
    var current: usize = 0;
    for (intents, 0..) |index, position| {
        if (!unsettled(&nodes[index])) continue;
        current = position;
        break;
    }
    // Drop leading steps (never the current one) until the rest fits.
    var first: usize = 0;
    while (first < current and chainWidth(nodes, intents[first..], separator, first > 0) > writer.remaining()) first += 1;
    if (first > 0) {
        try writer.style(shared_theme.roleStyle(.muted));
        try writer.text("…");
        try writer.resetStyle();
    }
    for (intents[first..], first..) |index, position| {
        if (position > first or first > 0) {
            if (writer.remaining() <= separator.len) {
                try writer.style(shared_theme.roleStyle(.muted));
                try writer.text(" …");
                try writer.resetStyle();
                return;
            }
            try writeSeparator(writer, separator);
        }
        if (writer.remaining() < 3) return;
        try writeChainStep(writer, &nodes[index], graph, options, paint);
    }
}

fn chainWidth(nodes: []const Node, intents: []const u16, separator: []const u8, elided: bool) usize {
    var width: usize = chain_indent.len + @as(usize, if (elided) 1 else 0);
    for (intents, 0..) |index, position| {
        if (position > 0 or elided) width += separator.len;
        width += stepWidth(&nodes[index]);
    }
    return width;
}

fn stepWidth(node: *const Node) usize {
    return 2 + display_width.visibleWidth(node.label());
}

fn writeSeparator(writer: *RowWriter, separator: []const u8) !void {
    try writer.style(shared_theme.roleStyle(.border));
    try writer.text(separator);
    try writer.resetStyle();
}

fn writeChainStep(writer: *RowWriter, node: *const Node, graph: bool, options: Options, paint: *PanelMotion) !void {
    try writeStateGlyph(writer, node, graph, options, paint);
    try writeTextStyle(writer, paint, options, node, switch (node.state) {
        .active => paper.bold_style,
        .queued => shared_theme.roleStyle(.muted),
        .done, .failed => "",
    });
    try writer.clipped(node.label(), writer.remaining());
    try writer.resetStyle();
}

/// Layers `[first, last]` of `intents`, bounded by `starts`.
const LayerSpan = struct {
    intents: []const u16,
    starts: []const u16,

    fn count(self: LayerSpan) usize {
        return self.starts.len - 1;
    }

    fn steps(self: LayerSpan, layer: usize) []const u16 {
        return self.intents[self.starts[layer]..self.starts[layer + 1]];
    }

    /// Steps after layer `last`, folded into the trailing `… +N`.
    fn hiddenAfter(self: LayerSpan, last: usize) usize {
        return self.intents.len - self.starts[last + 1];
    }
};

/// Finished leading layers fold into `…` first, then far future layers
/// into `… +N`. When the current layer alone does not fit, its steps take
/// the row as one clipped sequence.
fn writeLayers(writer: *RowWriter, nodes: []const Node, intents: []const u16, options: Options, paint: *PanelMotion) !void {
    var starts_buf: [progress_graph.max_nodes + 1]u16 = undefined;
    var layer_count: usize = 0;
    for (intents, 0..) |index, position| {
        if (position > 0 and nodes[index].layer == nodes[intents[position - 1]].layer) continue;
        starts_buf[layer_count] = @intCast(position);
        layer_count += 1;
    }
    starts_buf[layer_count] = @intCast(intents.len);
    const span: LayerSpan = .{ .intents = intents, .starts = starts_buf[0 .. layer_count + 1] };

    // Every layer before the first one with open work is finished.
    var current = layer_count - 1;
    for (0..layer_count) |layer| {
        for (span.steps(layer)) |index| {
            if (unsettled(&nodes[index])) break;
        } else continue;
        current = layer;
        break;
    }
    const room = writer.remaining();
    var first: usize = 0;
    var last = layer_count - 1;
    while (first < current and layersWidth(nodes, span, first, last) > room) first += 1;
    while (last > current and layersWidth(nodes, span, first, last) > room) last -= 1;
    if (layersWidth(nodes, span, first, last) > room) {
        return writeSequence(writer, nodes, span.steps(current), chain_parallel, true, options, paint);
    }

    if (first > 0) {
        try writer.style(shared_theme.roleStyle(.muted));
        try writer.text("…");
        try writer.resetStyle();
        try writeSeparator(writer, chain_arrow);
    }
    for (first..last + 1) |layer| {
        if (layer > first) try writeSeparator(writer, chain_arrow);
        for (span.steps(layer), 0..) |index, position| {
            if (position > 0) try writeSeparator(writer, chain_parallel);
            try writeChainStep(writer, &nodes[index], true, options, paint);
        }
    }
    if (last + 1 < layer_count) {
        var more_buf: [24]u8 = undefined;
        try writeSeparator(writer, chain_arrow);
        try writer.style(shared_theme.roleStyle(.muted));
        try writer.text(moreLabel(&more_buf, span.hiddenAfter(last)));
        try writer.resetStyle();
    }
}

fn moreLabel(buf: *[24]u8, hidden: usize) []const u8 {
    return std.fmt.bufPrint(buf, "… +{d}", .{hidden}) catch unreachable;
}

/// Cells layers `[first, last]` take with their fold markers.
fn layersWidth(nodes: []const Node, span: LayerSpan, first: usize, last: usize) usize {
    var width: usize = if (first > 0) 1 + separator_cells else 0;
    for (first..last + 1) |layer| {
        if (layer > first) width += separator_cells;
        for (span.steps(layer), 0..) |index, position| {
            if (position > 0) width += separator_cells;
            width += stepWidth(&nodes[index]);
        }
    }
    if (last + 1 < span.count()) {
        var more_buf: [24]u8 = undefined;
        width += separator_cells + display_width.visibleWidth(moreLabel(&more_buf, span.hiddenAfter(last)));
    }
    return width;
}

fn composeChain(alloc: Allocator, snapshot: *const Snapshot, options: Options) !PanelRows {
    var out: PanelRows = .{};
    errdefer out.deinit(alloc);
    var row: std.Io.Writer.Allocating = .init(alloc);
    defer row.deinit();
    var writer: RowWriter = .init(&row, options);
    // While planning the status row already says so, and live children each
    // have a status-band row; the compact panel shows only the plan.
    if (snapshot.plan_status != .planning) {
        if (compactGraphRows(snapshot, options.max_rows, options.width)) |_| {
            try writeCompactGraph(alloc, &out, &writer, snapshot, options);
        } else {
            try writeChainRow(&writer, snapshot, options, &out.motion);
            try out.append(alloc, &row);
        }
    }
    return out;
}

/// The previous, current, and next plan layers around the first unsettled
/// step: the window the compact graph shows.
const GraphWindow = struct {
    first: u16,
    last: u16,
    /// Steps of the widest layer in the window.
    tallest: u16,
};

fn graphWindow(nodes: []const Node) GraphWindow {
    var current: ?u16 = null;
    var max_layer: u16 = 0;
    for (nodes) |*node| {
        if (node.kind != .intent) continue;
        max_layer = @max(max_layer, node.layer);
        if (current == null and unsettled(node)) current = node.layer;
    }
    const center = current orelse max_layer;
    const first = center -| 1;
    const last = @min(max_layer, center + 1);
    var tallest: u16 = 0;
    var layer = first;
    while (layer <= last) : (layer += 1) {
        var count: u16 = 0;
        for (nodes) |*node| count += @intFromBool(node.kind == .intent and node.layer == layer);
        tallest = @max(tallest, count);
    }
    return .{ .first = first, .last = last, .tallest = tallest };
}

/// Rows the compact graph takes, or null when the plan should keep the
/// single chain row: a plain chain, no fork in the window, or a graph
/// taller than the budget or wider than the terminal.
fn compactGraphRows(snapshot: *const Snapshot, max_rows: u16, width: u16) ?u16 {
    if (snapshot.plan_status != .ready or pureChain(snapshot)) return null;
    const nodes = snapshot.items();
    const window = graphWindow(nodes);
    if (window.tallest < 2) return null;
    const rows = 2 * window.tallest - 1;
    if (rows > max_rows) return null;
    // Columns: glyph, space, clipped label, then the edge gap.
    var total: usize = chain_indent.len;
    var layer = window.first;
    while (layer <= window.last) : (layer += 1) {
        var widest: usize = 0;
        for (nodes) |*node| {
            if (node.kind == .intent and node.layer == layer)
                widest = @max(widest, 2 + @min(display_width.visibleWidth(node.label()), plan_graph_layout.max_label_cells));
        }
        total += widest + @as(usize, if (layer < window.last) 5 else 0);
    }
    if (total > width) return null;
    return rows;
}

/// Layout steps for the intents at `picked` (node indices, in plan order).
/// Dependencies outside `picked` are dropped and layers rebase to
/// `first_layer`; every step carries `glyph` as its placeholder state cell.
fn planSteps(arena: Allocator, snapshot: *const Snapshot, picked: []const u16, first_layer: u16, glyph: []const u8) ![]plan_graph_layout.Step {
    const nodes = snapshot.items();
    const position = try arena.alloc(?u32, nodes.len);
    @memset(position, null);
    for (picked, 0..) |index, at| position[index] = @intCast(at);
    const steps = try arena.alloc(plan_graph_layout.Step, picked.len);
    for (steps, picked) |*step, index| {
        var deps: std.ArrayList(u32) = .empty;
        for (snapshot.dependencies(index)) |dep| if (position[dep]) |at| try deps.append(arena, at);
        step.* = .{ .glyph = glyph, .label = nodes[index].label(), .deps = deps.items, .layer = nodes[index].layer - first_layer };
    }
    return steps;
}

/// The window's layers as a small wide graph, one row per output line,
/// with styled state glyphs.
fn writeCompactGraph(alloc: Allocator, out: *PanelRows, writer: *RowWriter, snapshot: *const Snapshot, options: Options) !void {
    const nodes = snapshot.items();
    const window = graphWindow(nodes);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var picked: std.ArrayList(u16) = .empty;
    for (nodes, 0..) |*node, index| {
        if (node.kind == .intent and node.layer >= window.first and node.layer <= window.last) try picked.append(arena, @intCast(index));
    }
    // Placeholder glyph cell; the styled glyph replaces it below.
    const steps = try planSteps(arena, snapshot, picked.items, window.first, glyph_marker);
    const width = options.width -| @as(u16, chain_indent.len);
    const rows = (try plan_graph_layout.wide(arena, steps, width)) orelse return;
    var next: usize = 0;
    for (rows) |text| {
        writer.reset();
        try writer.text(chain_indent);
        var index: usize = 0;
        while (index < text.len) {
            if (std.mem.startsWith(u8, text[index..], glyph_marker)) {
                try writeStateGlyph(writer, &nodes[picked.items[stepAt(steps, next)]], true, options, &out.motion);
                next += 1;
                index += glyph_marker.len;
                // writeStateGlyph adds the space the layout already holds.
                if (index < text.len and text[index] == ' ') index += 1;
                continue;
            }
            const unit = display_width.displayUnitAt(text, index);
            const piece = text[index .. index + unit.byte_len];
            index += unit.byte_len;
            if (isGraphConnector(piece)) {
                try writer.style(shared_theme.roleStyle(.border));
                try writer.text(piece);
                try writer.resetStyle();
            } else try writer.text(piece);
        }
        try out.append(alloc, writer.out);
    }
}

/// Private-use character standing in for a step's state glyph in the
/// layout; one cell wide like every state glyph.
const glyph_marker = "\u{E000}";

/// Steps appear in the wide layout row by row, left to right: the n-th glyph
/// cell belongs to the step at that position in that reading order.
fn stepAt(steps: []const plan_graph_layout.Step, n: usize) usize {
    var layer_count: u32 = 0;
    for (steps) |step| layer_count = @max(layer_count, step.layer + 1);
    var seen: usize = 0;
    var rank: u32 = 0;
    while (true) : (rank += 1) {
        var layer: u32 = 0;
        var any = false;
        while (layer < layer_count) : (layer += 1) {
            var in_layer: u32 = 0;
            for (steps, 0..) |step, index| {
                if (step.layer != layer) continue;
                if (in_layer == rank) {
                    any = true;
                    if (seen == n) return index;
                    seen += 1;
                }
                in_layer += 1;
            }
        }
        if (!any) return 0;
    }
}

fn isGraphConnector(piece: []const u8) bool {
    const connectors = [_][]const u8{ "─", "│", "╭", "╮", "╰", "╯", "├", "┤", "┬", "┴", "┼" };
    for (connectors) |c| if (std.mem.eql(u8, piece, c)) return true;
    return false;
}

/// Tree rows a focused panel scrolls over (unfolded nodes below the root).
pub fn focusRowTotal(snapshot: *const Snapshot, toggled: []const []const u8) u16 {
    if (!visible(snapshot)) return 0;
    var folded: Flags = @splat(false);
    markFolded(snapshot.items(), toggled, &folded);
    var total: u16 = 0;
    for (1..snapshot.items().len) |index| total += @intFromBool(!folded[index]);
    return total;
}

/// Node index shown at focus row `row`, if any.
pub fn focusRowNode(snapshot: *const Snapshot, toggled: []const []const u8, row: u16) ?usize {
    if (!visible(snapshot)) return null;
    const nodes = snapshot.items();
    var folded: Flags = @splat(false);
    markFolded(nodes, toggled, &folded);
    var seen: u16 = 0;
    for (1..nodes.len) |index| {
        if (folded[index]) continue;
        if (seen == row) return index;
        seen += 1;
    }
    return null;
}

/// Focus row of the node with `key`, if it is currently unfolded.
pub fn focusRowOfKey(snapshot: *const Snapshot, toggled: []const []const u8, key: []const u8) ?u16 {
    if (!visible(snapshot) or key.len == 0) return null;
    const nodes = snapshot.items();
    var folded: Flags = @splat(false);
    markFolded(nodes, toggled, &folded);
    var seen: u16 = 0;
    for (1..nodes.len) |index| {
        if (folded[index]) continue;
        if (std.mem.eql(u8, nodes[index].key(), key)) return seen;
        seen += 1;
    }
    return null;
}

/// Whether Enter on this node changes anything: an intent with delegations.
pub fn foldable(snapshot: *const Snapshot, index: usize) bool {
    const nodes = snapshot.items();
    return nodes[index].key().len > 0 and hasDelegations(nodes, index);
}

/// Only intents fold, and only when they started delegations.
fn hasDelegations(nodes: []const Node, index: usize) bool {
    return nodes[index].kind == .intent and descendantCount(nodes, index) > 0;
}

/// Scroll offset that keeps `cursor` inside a `body`-row window over `total` rows.
pub fn followCursor(scroll: u16, cursor: u16, body: u16, total: u16) u16 {
    const window = @max(body, 1);
    const max_scroll = total -| window;
    var next = @min(scroll, max_scroll);
    if (cursor < next) next = cursor;
    if (cursor >= next + window) next = cursor + 1 - window;
    return @min(next, max_scroll);
}

pub fn compose(alloc: Allocator, snapshot: *const Snapshot, options: Options) !PanelRows {
    if (options.width == 0) return .{};
    var out: PanelRows = .{};
    errdefer out.deinit(alloc);
    if (!visible(snapshot) or options.max_rows == 0) return out;
    if (chainMode(snapshot, options.view)) return composeChain(alloc, snapshot, options);
    // Without a plan, live children each have a status-band row; the compact
    // panel adds nothing. Focusing still shows the full tree.
    if (options.view.focus == null) return out;

    const nodes = snapshot.items();
    var layout = Layout.build(snapshot, options.max_rows, options.view);
    // Lanes need every intent row present: the focused view lists them all
    // (scrolling only moves the window), and a ready plan supplies the edges.
    const draw_lanes = layout.graph and snapshot.plan_status == .ready and hasDependencyEdge(snapshot);
    var lanes: ?IntentLanes = if (draw_lanes) try IntentLanes.init(alloc, snapshot) else null;
    defer if (lanes) |*value| value.deinit(alloc);
    if (lanes) |*value| layout.lanes = value;
    var row: std.Io.Writer.Allocating = .init(alloc);
    defer row.deinit();

    var writer: RowWriter = .init(&row, options);
    try writeRootRow(&writer, snapshot, options, &out.motion);
    try out.append(alloc, &row);

    const cursor_node = layout.focus.cursor_node;
    const selection_frame = selection_motion.Frame.init(options.sample, options.effects);
    for (1..nodes.len) |index| {
        if (!layout.shown[index]) continue;
        writer.reset();
        const is_cursor = cursor_node == index;
        try writeNodeRow(&writer, snapshot, &layout, index, options, is_cursor, &selection_frame, &out.motion);
        try out.append(alloc, &row);
    }

    writer.reset();
    try writeFocusHintRow(&writer, layout.focus, options.locale);
    try out.append(alloc, &row);
    return out;
}

fn hasDependencyEdge(snapshot: *const Snapshot) bool {
    for (snapshot.items(), 0..) |*node, index| {
        if (node.kind == .intent and snapshot.dependencies(index).len > 0) return true;
    }
    return false;
}

/// Dependency lanes for the intents of a graph plan, drawn in plan order
/// (the tree's row order) with `plan_graph_layout.gutterPlanOrder`. Rows
/// are padded to one width so labels line up.
const IntentLanes = struct {
    /// Gutter text per node index; empty for non-intents.
    rows: [][]u8,
    /// Lanes passing a delegation row under each intent: `│` kept, joins
    /// and the intent's own dot dropped.
    passing: [][]u8,
    gutter: plan_graph_layout.Gutter,

    fn init(alloc: Allocator, snapshot: *const Snapshot) !IntentLanes {
        const nodes = snapshot.items();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var intents: std.ArrayList(u16) = .empty;
        for (nodes, 0..) |*node, index| if (node.kind == .intent) try intents.append(arena, @intCast(index));
        const steps = try planSteps(arena, snapshot, intents.items, 0, "");
        var gutter = try plan_graph_layout.gutterPlanOrder(alloc, steps);
        errdefer gutter.deinit(alloc);

        const rows = try alloc.alloc([]u8, nodes.len);
        errdefer alloc.free(rows);
        @memset(rows, &.{});
        const passing = try alloc.alloc([]u8, nodes.len);
        errdefer alloc.free(passing);
        @memset(passing, &.{});
        errdefer for (rows, passing) |row, pass| {
            alloc.free(row);
            alloc.free(pass);
        };
        for (gutter.order, gutter.rows) |at, text| {
            const index = intents.items[at];
            rows[index] = try padTo(alloc, text, gutter.width);
            passing[index] = try passingLanes(alloc, rows[index]);
        }
        return .{ .rows = rows, .passing = passing, .gutter = gutter };
    }

    fn deinit(self: *IntentLanes, alloc: Allocator) void {
        for (self.rows, self.passing) |row, pass| {
            alloc.free(row);
            alloc.free(pass);
        }
        alloc.free(self.rows);
        alloc.free(self.passing);
        self.gutter.deinit(alloc);
    }

    fn rowFor(self: *const IntentLanes, index: usize) []const u8 {
        return self.rows[index];
    }

    fn passingFor(self: *const IntentLanes, intent: usize) []const u8 {
        return self.passing[intent];
    }

    fn padTo(alloc: Allocator, text: []const u8, cells: usize) ![]u8 {
        const have = display_width.visibleWidth(text);
        const out = try alloc.alloc(u8, text.len + (cells -| have));
        @memcpy(out[0..text.len], text);
        @memset(out[text.len..], ' ');
        return out;
    }

    /// The lanes that continue past an intent row: every lane cell becomes
    /// `│` when a lane keeps going below (`│`, `├`, `┤`, `┼`, or this
    /// intent's own `●`), else a space.
    fn passingLanes(alloc: Allocator, row: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        var index: usize = 0;
        while (index < row.len) {
            const unit = display_width.displayUnitAt(row, index);
            const piece = row[index .. index + unit.byte_len];
            index += unit.byte_len;
            const goes_on = std.mem.eql(u8, piece, "│") or std.mem.eql(u8, piece, "├") or
                std.mem.eql(u8, piece, "┤") or std.mem.eql(u8, piece, "┼") or std.mem.eql(u8, piece, "•");
            try out.appendSlice(alloc, if (goes_on) "│" else " ");
        }
        return out.toOwnedSlice(alloc);
    }
};

const Flags = [progress_graph.max_nodes]bool;

const FocusWindow = struct {
    start: u16,
    end: u16,
    total: u16,
    cursor_node: ?usize,
};

const Layout = struct {
    /// Nodes that get a row this frame.
    shown: Flags = @splat(false),
    linked: Flags = @splat(false),
    /// Collapsed (folded) node: its descendants are summarized on its row.
    folds: Flags = @splat(false),
    focus: FocusWindow = undefined,
    /// Not a pure chain: intent rows carry blocked markers and dependencies.
    graph: bool = false,
    /// Graph plans in the composed tree: dependency lanes for intent rows.
    lanes: ?*const IntentLanes = null,

    fn build(snapshot: *const Snapshot, max_rows: u16, view: View) Layout {
        const nodes = snapshot.items();
        var layout: Layout = .{ .graph = !pureChain(snapshot) };
        var folded: Flags = @splat(false);
        markFolded(nodes, view.toggled, &folded);
        for (1..nodes.len) |index| {
            layout.folds[index] = !folded[index] and isCollapsed(nodes, view.toggled, index);
        }

        const focus = view.focus.?;
        const body = focusBodyRows(max_rows);
        var total: u16 = 0;
        for (1..nodes.len) |index| total += @intFromBool(!folded[index]);
        const cursor = @min(focus.cursor, total -| 1);
        const start = followCursor(focus.scroll, cursor, body, total);
        const end = @min(total, start + body);
        var window: FocusWindow = .{ .start = start, .end = end, .total = total, .cursor_node = null };
        var row: u16 = 0;
        for (1..nodes.len) |index| {
            if (folded[index]) continue;
            layout.linked[index] = true;
            layout.shown[index] = row >= start and row < end;
            if (row == cursor) window.cursor_node = index;
            row += 1;
        }
        layout.focus = window;
        return layout;
    }

    fn lineCount(self: *const Layout) u16 {
        var count: u16 = 2;
        for (self.shown) |shown| count += @intFromBool(shown);
        return count;
    }
};

/// Finished intents fold their delegations by default; a toggled key flips
/// the node's default either way.
fn isCollapsed(nodes: []const Node, toggled: []const []const u8, index: usize) bool {
    const node = &nodes[index];
    if (!hasDelegations(nodes, index)) return false;
    const default_collapsed = node.state == .done;
    return default_collapsed != isToggled(toggled, node.key());
}

fn isToggled(toggled: []const []const u8, key: []const u8) bool {
    if (key.len == 0) return false;
    for (toggled) |candidate| {
        if (std.mem.eql(u8, candidate, key)) return true;
    }
    return false;
}

/// Marks nodes hidden inside a collapsed ancestor. Pre-order guarantees a
/// parent's flags are final before its children are visited.
fn markFolded(nodes: []const Node, toggled: []const []const u8, folded: *Flags) void {
    for (1..nodes.len) |index| {
        const parent = nodes[index].parent.?;
        if (parent != 0) folded[index] = folded[parent] or isCollapsed(nodes, toggled, parent);
    }
}

fn descendantCount(nodes: []const Node, index: usize) usize {
    var count: usize = 0;
    for (nodes[index + 1 ..]) |*node| {
        if (node.depth <= nodes[index].depth) break;
        count += 1;
    }
    return count;
}

fn hasLaterSibling(nodes: []const Node, layout: *const Layout, index: usize) bool {
    const parent = nodes[index].parent;
    for (nodes[index + 1 ..], index + 1..) |*node, later| {
        if (layout.linked[later] and node.parent == parent) return true;
    }
    return false;
}

const RowWriter = struct {
    out: *std.Io.Writer.Allocating,
    row: paper.RowBuilder,

    fn init(out: *std.Io.Writer.Allocating, options: Options) RowWriter {
        var row: paper.RowBuilder = .init(&out.writer, options.width);
        row.color = row.color and options.sample.color != .none;
        return .{ .out = out, .row = row };
    }

    fn reset(self: *RowWriter) void {
        self.row.column = 0;
    }

    fn remaining(self: *const RowWriter) usize {
        return self.row.remaining();
    }

    // Progress composes bold and a sampled motion color before writing a
    // glyph or label; both remain in effect for that one run.
    fn style(self: *RowWriter, sgr: []const u8) !void {
        if (self.row.color) try self.out.writer.writeAll(sgr);
    }

    fn resetStyle(self: *RowWriter) !void {
        if (self.row.color) try self.out.writer.writeAll(paper.reset_style);
    }

    fn text(self: *RowWriter, bytes: []const u8) !void {
        try self.row.appendRawStyle("", bytes);
    }

    fn clipped(self: *RowWriter, raw: []const u8, max_cells: usize) !void {
        try self.row.appendEllipsizedRaw("", raw, max_cells);
    }

    fn pad(self: *RowWriter, target: usize) !void {
        try self.row.padToColumn(target);
    }
};

/// Replaces control bytes so snapshot text can never emit escapes.
fn sanitize(buf: []u8, raw: []const u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < raw.len and len < buf.len) {
        const byte = raw[index];
        if (byte < 0x20 or byte == 0x7f) {
            buf[len] = ' ';
            len += 1;
            index += 1;
            continue;
        }
        // C1 controls encode as C2 80..9F.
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

fn formatElapsed(buf: *[16]u8, elapsed_ms: i64) []const u8 {
    const total_seconds: u64 = @intCast(@divTrunc(@max(elapsed_ms, 0), 1000));
    const hours = total_seconds / 3600;
    const minutes = (total_seconds / 60) % 60;
    const seconds = total_seconds % 60;
    if (hours > 0) return std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ hours, minutes, seconds }) catch unreachable;
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ minutes, seconds }) catch unreachable;
}

/// Planning shows a lone animated `Planning…` root; a ready plan adds the
/// goal, elapsed time, and the intent bar and counts; without a plan the
/// root carries only the goal and elapsed time above live delegations.
fn writeRootRow(writer: *RowWriter, snapshot: *const Snapshot, options: Options, paint: *PanelMotion) !void {
    const nodes = snapshot.items();
    const root = &nodes[0];
    if (snapshot.plan_status == .planning) {
        try writer.style(paper.bold_style);
        try writer.text("◆ ");
        try writer.clipped(ui_text.text(options.locale, .progress_planning), writer.remaining());
        try writer.resetStyle();
        if (writer.remaining() >= 2) {
            try writer.text(" ");
            try writer.style(shared_theme.roleStyle(.primary));
            if (options.animate_loops and options.sample.runs(.spinner)) {
                try writer.text(shimmer_runtime.spinnerFrame(options.sample));
                shimmer_runtime.activityLoops(&paint.deadline, options.sample);
            } else {
                try writer.text(static_active_glyph);
            }
            try writer.resetStyle();
        }
        return;
    }

    const started = if (snapshot.turn_started_ms != 0) snapshot.turn_started_ms else root.started_ms;
    var elapsed_buf: [16]u8 = undefined;
    const elapsed = formatElapsed(&elapsed_buf, options.now_ms - started);
    const show_counts = snapshot.plan_status == .ready and snapshot.known > 0;
    var counts_buf: [48]u8 = undefined;
    const counts: []const u8 = if (!show_counts)
        ""
    else if (snapshot.failed > 0)
        std.fmt.bufPrint(&counts_buf, "{d}/{d} ✗{d}", .{ snapshot.done, snapshot.known, snapshot.failed }) catch unreachable
    else
        std.fmt.bufPrint(&counts_buf, "{d}/{d}", .{ snapshot.done, snapshot.known }) catch unreachable;
    const goal = if (root.label().len > 0) root.label() else ui_text.text(options.locale, .progress_turn);

    // Tail: " elapsed[  bar counts]"; the goal takes whatever is left.
    const counts_cells = display_width.visibleWidth(counts);
    const tail_fixed = 1 + elapsed.len + if (show_counts) 2 + counts_cells else 0;
    const goal_min: usize = @min(display_width.visibleWidth(goal), 12);
    const bar_room = writer.row.width -| (2 + goal_min + tail_fixed + 1);
    const bar_cells = if (show_counts) @min(max_bar_cells, bar_room) else 0;
    const show_bar = bar_cells >= min_bar_cells;
    const tail = tail_fixed + if (show_bar) bar_cells + 1 else 0;

    try writer.style(paper.bold_style);
    try writer.text("◆ ");
    try writer.clipped(goal, writer.remaining() -| tail);
    try writer.resetStyle();
    try writer.text(" ");
    try writer.style(shared_theme.roleStyle(.muted));
    try writer.text(elapsed);
    try writer.resetStyle();
    if (!show_counts) return;
    try writer.text("  ");
    if (show_bar) {
        try writeBar(writer, snapshot, bar_cells, options, paint);
        try writer.text(" ");
    }
    try writer.style(shared_theme.roleStyle(.primary));
    try writer.clipped(counts, writer.remaining());
    try writer.resetStyle();
}

/// Filled cells, a pulsing edge cell while work remains, then the rest.
/// `bar_fill` grows the fill from `options.bar_from` in half cells, `╸`
/// marking an odd half.
fn writeBar(writer: *RowWriter, snapshot: *const Snapshot, cells: usize, options: Options, paint: *PanelMotion) !void {
    const target = Fraction.of(snapshot).halves(cells);
    const halves = if (tweenAt(paint, options, barKey(Fraction.of(snapshot)), .bar_fill)) |progress| blk: {
        const from = @min(options.bar_from.halves(cells), target);
        break :blk from + (target - from) * progress / 1000;
    } else target;
    var pulse_buf: [32]u8 = undefined;
    const pulse = if ((halves + 1) / 2 < cells and options.animate_loops and options.sample.runs(.spinner)) pulse: {
        paint.deadline.loop(options.sample, .breath);
        break :pulse shimmer_runtime.writePulseStyle(&pulse_buf, options.sample);
    } else null;
    try (paper.CompactMeter{ .width = cells, .filled_halves = halves, .edge_style = pulse }).write(&writer.row);
}

fn writeFocusHintRow(writer: *RowWriter, focus: FocusWindow, locale: i18n.Locale) !void {
    var position_buf: [64]u8 = undefined;
    var position_writer: std.Io.Writer = .fixed(&position_buf);
    ui_text.format(&position_writer, locale, .progress_rows, .{ focus.start + 1, focus.end, focus.total }) catch unreachable;
    var groups: [paper.KeyHintRail.max_groups]paper.KeyHintRail.KeyGroup = undefined;
    try writer.row.inset(paper.sheet_inset);
    try (paper.KeyHintRail{
        .groups = paper.KeyHintRail.parseGroups(ui_text.text(locale, .progress_focus_hint), &groups),
        .drop_leading = true,
        .keep = 2,
        .right = .{ .text = position_writer.buffered() },
    }).write(&writer.row);
}

/// `graph` plans mark pending steps behind a failed dependency with `⊘`.
fn writeStateGlyph(writer: *RowWriter, node: *const Node, graph: bool, options: Options, paint: *PanelMotion) !void {
    // Delegations carry identity by name and glyph, not by hue.
    if (graph and node.readiness == .blocked) {
        try writer.style(shared_theme.roleStyle(.warning));
        try writer.text("⊘");
        try writer.resetStyle();
        try writer.text(" ");
        return;
    }
    switch (node.state) {
        .active => {
            try writer.style(if (node.kind == .intent) paper.bold_style else shared_theme.roleStyle(.secondary));
            if (options.animate_loops and options.sample.runs(.spinner)) {
                try writer.text(shimmer_runtime.spinnerFrame(options.sample));
                shimmer_runtime.activityLoops(&paint.deadline, options.sample);
            } else {
                try writer.text(static_active_glyph);
            }
        },
        .done => {
            try writer.style(shared_theme.roleStyle(.success));
            try writeSettleStyle(writer, paint, options, node, shared_theme.roleStyle(.success));
            try writer.text("✓");
        },
        .failed => {
            try writer.style(shared_theme.roleStyle(.err));
            try writeSettleStyle(writer, paint, options, node, shared_theme.roleStyle(.err));
            try writer.text("✗");
        },
        .queued => {
            try writer.style(shared_theme.roleStyle(.muted));
            try writer.text("○");
        },
    }
    try writer.resetStyle();
    try writer.text(" ");
}

fn writeNodeRow(
    writer: *RowWriter,
    snapshot: *const Snapshot,
    layout: *const Layout,
    index: usize,
    options: Options,
    /// The focus cursor: an accent caret in the connector, in every color mode.
    cursor_marker: bool,
    selection_frame: *const selection_motion.Frame,
    paint: *PanelMotion,
) !void {
    const nodes = snapshot.items();
    const node = &nodes[index];

    if (layout.lanes) |lanes| if (node.kind == .intent) {
        // Graph plans: the dependency lanes replace the tree connector.
        if (cursor_marker) try writeCaret(writer, selection_frame, paint) else try writer.text(" ");
        try writer.style(shared_theme.roleStyle(.border));
        try writer.text(lanes.rowFor(index));
        try writer.text(" ");
        try writer.resetStyle();
        try writeStateGlyph(writer, node, true, options, paint);
        try writeIntentLabel(writer, snapshot, layout, index, options, paint);
        return;
    };

    // Ancestor rails, outermost first (depth 1 .. depth - 1).
    var ancestors: [8]usize = undefined;
    var ancestor_len: usize = 0;
    var cursor = node.parent;
    while (cursor) |parent| {
        if (parent == 0 or ancestor_len == ancestors.len) break;
        ancestors[ancestor_len] = parent;
        ancestor_len += 1;
        cursor = nodes[parent].parent;
    }
    try writer.style(shared_theme.roleStyle(.border));
    if (layout.lanes) |lanes| {
        // A delegation under a graph intent: the lanes passing its row,
        // then its own tree rail.
        try writer.text(" ");
        try writer.text(lanes.passingFor(ancestors[ancestor_len -| 1]));
        try writer.text(" ");
    }
    var rail = ancestor_len;
    while (rail > 0) {
        rail -= 1;
        if (layout.lanes != null and rail == ancestor_len - 1) continue;
        try writer.text(if (hasLaterSibling(nodes, layout, ancestors[rail])) "│  " else "   ");
    }
    const later = hasLaterSibling(nodes, layout, index);
    if (cursor_marker) {
        try writer.text(if (later) "├" else "└");
        try writer.resetStyle();
        try writeCaret(writer, selection_frame, paint);
        try writer.text(" ");
    } else {
        try writer.text(if (later) "├─ " else "└─ ");
    }
    try writer.resetStyle();

    try writeStateGlyph(writer, node, layout.graph, options, paint);

    switch (node.kind) {
        .intent => try writeIntentLabel(writer, snapshot, layout, index, options, paint),
        .subagent => try writeDelegationLabel(writer, node, options, paint),
        .turn => unreachable,
    }
}

fn writeCaret(writer: *RowWriter, frame: *const selection_motion.Frame, paint: *PanelMotion) !void {
    if (writer.remaining() == 0) return;
    try (paper.SelectionRow{ .selected = true, .tint = frame.tint(.progress_focus), .diffuse_caret = true }).writeCaret(&writer.row);
    frame.notePainted(.progress_focus, &paint.painted, &paint.deadline);
}

/// Free-text intent, with a dim count of its folded delegations and, in
/// graph plans, the steps it waits on (or the failed one blocking it).
fn writeIntentLabel(writer: *RowWriter, snapshot: *const Snapshot, layout: *const Layout, index: usize, options: Options, paint: *PanelMotion) !void {
    const locale = options.locale;
    const nodes = snapshot.items();
    const node = &nodes[index];
    var suffix_buf: [48]u8 = undefined;
    var suffix_writer: std.Io.Writer = .fixed(&suffix_buf);
    const folded = if (layout.folds[index]) distinctChildren(nodes[index + 1 ..][0..descendantCount(nodes, index)]) else 0;
    if (folded == 1) {
        ui_text.format(&suffix_writer, locale, .progress_folded_one, .{folded}) catch unreachable;
    } else if (folded > 1) {
        ui_text.format(&suffix_writer, locale, .progress_folded_other, .{folded}) catch unreachable;
    }
    const suffix: []const u8 = suffix_writer.buffered();
    const suffix_reserve: usize = if (suffix.len > 0) display_width.visibleWidth(suffix) + 1 else 0;
    const label_room = @max(writer.remaining() -| suffix_reserve, @min(8, writer.remaining()));
    const label_style: []const u8 = switch (node.state) {
        .active => paper.bold_style,
        .queued => shared_theme.roleStyle(.primary),
        .done, .failed => "",
    };
    try writeTextStyle(writer, paint, options, node, label_style);
    try writer.clipped(node.label(), label_room);
    try writer.resetStyle();
    if (suffix.len > 0 and writer.remaining() > 1) {
        try writer.text(" ");
        try writer.style(shared_theme.roleStyle(.muted));
        try writer.clipped(suffix, writer.remaining());
        try writer.resetStyle();
    }
    if (layout.graph) try writeDependencyNote(writer, snapshot, index, locale);
}

const dependency_gap = "  ";

/// `  blocked by: X` naming the failed step a blocked one is stuck behind.
/// The dependency lanes beside each row already show what it waits on.
fn writeDependencyNote(writer: *RowWriter, snapshot: *const Snapshot, index: usize, locale: i18n.Locale) !void {
    const nodes = snapshot.items();
    if (writer.remaining() <= dependency_gap.len + 1) return;
    if (nodes[index].readiness != .blocked) return;
    const cause = failedCause(snapshot, index) orelse return;
    try writer.text(dependency_gap);
    try writer.style(shared_theme.roleStyle(.warning));
    try writer.text(ui_text.text(locale, .progress_blocked_by));
    try writer.clipped(nodes[cause].label(), writer.remaining());
    try writer.resetStyle();
}

/// The failed step behind a blocked one: a failed dependency, else the cause
/// of a blocked dependency. Dependencies are acyclic, so the walk ends.
fn failedCause(snapshot: *const Snapshot, index: usize) ?usize {
    const nodes = snapshot.items();
    var current = index;
    walk: while (true) {
        const deps = snapshot.dependencies(current);
        for (deps) |dep| if (nodes[dep].state == .failed) return dep;
        for (deps) |dep| if (nodes[dep].readiness == .blocked) {
            current = dep;
            continue :walk;
        };
        return null;
    }
}

/// Agent name in the secondary tone (bold while it works), the retained
/// delegation task, and the running time while it works, right-aligned at
/// the readable measure so it stays near the row it belongs to.
fn writeDelegationLabel(writer: *RowWriter, node: *const Node, options: Options, paint: *PanelMotion) !void {
    var elapsed_buf: [16]u8 = undefined;
    const elapsed: []const u8 = if (node.state == .active)
        formatElapsed(&elapsed_buf, options.now_ms - node.started_ms)
    else
        "";
    const edge = @min(writer.row.width, assistant_wrap.readable_measure_cells + 2);
    const elapsed_reserve: usize = if (elapsed.len > 0 and edge -| writer.row.column > elapsed.len + 8) elapsed.len + 2 else 0;
    const content_end = edge - elapsed_reserve;

    var style_buf: [32]u8 = undefined;
    try writeTextStyle(writer, paint, options, node, delegationNameStyle(&style_buf, node, options.sample.color));
    try writer.clipped(node.label(), @min(max_name_cells, content_end -| writer.row.column));
    try writer.resetStyle();

    const task = node.detail();
    if (task.len > 0 and writer.row.column + 1 < content_end) {
        try writer.text(" ");
        try writer.style(shared_theme.roleStyle(.muted));
        try writer.clipped(task, content_end -| writer.row.column);
        try writer.resetStyle();
    }
    if (elapsed_reserve > 0) {
        try writer.pad(edge - elapsed.len);
        try writer.style(shared_theme.roleStyle(.muted));
        try writer.text(elapsed);
        try writer.resetStyle();
    }
}

/// The delegated agent's name: secondary tone, bold while the agent works.
fn delegationNameStyle(buf: *[32]u8, node: *const Node, color: ColorCapability) []const u8 {
    if (color == .none) return "";
    const secondary = shared_theme.roleStyle(.secondary);
    if (node.state != .active) return secondary;
    return std.fmt.bufPrint(buf, "{s}{s}", .{ paper.bold_style, secondary }) catch secondary;
}

// ---------------------------------------------------------------- tests

fn testSetNode(
    alloc: Allocator,
    snapshot: *Snapshot,
    kind: progress_graph.NodeKind,
    state: progress_graph.NodeState,
    parent: ?u16,
    label: []const u8,
    detail: []const u8,
    started_ms: i64,
) !void {
    var node: Node = .{
        .kind = kind,
        .state = state,
        .parent = parent,
        .depth = if (parent) |p| snapshot.items()[p].depth + 1 else 0,
        .started_ms = started_ms,
    };
    @memcpy(node.label_buf[0..label.len], label);
    node.label_len = @intCast(label.len);
    @memcpy(node.detail_buf[0..detail.len], detail);
    node.detail_len = @intCast(detail.len);
    try snapshot.append(alloc, node);
}

/// Gives the newest node a stable key.
fn testKey(snapshot: *Snapshot, key: []const u8) void {
    const node = &snapshot.nodes.items[snapshot.nodes.items.len - 1];
    @memcpy(node.key_buf[0..key.len], key);
    node.key_len = @intCast(key.len);
}

/// Gives the newest delegation the persistent child it addresses, arriving
/// in row order.
fn testAgent(snapshot: *Snapshot, agent: []const u8) void {
    const node = &snapshot.nodes.items[snapshot.nodes.items.len - 1];
    @memcpy(node.agent_buf[0..agent.len], agent);
    node.agent_len = @intCast(agent.len);
    node.ordinal = @intCast(snapshot.nodes.items.len - 1);
}

/// Gives the newest intent its dependencies (indices into `items()`), layer,
/// and readiness, as the graph derives them.
fn testDepend(alloc: Allocator, snapshot: *Snapshot, deps: []const u16, layer: u16, readiness: progress_graph.Readiness) !void {
    const node = &snapshot.nodes.items[snapshot.nodes.items.len - 1];
    node.deps_start = @intCast(snapshot.deps.items.len);
    node.deps_len = @intCast(deps.len);
    node.layer = layer;
    node.readiness = readiness;
    try snapshot.deps.appendSlice(alloc, deps);
}

fn testPlain(alloc: Allocator, styled: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < styled.len) {
        if (styled[index] == 0x1b) {
            index = display_width.ansiSequenceEnd(styled, index);
            continue;
        }
        try out.append(alloc, styled[index]);
        index += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn expectRowPrefix(alloc: Allocator, rows: *const PanelRows, row: usize, prefix: []const u8) !void {
    const plain = try testPlain(alloc, rows.lines.items[row]);
    defer mem_utils.free(alloc, plain);
    if (!std.mem.startsWith(u8, plain, prefix)) {
        std.debug.print("row {d}: '{s}' lacks prefix '{s}'\n", .{ row, plain, prefix });
        return error.TestExpectedPrefix;
    }
}

test "distinct children count persistent agents once and each one-off run" {
    const alloc = std.testing.allocator;
    var snapshot: Snapshot = .empty;
    defer snapshot.deinit(alloc);
    try testSetNode(alloc, &snapshot, .turn, .active, null, "Turn", "", 0);
    for ([_][]const u8{ "recording", "clipboard", "windows", "windows", "linux", "windows", "review", "clipboard" }) |agent| {
        try testSetNode(alloc, &snapshot, .subagent, .active, 0, agent, "Work", 0);
        testAgent(&snapshot, agent);
    }
    try std.testing.expectEqual(@as(u16, 5), distinctChildren(snapshot.items()));
    for (0..2) |_| try testSetNode(alloc, &snapshot, .subagent, .active, 0, "agent", "Survey", 0);
    try std.testing.expectEqual(@as(u16, 7), distinctChildren(snapshot.items()));
}

test "progress panel chain truncates labels by display width at narrow widths" {
    const alloc = std.testing.allocator;
    var snapshot: Snapshot = .empty;
    defer snapshot.deinit(alloc);
    snapshot.generation = 1;
    snapshot.plan_status = .ready;
    snapshot.known = 1;
    try testSetNode(alloc, &snapshot, .turn, .active, null, "認証トークンの更新競合を修正", "", 0);
    try testSetNode(alloc, &snapshot, .intent, .active, 0, "ロック順序を修正する", "", 0);
    try testSetNode(alloc, &snapshot, .subagent, .active, 1, "レビュアー担当者", "日本語のファイル名を読んでいます.zig", 0);

    for ([_]u16{ 8, 13, 20, 27 }) |width| {
        var rows = try compose(alloc, &snapshot, .{ .width = width, .max_rows = 8, .now_ms = 5_000 });
        defer rows.deinit(alloc);
        // The chain only; the live child is a status-band row.
        try std.testing.expectEqual(@as(usize, 1), rows.lines.items.len);
        for (rows.lines.items) |line| {
            const plain = try testPlain(alloc, line);
            defer alloc.free(plain);
            try std.testing.expect(display_width.visibleWidth(plain) <= width);
            try std.testing.expect(std.unicode.utf8ValidateSlice(plain));
        }
        if (width == 13) try std.testing.expect(std.mem.find(u8, rows.lines.items[0], "…") != null);
    }
}

test "progress panel chain keeps every step in order and elides finished ones that do not fit" {
    const alloc = std.testing.allocator;
    var snapshot = try planSnapshot(alloc);
    defer snapshot.deinit(alloc);
    var wide = try compose(alloc, &snapshot, .{ .width = 100, .max_rows = 8, .now_ms = 5_000, .sample = .{ .level = .off } });
    defer wide.deinit(alloc);
    // The chain only; live children are status-band rows.
    try std.testing.expectEqual(@as(usize, 1), wide.lines.items.len);
    const chain = try testPlain(alloc, wide.lines.items[0]);
    defer alloc.free(chain);
    try std.testing.expectEqualStrings("  ✓ Locate the refresh path → ● Patch the lock ordering → ○ Run the test suite", chain);
    try std.testing.expect(std.mem.find(u8, wide.lines.items[0], paper.bold_style ++ "Patch") != null);
    try std.testing.expectEqual(@as(u16, 1), rowCount(&snapshot, 8, 80, .{}));
    try std.testing.expectEqual(activity_status.TurnStep{ .index = 2, .total = 3 }, currentStep(&snapshot).?);

    var narrow = try compose(alloc, &snapshot, .{ .width = 56, .max_rows = 8, .now_ms = 5_000, .sample = .{ .level = .off } });
    defer narrow.deinit(alloc);
    const elided = try testPlain(alloc, narrow.lines.items[0]);
    defer alloc.free(elided);
    try std.testing.expectEqualStrings("  … → ● Patch the lock ordering → ○ Run the test suite", elided);
}

/// Runs `observe` on `snapshot` and queues its transitions like the app.
fn testObserve(tracker: *Tracker, set: *motion.effects.ActiveSet, snapshot: *const Snapshot, sample: motion.Sample) Tracker.Transitions {
    const transitions = tracker.observe(snapshot, sample);
    for (transitions.slice()) |transition| set.queue(transition.effect, transition.key);
    return transitions;
}

fn testFocused(alloc: Allocator, snapshot: *const Snapshot, tracker: *const Tracker, set: *const motion.effects.ActiveSet, sample: motion.Sample) !PanelRows {
    return compose(alloc, snapshot, .{
        .width = 70,
        .max_rows = 8,
        .now_ms = 5_000,
        .sample = sample,
        .view = .{ .focus = .{} },
        .effects = set.slice(),
        .bar_from = tracker.bar_from,
    });
}

test "bar fill grows from the old length in half cells and lands on the new one" {
    const alloc = std.testing.allocator;
    var snapshot = try planSnapshot(alloc);
    defer snapshot.deinit(alloc);
    var tracker: Tracker = .{};
    var set: motion.effects.ActiveSet = .{};
    // The panel's first frame is static.
    try std.testing.expectEqual(@as(u8, 0), testObserve(&tracker, &set, &snapshot, .{ .now_ms = 900 }).len);

    // 1/3 -> 2/3 of a 14-cell bar: 4 cells grow to 9.
    snapshot.generation = 2;
    snapshot.done = 2;
    snapshot.nodes.items[3].state = .done;
    _ = testObserve(&tracker, &set, &snapshot, .{ .now_ms = 1_000 });
    const start: motion.Sample = .{ .now_ms = 1_000 };
    var first = try testFocused(alloc, &snapshot, &tracker, &set, start);
    defer first.deinit(alloc);
    // Filled cells, the pulsing edge cell, then the rest.
    try expectRowContains(alloc, &first, 0, "  ━━━━━░░░░░░░░░ 2/3");
    try std.testing.expect(first.motion.painted.contains(barKey(Fraction.of(&snapshot))));
    try std.testing.expectEqual(@as(?i64, 1_016), first.motion.deadline.tweens_ms);
    set.commit(&first.motion.painted, start.now_ms);

    // Halfway (140 ms, eased 500): 6.5 cells, `╸` the half cell.
    var half = try testFocused(alloc, &snapshot, &tracker, &set, .{ .now_ms = 1_140 });
    defer half.deinit(alloc);
    try expectRowContains(alloc, &half, 0, "  ━━━━━━╸━░░░░░░ 2/3");

    var done = try testFocused(alloc, &snapshot, &tracker, &set, .{ .now_ms = 1_280 });
    defer done.deinit(alloc);
    try expectRowContains(alloc, &done, 0, "  ━━━━━━━━━━░░░░ 2/3");
    try std.testing.expect(!done.motion.painted.contains(barKey(Fraction.of(&snapshot))));

    // Subtle and off show the final length immediately.
    for ([_]motion.spec.Level{ .subtle, .off }) |level| {
        var still = try planSnapshot(alloc);
        defer still.deinit(alloc);
        var still_tracker: Tracker = .{};
        var still_set: motion.effects.ActiveSet = .{};
        _ = testObserve(&still_tracker, &still_set, &still, .{ .level = level });
        still.generation = 2;
        still.done = 2;
        try std.testing.expectEqual(@as(u8, 0), testObserve(&still_tracker, &still_set, &still, .{ .now_ms = 1_000, .level = level }).len);
        var rows = try testFocused(alloc, &still, &still_tracker, &still_set, .{ .now_ms = 1_000, .level = level });
        defer rows.deinit(alloc);
        try expectRowContains(alloc, &rows, 0, if (level == .subtle) "  ━━━━━━━━━━░░░░ 2/3" else "  ━━━━━━━━━░░░░░ 2/3");
        try std.testing.expectEqual(@as(?i64, null), rows.motion.deadline.tweens_ms);
    }
}

/// Planned turn: goal root, three intents, delegations under the intents
/// that started them. Caller owns the result and deinits it with `alloc`.
fn planSnapshot(alloc: Allocator) !Snapshot {
    var snapshot: Snapshot = .empty;
    errdefer snapshot.deinit(alloc);
    snapshot.generation = 1;
    snapshot.turn_id = 7;
    snapshot.plan_status = .ready;
    snapshot.done = 1;
    snapshot.known = 3;
    try testSetNode(alloc, &snapshot, .turn, .active, null, "Fix token refresh race", "", 0);
    try testSetNode(alloc, &snapshot, .intent, .done, 0, "Locate the refresh path", "", 0); // 1
    testKey(&snapshot, "locate");
    try testSetNode(alloc, &snapshot, .subagent, .done, 1, "scout", "Map refresh callers", 0); // 2
    testKey(&snapshot, "c1");
    try testSetNode(alloc, &snapshot, .intent, .active, 0, "Patch the lock ordering", "", 0); // 3
    testKey(&snapshot, "patch");
    try testDepend(alloc, &snapshot, &.{1}, 1, .active);
    try testSetNode(alloc, &snapshot, .subagent, .active, 3, "reviewer", "Review lock order", 0); // 4
    testKey(&snapshot, "c2");
    try testSetNode(alloc, &snapshot, .intent, .queued, 0, "Run the test suite", "", 0); // 5
    testKey(&snapshot, "test");
    try testDepend(alloc, &snapshot, &.{3}, 2, .waiting);
    return snapshot;
}

fn expectRowContains(alloc: Allocator, rows: *const PanelRows, row: usize, needle: []const u8) !void {
    const plain = try testPlain(alloc, rows.lines.items[row]);
    defer mem_utils.free(alloc, plain);
    if (std.mem.find(u8, plain, needle) == null) {
        std.debug.print("row {d}: '{s}' lacks '{s}'\n", .{ row, plain, needle });
        return error.TestExpectedContains;
    }
}

test "progress panel focus renders intents with goal root and folds delegations of done intents" {
    const alloc = std.testing.allocator;
    var snapshot = try planSnapshot(alloc);
    defer snapshot.deinit(alloc);
    const focus: View = .{ .focus = .{ .cursor = 3 } };
    var rows = try compose(alloc, &snapshot, .{ .width = 70, .max_rows = 8, .now_ms = 5_000, .sample = .{ .level = .off }, .view = focus });
    defer rows.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 6), rows.lines.items.len);
    try expectRowPrefix(alloc, &rows, 0, "◆ Fix token refresh race 0:05  ");
    try expectRowContains(alloc, &rows, 0, " 1/3");
    // The finished intent folds its delegation into a dim suffix.
    try expectRowPrefix(alloc, &rows, 1, "├─ ✓ Locate the refresh path … 1 agent");
    try expectRowPrefix(alloc, &rows, 2, "├─ ● Patch the lock ordering");
    try expectRowPrefix(alloc, &rows, 3, "│  └─ ● reviewer Review lock order");
    try expectRowPrefix(alloc, &rows, 4, "└❯ ○ Run the test suite");
    // The active intent is bold.
    try std.testing.expect(std.mem.find(u8, rows.lines.items[2], paper.bold_style ++ "Patch") != null);
    try std.testing.expectEqual(@as(u16, 6), rowCount(&snapshot, 8, 80, focus));

    // Expanding the done intent by key reveals its delegation; collapsing
    // the active one hides its delegation.
    const toggled = [_][]const u8{ "locate", "patch" };
    var flipped = try compose(alloc, &snapshot, .{ .width = 70, .max_rows = 8, .now_ms = 5_000, .sample = .{ .level = .off }, .view = .{ .focus = .{ .cursor = 3 }, .toggled = &toggled } });
    defer flipped.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 6), flipped.lines.items.len);
    try expectRowPrefix(alloc, &flipped, 1, "├─ ✓ Locate the refresh path");
    try expectRowPrefix(alloc, &flipped, 2, "│  └─ ✓ scout Map refresh callers");
    try expectRowPrefix(alloc, &flipped, 3, "├─ ● Patch the lock ordering … 1 agent");
    try expectRowPrefix(alloc, &flipped, 4, "└❯ ○ Run the test suite");
    try std.testing.expectEqual(@as(u16, 4), focusRowTotal(&snapshot, &toggled));
    // Only intents with delegations fold; delegations and bare intents do not.
    try std.testing.expect(foldable(&snapshot, 1));
    try std.testing.expect(!foldable(&snapshot, 2));
    try std.testing.expect(!foldable(&snapshot, 5));
}

/// Graph plan with a parallel layer: read, then env and trainer side by
/// side, then evaluate after both. Caller owns the result.
pub fn testGraphSnapshot(alloc: Allocator) !Snapshot {
    var snapshot: Snapshot = .empty;
    errdefer snapshot.deinit(alloc);
    snapshot.generation = 1;
    snapshot.turn_id = 3;
    snapshot.plan_status = .ready;
    snapshot.done = 1;
    snapshot.known = 4;
    try testSetNode(alloc, &snapshot, .turn, .active, null, "Train the model", "", 0);
    try testSetNode(alloc, &snapshot, .intent, .done, 0, "Read code", "", 0); // 1
    testKey(&snapshot, "read");
    try testSetNode(alloc, &snapshot, .intent, .active, 0, "Update env", "", 0); // 2
    testKey(&snapshot, "env");
    try testDepend(alloc, &snapshot, &.{1}, 1, .active);
    try testSetNode(alloc, &snapshot, .intent, .queued, 0, "Write trainer", "", 0); // 3
    testKey(&snapshot, "trainer");
    try testDepend(alloc, &snapshot, &.{1}, 1, .ready);
    try testSetNode(alloc, &snapshot, .intent, .queued, 0, "Evaluate", "", 0); // 4
    testKey(&snapshot, "eval");
    try testDepend(alloc, &snapshot, &.{ 2, 3 }, 2, .waiting);
    return snapshot;
}

/// The single chain row: a one-row budget leaves no room for the compact
/// graph, so graph plans fall back to it.
fn expectChain(alloc: Allocator, snapshot: *const Snapshot, width: u16, expected: []const u8) !void {
    var rows = try compose(alloc, snapshot, .{ .width = width, .max_rows = 1, .now_ms = 0, .sample = .{ .level = .off } });
    defer rows.deinit(alloc);
    const chain = try testPlain(alloc, rows.lines.items[0]);
    defer alloc.free(chain);
    try std.testing.expectEqualStrings(expected, chain);
    try std.testing.expect(display_width.visibleWidth(chain) <= width);
}

test "progress panel chain joins parallel steps of a layer and folds layers to fit" {
    const alloc = std.testing.allocator;
    var snapshot = try testGraphSnapshot(alloc);
    defer snapshot.deinit(alloc);
    try expectChain(alloc, &snapshot, 100, "  ✓ Read code → ● Update env ∥ ○ Write trainer → ○ Evaluate");
    try expectChain(alloc, &snapshot, 59, "  ✓ Read code → ● Update env ∥ ○ Write trainer → ○ Evaluate");
    // Finished leading layers fold first.
    try expectChain(alloc, &snapshot, 58, "  … → ● Update env ∥ ○ Write trainer → ○ Evaluate");
    try expectChain(alloc, &snapshot, 49, "  … → ● Update env ∥ ○ Write trainer → ○ Evaluate");
    // Then far future layers, counted by step.
    try expectChain(alloc, &snapshot, 48, "  … → ● Update env ∥ ○ Write trainer → … +1");
    try expectChain(alloc, &snapshot, 43, "  … → ● Update env ∥ ○ Write trainer → … +1");
    // The current layer alone clips as one sequence.
    try expectChain(alloc, &snapshot, 42, "  ● Update env ∥ ○ Write trainer");
    try expectChain(alloc, &snapshot, 30, "  ● Update env ∥ ○ Write trai…");
    for ([_]u16{ 1, 5, 9, 17 }) |width| {
        var rows = try compose(alloc, &snapshot, .{ .width = width, .max_rows = 1, .now_ms = 0 });
        defer rows.deinit(alloc);
        const plain = try testPlain(alloc, rows.lines.items[0]);
        defer alloc.free(plain);
        try std.testing.expect(display_width.visibleWidth(plain) <= width);
    }
    try std.testing.expectEqual(@as(u16, 1), rowCount(&snapshot, 1, 80, .{}));
}

test "progress panel draws a forked plan as a small graph when it fits" {
    const alloc = std.testing.allocator;
    var snapshot = try testGraphSnapshot(alloc);
    defer snapshot.deinit(alloc);
    var rows = try compose(alloc, &snapshot, .{ .width = 80, .max_rows = 8, .now_ms = 0, .sample = .{ .level = .off } });
    defer rows.deinit(alloc);
    const expected = [_][]const u8{
        "  ✓ Read code ─┬─ ● Update env ────┬─ ○ Evaluate",
        "               │                   │",
        "               ╰─ ○ Write trainer ─╯",
    };
    try std.testing.expectEqual(expected.len, rows.lines.items.len);
    for (expected, rows.lines.items) |want, line| {
        const plain = try testPlain(alloc, line);
        defer alloc.free(plain);
        try std.testing.expectEqualStrings(want, plain);
    }
    // The reserved rows match what is drawn.
    try std.testing.expectEqual(@as(u16, 3), rowCount(&snapshot, 8, 80, .{}));
    // Too narrow or too short for the graph: the chain row instead.
    try std.testing.expectEqual(@as(u16, 1), rowCount(&snapshot, 8, 40, .{}));
    try std.testing.expectEqual(@as(u16, 1), rowCount(&snapshot, 2, 80, .{}));
}

test "progress panel marks steps behind a failed dependency as blocked" {
    const alloc = std.testing.allocator;
    var snapshot = try testGraphSnapshot(alloc);
    defer snapshot.deinit(alloc);
    snapshot.nodes.items[2].state = .failed;
    snapshot.nodes.items[2].readiness = .failed;
    snapshot.nodes.items[3].state = .done;
    snapshot.nodes.items[3].readiness = .done;
    snapshot.nodes.items[4].readiness = .blocked;
    try testSetNode(alloc, &snapshot, .intent, .queued, 0, "Ship", "", 0); // 5
    testKey(&snapshot, "ship");
    try testDepend(alloc, &snapshot, &.{4}, 3, .blocked);
    try expectChain(alloc, &snapshot, 100, "  ✓ Read code → ✗ Update env ∥ ✓ Write trainer → ⊘ Evaluate → ⊘ Ship");

    var rows = try compose(alloc, &snapshot, .{ .width = 80, .max_rows = 10, .now_ms = 0, .sample = .{ .level = .off }, .view = .{ .focus = .{} } });
    defer rows.deinit(alloc);
    try expectRowPrefix(alloc, &rows, 4, " •─╯ ⊘ Evaluate  blocked by: Update env");
    try expectRowPrefix(alloc, &rows, 5, " •   ⊘ Ship  blocked by: Update env");
}

test "progress panel focus tree draws each step's dependency lanes" {
    const alloc = std.testing.allocator;
    var snapshot = try testGraphSnapshot(alloc);
    defer snapshot.deinit(alloc);
    var rows = try compose(alloc, &snapshot, .{ .width = 80, .max_rows = 10, .now_ms = 0, .sample = .{ .level = .off }, .view = .{ .focus = .{} } });
    defer rows.deinit(alloc);
    // Dependency lanes in plan order: Read code forks to two steps that
    // merge into Evaluate. The default cursor's caret takes the first
    // row's leading cell; the others keep it blank.
    const expected = [_][]const u8{
        "❯•   ✓ Read code",
        " ├─• ● Update env",
        " • │ ○ Write trainer",
        " •─╯ ○ Evaluate",
    };
    for (expected, 1..) |line, row| {
        const plain = try testPlain(alloc, rows.lines.items[row]);
        defer alloc.free(plain);
        try std.testing.expectEqualStrings(line, std.mem.trimEnd(u8, plain, " "));
    }
    // Narrow rows clip the note, never overflow.
    var narrow = try compose(alloc, &snapshot, .{ .width = 24, .max_rows = 10, .now_ms = 0, .sample = .{ .level = .off }, .view = .{ .focus = .{} } });
    defer narrow.deinit(alloc);
    for (narrow.lines.items) |line| {
        const plain = try testPlain(alloc, line);
        defer alloc.free(plain);
        try std.testing.expect(display_width.visibleWidth(plain) <= 24);
    }
}

test "progress panel focus scrolls a window with position indicator and an accent caret cursor" {
    const alloc = std.testing.allocator;
    var snapshot: Snapshot = .empty;
    defer snapshot.deinit(alloc);
    snapshot.generation = 1;
    snapshot.plan_status = .ready;
    snapshot.done = 12;
    snapshot.known = 12;
    try testSetNode(alloc, &snapshot, .turn, .active, null, "Turn", "", 0);
    var key_buf: [8]u8 = undefined;
    for (0..12) |i| {
        try testSetNode(alloc, &snapshot, .intent, .done, 0, std.fmt.bufPrint(&key_buf, "step {d}", .{i}) catch unreachable, "", 0);
        testKey(&snapshot, std.fmt.bufPrint(&key_buf, "k{d}", .{i}) catch unreachable);
    }
    try std.testing.expectEqual(@as(u16, 12), focusRowTotal(&snapshot, &.{}));

    // Cursor on the last row scrolls the window to the bottom.
    var rows = try compose(alloc, &snapshot, .{
        .width = 60,
        .max_rows = 6,
        .now_ms = 0,
        .sample = .{ .level = .off },
        .view = .{ .focus = .{ .cursor = 11, .scroll = 0 } },
    });
    defer rows.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 6), rows.lines.items.len);
    try expectRowContains(alloc, &rows, 1, "step 8");
    try expectRowPrefix(alloc, &rows, 4, "└❯ ✓ step 11");
    try expectRowContains(alloc, &rows, 5, "rows 9-12 of 12");
    // Rails stay true while scrolled: rows above the window still link below.
    try expectRowPrefix(alloc, &rows, 1, "├─ ✓ step 8");
    // The caret alone marks the cursor: accent role, no background bar.
    try std.testing.expect(std.mem.find(u8, rows.lines.items[4], shared_theme.roleStyle(.accent)) != null);
    try std.testing.expect(std.mem.find(u8, rows.lines.items[3], "❯") == null);
    for (rows.lines.items) |line| try std.testing.expect(std.mem.find(u8, line, "\x1b[48;") == null);
    const cursor_plain = try testPlain(alloc, rows.lines.items[4]);
    defer alloc.free(cursor_plain);
    try std.testing.expect(display_width.visibleWidth(cursor_plain) <= 60);
    try std.testing.expectEqual(@as(u16, 6), rowCount(&snapshot, 6, 80, .{ .focus = .{ .cursor = 11 } }));

    // Without color the cursor row carries a text marker instead.
    var plain = try compose(alloc, &snapshot, .{ .width = 60, .max_rows = 6, .now_ms = 0, .sample = .{ .level = .off, .color = .none }, .view = .{ .focus = .{ .cursor = 11 } } });
    defer plain.deinit(alloc);
    try expectRowPrefix(alloc, &plain, 4, "└❯ ✓ step 11");
    try expectRowPrefix(alloc, &plain, 3, "├─ ✓ step 10");

    // A kept scroll offset holds while the cursor stays inside the window.
    var top = try compose(alloc, &snapshot, .{ .width = 60, .max_rows = 6, .now_ms = 0, .sample = .{ .level = .off }, .view = .{ .focus = .{ .cursor = 2, .scroll = 1 } } });
    defer top.deinit(alloc);
    try expectRowContains(alloc, &top, 1, "step 1");
    try expectRowContains(alloc, &top, 5, "rows 2-5 of 12");

    try std.testing.expectEqual(@as(u16, 8), followCursor(0, 11, 4, 12));
    try std.testing.expectEqual(@as(u16, 3), followCursor(5, 3, 4, 12));
    try std.testing.expectEqual(@as(u16, 8), followCursor(20, 11, 4, 12));
    try std.testing.expectEqual(@as(?usize, 12), focusRowNode(&snapshot, &.{}, 11));
    try std.testing.expectEqual(@as(?u16, 3), focusRowOfKey(&snapshot, &.{}, "k3"));
}
