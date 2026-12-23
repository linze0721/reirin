const std = @import("std");

pub const NodeId = u32;
pub const Node = struct { id: NodeId, width: u16, height: u16, rank_hint: ?u16 = null };
pub const Edge = struct { from: NodeId, to: NodeId, label: []const u8 = "" };
pub const Direction = enum { left_to_right, top_to_bottom };
pub const Input = struct {
    nodes: []const Node,
    edges: []const Edge,
    direction: Direction = .left_to_right,
    node_gap: u16 = 2,
    rank_gap: u16 = 6,
    /// Center ranks and use fixed gaps: two rows vertically, four columns
    /// plus the widest crossing label horizontally. Ignores rank_gap and
    /// returns CompactLayoutUnavailable rather than merging unrelated routes.
    compact: bool = false,
};
pub const Placed = struct { id: NodeId, x: u16, y: u16, width: u16, height: u16 };
pub const Point = struct { x: u16, y: u16 };
/// Orthogonal points begin/end in cells immediately outside the source/target
/// box; neither strokes nor arrowheads replace a border cell. `label_at` is
/// the first text cell, with one reserved blank on each side (Canvas.label).
pub const Route = struct { edge_index: u32, points: []const Point, label_at: ?Point };
/// Owns nodes, routes and each route's points. Free with deinit using the allocator passed to layout.
pub const Layout = struct {
    width: u16,
    height: u16,
    nodes: []const Placed,
    routes: []const Route,

    pub fn deinit(self: Layout, alloc: std.mem.Allocator) void {
        for (self.routes) |route| alloc.free(route.points);
        alloc.free(self.routes);
        alloc.free(self.nodes);
    }
};
