const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_source_bytes: usize = 64 * 1024;
pub const max_nodes: usize = 200;
pub const max_edges: usize = 1000;

pub const ParseError = Allocator.Error || error{
    UnsupportedSyntax,
    InvalidSyntax,
    SourceTooLarge,
    TooManyNodes,
    TooManyEdges,
};

pub const Kind = enum { flowchart, state, sequence };
pub const Direction = enum { td, tb, lr, rl, bt };
pub const Shape = enum { box, rounded, diamond, circle, cylinder, stadium, subroutine, plain, start, end };
pub const EdgeStyle = enum { solid, dotted, thick };
pub const Node = struct { id: []const u8, label: []const u8, shape: Shape };
pub const Edge = struct {
    from: u32,
    to: u32,
    label: []const u8 = "",
    style: EdgeStyle = .solid,
    directed: bool = true,
};

/// Owns only the collections. Every id and label borrows the source passed to
/// parse, which must outlive the diagram. Free with the same allocator as parse.
pub const Diagram = struct {
    kind: Kind,
    direction: Direction = .td,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,

    pub fn deinit(self: *Diagram, alloc: Allocator) void {
        self.nodes.deinit(alloc);
        self.edges.deinit(alloc);
    }
};

/// Parses only the supported terminal-renderable subset. Unsupported directives,
/// shapes and trailing tokens fail the entire diagram rather than losing data.
pub fn parse(alloc: Allocator, source: []const u8) ParseError!Diagram {
    if (source.len > max_source_bytes) return error.SourceTooLarge;
    if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidSyntax;
    for (source, 0..) |byte, index| {
        if ((byte < 0x20 and byte != '\t' and byte != '\r' and byte != '\n') or byte == 0x7f) return error.UnsupportedSyntax;
        if (byte == 0xc2 and index + 1 < source.len and source[index + 1] >= 0x80 and source[index + 1] <= 0x9f) return error.UnsupportedSyntax;
    }
    var statements = Statements{ .source = source };
    const header = try statements.next() orelse return error.InvalidSyntax;
    var cursor = Cursor{ .text = header };
    const keyword = cursor.word();
    const kind: Kind = if (std.mem.eql(u8, keyword, "flowchart") or std.mem.eql(u8, keyword, "graph"))
        .flowchart
    else if (std.mem.eql(u8, keyword, "stateDiagram") or std.mem.eql(u8, keyword, "stateDiagram-v2"))
        .state
    else if (std.mem.eql(u8, keyword, "sequenceDiagram"))
        .sequence
    else
        return error.UnsupportedSyntax;
    statements.flow = kind == .flowchart;
    var builder = Builder{ .alloc = alloc, .diagram = .{ .kind = kind } };
    errdefer builder.diagram.deinit(alloc);
    if (kind == .flowchart) {
        builder.diagram.direction = try parse_direction(cursor.word());
        if (!cursor.done()) try builder.flowchart(cursor.remaining());
    } else if (!cursor.done()) return error.UnsupportedSyntax;
    while (try statements.next()) |statement| {
        switch (kind) {
            .flowchart => try builder.flowchart(statement),
            .state => try builder.state(statement),
            .sequence => try builder.sequence(statement),
        }
    }
    if (builder.subgraph_depth != 0 or builder.diagram.nodes.items.len == 0) return error.InvalidSyntax;
    return builder.diagram;
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

fn parse_direction(text: []const u8) ParseError!Direction {
    const names = [_][]const u8{ "TD", "TB", "LR", "RL", "BT" };
    const values = [_]Direction{ .td, .tb, .lr, .rl, .bt };
    for (names, values) |name, value| if (std.mem.eql(u8, text, name)) return value;
    return error.InvalidSyntax;
}

fn label_text(text: []const u8) ParseError![]const u8 {
    var label = trim(text);
    if (label.len > 0 and label[0] == '"') {
        if (label.len < 2 or label[label.len - 1] != '"') return error.InvalidSyntax;
        label = label[1 .. label.len - 1];
    }
    for (label) |byte| if (byte < 0x20) return error.UnsupportedSyntax;
    // Quotes inside a label require escape/markdown interpretation that this
    // borrowed-text subset deliberately does not perform.
    if (std.mem.findScalar(u8, label, '"') != null) return error.UnsupportedSyntax;
    if (label.len >= 2 and label[0] == '`' and label[label.len - 1] == '`') return error.UnsupportedSyntax;
    return label;
}

const Cursor = struct {
    text: []const u8,
    pos: usize = 0,

    fn space(self: *Cursor) void {
        while (self.pos < self.text.len and std.ascii.isWhitespace(self.text[self.pos])) self.pos += 1;
    }

    fn done(self: *Cursor) bool {
        self.space();
        return self.pos == self.text.len;
    }

    fn remaining(self: *Cursor) []const u8 {
        self.space();
        return self.text[self.pos..];
    }

    fn word(self: *Cursor) []const u8 {
        self.space();
        const start = self.pos;
        while (self.pos < self.text.len and !std.ascii.isWhitespace(self.text[self.pos])) self.pos += 1;
        return self.text[start..self.pos];
    }

    fn identifier(self: *Cursor) ParseError![]const u8 {
        self.space();
        const start = self.pos;
        if (start == self.text.len) return error.InvalidSyntax;
        const first = self.text[start];
        if (!std.ascii.isAlphanumeric(first) and first != '_' and first < 0x80) return error.UnsupportedSyntax;
        while (self.pos < self.text.len) {
            const byte = self.text[self.pos];
            if (byte == '-' and self.pos + 1 < self.text.len and std.mem.findScalar(u8, "-.>)", self.text[self.pos + 1]) != null) break;
            if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '.' and byte != '-' and byte < 0x80) break;
            self.pos += 1;
        }
        return self.text[start..self.pos];
    }

    fn take(self: *Cursor, token: []const u8) bool {
        self.space();
        if (!std.mem.startsWith(u8, self.text[self.pos..], token)) return false;
        self.pos += token.len;
        return true;
    }
};

// Splitting retains source slices. Delimiters/comments inside node labels or
// quoted/pipe labels are text, not statement boundaries. No recursion or copy.
const Statements = struct {
    source: []const u8,
    pos: usize = 0,
    flow: bool = true,

    fn next(self: *Statements) ParseError!?[]const u8 {
        while (self.pos < self.source.len) {
            const start = self.pos;
            var depths = [_]usize{ 0, 0, 0 };
            var quoted = false;
            var pipe = false;
            var line_label = false;
            while (self.pos < self.source.len) {
                const byte = self.source[self.pos];
                if (byte == '"') {
                    quoted = !quoted;
                } else if (!quoted) {
                    const outer = depths[0] == 0 and depths[1] == 0 and depths[2] == 0;
                    if (!self.flow and byte == ':') line_label = true;
                    if (self.flow and outer and byte == '|') {
                        pipe = !pipe;
                    } else if (!pipe) {
                        if (outer and !line_label and byte == '%' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '%') {
                            if (self.pos + 2 < self.source.len and self.source[self.pos + 2] == '{') return error.UnsupportedSyntax;
                            const end = self.pos;
                            while (self.pos < self.source.len and self.source[self.pos] != '\n' and self.source[self.pos] != '\r') self.pos += 1;
                            const statement = trim(self.source[start..end]);
                            if (statement.len > 0) return statement;
                            break;
                        }
                        if (outer and (byte == '\n' or byte == '\r' or (byte == ';' and !line_label))) {
                            const end = self.pos;
                            self.pos += 1;
                            const statement = trim(self.source[start..end]);
                            if (statement.len > 0) return statement;
                            break;
                        }
                        if (self.flow) switch (byte) {
                            '[' => depths[0] += 1,
                            '(' => depths[1] += 1,
                            '{' => depths[2] += 1,
                            ']' => depths[0] -|= 1,
                            ')' => depths[1] -|= 1,
                            '}' => depths[2] -|= 1,
                            else => {},
                        };
                    }
                }
                self.pos += 1;
            } else {
                if (quoted or pipe or depths[0] != 0 or depths[1] != 0 or depths[2] != 0) return error.InvalidSyntax;
                const statement = trim(self.source[start..]);
                if (statement.len > 0) return statement;
            }
        }
        return null;
    }
};

fn reserved(id: []const u8, kind: Kind) bool {
    const names: []const []const u8 = switch (kind) {
        .flowchart => &.{ "flowchart", "graph", "subgraph", "end", "direction", "style", "class", "classDef", "linkStyle", "click", "accTitle", "accDescr" },
        .state => &.{ "state", "note", "end", "direction", "style", "class", "classDef", "hide", "accTitle", "accDescr" },
        .sequence => &.{ "participant", "actor", "note", "Note", "activate", "deactivate", "autonumber", "loop", "alt", "else", "opt", "par", "and", "end", "rect", "critical", "option", "break", "box", "create", "destroy", "accTitle", "accDescr" },
    };
    for (names) |name| if (std.mem.eql(u8, id, name)) return true;
    return false;
}

const ShapeLabel = struct { shape: Shape, label: []const u8 };

fn shape_label(cursor: *Cursor) ParseError!?ShapeLabel {
    cursor.space();
    if (cursor.pos == cursor.text.len) return null;
    const rest = cursor.text[cursor.pos..];
    const shape: Shape = if (std.mem.startsWith(u8, rest, "[("))
        .cylinder
    else if (std.mem.startsWith(u8, rest, "[["))
        .subroutine
    else if (std.mem.startsWith(u8, rest, "(["))
        .stadium
    else if (std.mem.startsWith(u8, rest, "(("))
        .circle
    else switch (rest[0]) {
        '[' => .box,
        '(' => .rounded,
        '{' => .diamond,
        else => return null,
    };
    const closing: []const u8 = switch (shape) {
        .box => "]",
        .rounded => ")",
        .diamond => "}",
        .circle => "))",
        .cylinder => ")]",
        .stadium => "])",
        .subroutine => "]]",
        else => unreachable,
    };
    cursor.pos += closing.len;
    const start = cursor.pos;
    var quoted = false;
    while (cursor.pos < cursor.text.len) : (cursor.pos += 1) {
        const byte = cursor.text[cursor.pos];
        if (byte == '"') quoted = !quoted;
        if (quoted) continue;
        if (std.mem.startsWith(u8, cursor.text[cursor.pos..], closing)) {
            const raw_label = trim(cursor.text[start..cursor.pos]);
            if (shape == .box and raw_label.len >= 2 and
                std.mem.findScalar(u8, "/\\", raw_label[0]) != null and
                std.mem.findScalar(u8, "/\\", raw_label[raw_label.len - 1]) != null) return error.UnsupportedSyntax;
            const label = try label_text(raw_label);
            cursor.pos += closing.len;
            return .{ .shape = shape, .label = label };
        }
        if (std.mem.findScalar(u8, "[({", byte) != null) return error.UnsupportedSyntax;
        if (std.mem.findScalar(u8, "])}", byte) != null) return error.InvalidSyntax;
    }
    return error.InvalidSyntax;
}

const Builder = struct {
    alloc: Allocator,
    diagram: Diagram,
    subgraph_depth: usize = 0,

    fn node(self: *Builder, id: []const u8, label: []const u8, shape: Shape, explicit: bool) ParseError!u32 {
        for (self.diagram.nodes.items, 0..) |*existing, index| {
            const sentinel = shape == .start or shape == .end;
            if ((sentinel and existing.shape == shape) or (!sentinel and existing.shape != .start and existing.shape != .end and std.mem.eql(u8, existing.id, id))) {
                if (explicit) {
                    existing.label = if (label.len > 0) label else id;
                    existing.shape = shape;
                }
                return @intCast(index);
            }
        }
        if (self.diagram.nodes.items.len == max_nodes) return error.TooManyNodes;
        const index: u32 = @intCast(self.diagram.nodes.items.len);
        try self.diagram.nodes.append(self.alloc, .{ .id = id, .label = if (label.len > 0) label else id, .shape = shape });
        return index;
    }

    fn edge(self: *Builder, value: Edge) ParseError!void {
        if (self.diagram.edges.items.len == max_edges) return error.TooManyEdges;
        try self.diagram.edges.append(self.alloc, value);
    }

    fn flow_node(self: *Builder, cursor: *Cursor) ParseError!u32 {
        const id = try cursor.identifier();
        if (reserved(id, .flowchart)) return error.UnsupportedSyntax;
        const labeled = try shape_label(cursor);
        return self.node(id, if (labeled) |value| value.label else id, if (labeled) |value| value.shape else .plain, labeled != null);
    }

    fn flowchart(self: *Builder, statement: []const u8) ParseError!void {
        var cursor = Cursor{ .text = statement };
        const keyword = cursor.word();
        if (std.mem.eql(u8, keyword, "subgraph")) {
            try subgraph_title(cursor.remaining());
            self.subgraph_depth += 1;
            return;
        }
        if (std.mem.eql(u8, keyword, "end")) {
            if (!cursor.done()) return error.UnsupportedSyntax;
            if (self.subgraph_depth == 0) return error.InvalidSyntax;
            self.subgraph_depth -= 1;
            return;
        }
        if (std.mem.eql(u8, keyword, "direction")) {
            if (self.subgraph_depth == 0) return error.UnsupportedSyntax;
            _ = try parse_direction(cursor.word());
            if (!cursor.done()) return error.UnsupportedSyntax;
            return;
        }
        cursor.pos = 0;
        var from = try self.flow_node(&cursor);
        while (!cursor.done()) {
            var value = try flow_edge(&cursor);
            const to = try self.flow_node(&cursor);
            value.from = from;
            value.to = to;
            try self.edge(value);
            from = to;
        }
    }

    fn state_node(self: *Builder, cursor: *Cursor, initial: bool) ParseError!u32 {
        cursor.space();
        const start = cursor.pos;
        if (cursor.take("[*]")) return self.node(cursor.text[start..cursor.pos], cursor.text[start..cursor.pos], if (initial) .start else .end, false);
        const id = try cursor.identifier();
        if (reserved(id, .state)) return error.UnsupportedSyntax;
        return self.node(id, id, .rounded, false);
    }

    fn state(self: *Builder, statement: []const u8) ParseError!void {
        var cursor = Cursor{ .text = statement };
        const from = try self.state_node(&cursor, true);
        if (cursor.done()) return;
        if (!cursor.take("-->")) return error.UnsupportedSyntax;
        const to = try self.state_node(&cursor, false);
        var label: []const u8 = "";
        if (!cursor.done()) {
            if (!cursor.take(":")) return error.UnsupportedSyntax;
            label = try label_text(cursor.remaining());
        }
        try self.edge(.{ .from = from, .to = to, .label = label });
    }

    fn sequence(self: *Builder, statement: []const u8) ParseError!void {
        var cursor = Cursor{ .text = statement };
        const keyword = cursor.word();
        if (std.mem.eql(u8, keyword, "participant") or std.mem.eql(u8, keyword, "actor")) {
            const id = try cursor.identifier();
            if (reserved(id, .sequence)) return error.UnsupportedSyntax;
            var label = id;
            if (!cursor.done()) {
                if (!std.mem.eql(u8, cursor.word(), "as")) return error.UnsupportedSyntax;
                label = try label_text(cursor.remaining());
                if (label.len == 0) return error.InvalidSyntax;
            }
            _ = try self.node(id, label, .box, true);
            return;
        }
        cursor.pos = 0;
        const from_id = try cursor.identifier();
        if (reserved(from_id, .sequence)) return error.UnsupportedSyntax;
        const from = try self.node(from_id, from_id, .box, false);
        var value = Edge{ .from = from, .to = 0 };
        if (cursor.take("-->>")) {
            value.style = .dotted;
        } else if (cursor.take("->>")) {
            // The default is a solid message with an arrowhead.
        } else if (cursor.take("-->")) {
            value.style = .dotted;
            value.directed = false;
        } else if (cursor.take("->")) {
            value.directed = false;
        } else return error.UnsupportedSyntax;
        const to_id = try cursor.identifier();
        if (reserved(to_id, .sequence)) return error.UnsupportedSyntax;
        value.to = try self.node(to_id, to_id, .box, false);
        if (!cursor.take(":")) return if (cursor.done()) error.InvalidSyntax else error.UnsupportedSyntax;
        value.label = try label_text(cursor.remaining());
        try self.edge(value);
    }
};

fn subgraph_title(text: []const u8) ParseError!void {
    if (text.len == 0) return error.InvalidSyntax;
    if (text[0] == '"') {
        _ = try label_text(text);
        return;
    }
    var cursor = Cursor{ .text = text };
    _ = try cursor.identifier();
    if (cursor.done()) return;
    if (cursor.text[cursor.pos] == '[') {
        _ = try shape_label(&cursor);
        if (!cursor.done()) return error.UnsupportedSyntax;
        return;
    }
    for (cursor.remaining()) |byte| if (std.mem.findScalar(u8, "[](){}|><=:;\"", byte) != null) return error.UnsupportedSyntax;
}

fn flow_edge(cursor: *Cursor) ParseError!Edge {
    var value = Edge{ .from = 0, .to = 0 };
    if (cursor.take("-.->")) {
        value.style = .dotted;
    } else if (cursor.take("==>")) {
        value.style = .thick;
    } else if (cursor.take("-->")) {
        // The default is a solid directed edge.
    } else if (cursor.take("---")) {
        value.directed = false;
        if (cursor.pos < cursor.text.len and (cursor.text[cursor.pos] == 'o' or cursor.text[cursor.pos] == 'x')) return error.UnsupportedSyntax;
    } else if (cursor.take("--")) {
        const start = cursor.pos;
        var quoted = false;
        while (cursor.pos < cursor.text.len) : (cursor.pos += 1) {
            if (cursor.text[cursor.pos] == '"') quoted = !quoted;
            if (!quoted and std.mem.startsWith(u8, cursor.text[cursor.pos..], "-->")) break;
        } else return error.UnsupportedSyntax;
        value.label = try label_text(cursor.text[start..cursor.pos]);
        if (value.label.len == 0) return error.InvalidSyntax;
        cursor.pos += 3;
    } else return error.UnsupportedSyntax;
    cursor.space();
    if (cursor.pos < cursor.text.len and std.mem.findScalar(u8, "><=-", cursor.text[cursor.pos]) != null) return error.UnsupportedSyntax;
    if (cursor.take("|")) {
        if (value.label.len != 0) return error.UnsupportedSyntax;
        const start = cursor.pos;
        var quoted = false;
        while (cursor.pos < cursor.text.len) : (cursor.pos += 1) {
            const byte = cursor.text[cursor.pos];
            if (byte == '"') quoted = !quoted;
            if (!quoted and byte == '|') break;
        } else return error.InvalidSyntax;
        value.label = try label_text(cursor.text[start..cursor.pos]);
        cursor.pos += 1;
    }
    return value;
}

test "mermaid flowchart and graph directions preserve declared orientation" {
    const directions = [_]Direction{ .td, .tb, .lr, .rl, .bt };
    const sources = [_][]const u8{
        "flowchart TD\nA --> B",
        "graph TB; A --> B",
        "flowchart LR; A --> B",
        "graph RL\nA --> B",
        "flowchart BT\nA --> B",
    };
    for (sources, directions) |source, direction| {
        var diagram = try parse(std.testing.allocator, source);
        defer diagram.deinit(std.testing.allocator);
        try std.testing.expectEqual(Kind.flowchart, diagram.kind);
        try std.testing.expectEqual(direction, diagram.direction);
        try std.testing.expectEqual(@as(usize, 2), diagram.nodes.items.len);
        try std.testing.expectEqual(@as(usize, 1), diagram.edges.items.len);
    }
}

test "mermaid flowchart shapes chains labels and declarations borrow their source" {
    const source = "flowchart LR; A[\"Start; %% text\"] -->|\"next\"| B(Round) --- C{Choice} -.-> D((Circle)) ==> E; E -- yes --> A; E[Final]; E --> F[(Store)] --> G([Pill]) --> H[[Sub]]";
    var diagram = try parse(std.testing.allocator, source);
    defer diagram.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 8), diagram.nodes.items.len);
    try std.testing.expectEqual(@as(usize, 8), diagram.edges.items.len);
    const shapes = [_]Shape{ .box, .rounded, .diamond, .circle, .box, .cylinder, .stadium, .subroutine };
    const labels = [_][]const u8{ "Start; %% text", "Round", "Choice", "Circle", "Final", "Store", "Pill", "Sub" };
    for (diagram.nodes.items, shapes, labels) |node, shape, label| {
        try std.testing.expectEqual(shape, node.shape);
        try std.testing.expectEqualStrings(label, node.label);
        try std.testing.expect(@intFromPtr(node.id.ptr) >= @intFromPtr(source.ptr));
        try std.testing.expect(@intFromPtr(node.id.ptr) + node.id.len <= @intFromPtr(source.ptr) + source.len);
        try std.testing.expect(@intFromPtr(node.label.ptr) >= @intFromPtr(source.ptr));
        try std.testing.expect(@intFromPtr(node.label.ptr) + node.label.len <= @intFromPtr(source.ptr) + source.len);
    }
    try std.testing.expectEqualStrings("next", diagram.edges.items[0].label);
    try std.testing.expect(!diagram.edges.items[1].directed);
    try std.testing.expectEqual(EdgeStyle.dotted, diagram.edges.items[2].style);
    try std.testing.expectEqual(EdgeStyle.thick, diagram.edges.items[3].style);
    try std.testing.expectEqualStrings("yes", diagram.edges.items[4].label);
    try std.testing.expectEqual(@as(u32, 0), diagram.edges.items[4].to);
}

test "mermaid plain nodes and empty labels use the id" {
    var diagram = try parse(std.testing.allocator, "graph TD\nplain_node\nA[] --> B[\"\"]\nplain_node --> A");
    defer diagram.deinit(std.testing.allocator);
    try std.testing.expectEqual(Shape.plain, diagram.nodes.items[0].shape);
    try std.testing.expectEqualStrings("plain_node", diagram.nodes.items[0].label);
    try std.testing.expectEqualStrings("A", diagram.nodes.items[1].label);
    try std.testing.expectEqualStrings("B", diagram.nodes.items[2].label);
}

test "mermaid flattens nested flow subgraphs and skips comments without losing labels" {
    const source =
        \\%% heading
        \\flowchart TD %% direction
        \\subgraph outer[Outer group]
        \\direction LR
        \\A[First] --> B %% inline
        \\subgraph Inner group
        \\B -->|contains; separator| C["%% is text"]
        \\end
        \\end
        \\C --> D
    ;
    var diagram = try parse(std.testing.allocator, source);
    defer diagram.deinit(std.testing.allocator);
    try std.testing.expectEqual(Direction.td, diagram.direction);
    try std.testing.expectEqual(@as(usize, 4), diagram.nodes.items.len);
    try std.testing.expectEqual(@as(usize, 3), diagram.edges.items.len);
    try std.testing.expectEqualStrings("contains; separator", diagram.edges.items[1].label);
    try std.testing.expectEqualStrings("%% is text", diagram.nodes.items[2].label);
}

test "mermaid state transitions distinguish start end and preserve transition labels" {
    const sources = [_][]const u8{
        "stateDiagram\n[*] --> Idle\nIdle --> Active : start\nActive --> Active : \"again\"\nActive --> [*] : finish",
        "stateDiagram-v2\n[*] --> Idle\nIdle --> Active : start\nActive --> Active : \"again\"\nActive --> [*] : finish",
    };
    for (sources) |source| {
        var diagram = try parse(std.testing.allocator, source);
        defer diagram.deinit(std.testing.allocator);
        try std.testing.expectEqual(Kind.state, diagram.kind);
        try std.testing.expectEqual(@as(usize, 4), diagram.nodes.items.len);
        try std.testing.expectEqual(Shape.start, diagram.nodes.items[0].shape);
        try std.testing.expectEqual(Shape.end, diagram.nodes.items[3].shape);
        try std.testing.expectEqualStrings("start", diagram.edges.items[1].label);
        try std.testing.expectEqualStrings("again", diagram.edges.items[2].label);
        try std.testing.expectEqual(diagram.edges.items[2].from, diagram.edges.items[2].to);
        try std.testing.expect(diagram.edges.items[0].from != diagram.edges.items[3].to);
    }
}

test "mermaid sequence aliases messages and implicit participants retain source order" {
    const source =
        \\sequenceDiagram
        \\participant A as "Alice Smith"
        \\actor B as Bob
        \\A->>B: Hello
        \\B-->>A: Reply
        \\A->C: Signal
        \\C-->A: Return
        \\C->>C: self
        \\participant C as Carol
    ;
    var diagram = try parse(std.testing.allocator, source);
    defer diagram.deinit(std.testing.allocator);
    try std.testing.expectEqual(Kind.sequence, diagram.kind);
    try std.testing.expectEqual(@as(usize, 3), diagram.nodes.items.len);
    try std.testing.expectEqualStrings("Alice Smith", diagram.nodes.items[0].label);
    try std.testing.expectEqualStrings("Bob", diagram.nodes.items[1].label);
    try std.testing.expectEqualStrings("Carol", diagram.nodes.items[2].label);
    const styles = [_]EdgeStyle{ .solid, .dotted, .solid, .dotted, .solid };
    const directed = [_]bool{ true, true, false, false, true };
    const labels = [_][]const u8{ "Hello", "Reply", "Signal", "Return", "self" };
    for (diagram.edges.items, styles, directed, labels) |edge, style, has_arrow, label| {
        try std.testing.expectEqual(style, edge.style);
        try std.testing.expectEqual(has_arrow, edge.directed);
        try std.testing.expectEqualStrings(label, edge.label);
    }
    try std.testing.expectEqual(@as(u32, 2), diagram.edges.items[4].from);
    try std.testing.expectEqual(@as(u32, 2), diagram.edges.items[4].to);
}

test "mermaid unsupported syntax is never silently stripped" {
    const sources = [_][]const u8{
        "pie\n\"A\" : 1",
        "%%{init: {}}%%\nflowchart TD\nA --> B",
        "flowchart TD\nA --> B\nstyle A fill:red",
        "flowchart TD\nA --> B\nclass A hot",
        "flowchart TD\nA --> B\nclassDef hot fill:red",
        "flowchart TD\nA --> B\nlinkStyle 0 stroke:red",
        "flowchart TD\nA --> B\nclick A \"https://example.com\"",
        "flowchart TD\nA:::hot --> B",
        "flowchart TD\nA --> B & C",
        "flowchart TD\nA <--> B",
        "flowchart TD\nA --> B trailing",
        "stateDiagram-v2\nstate Outer {\nA --> B\n}",
        "stateDiagram-v2\nA --> B\nnote right of A : note",
        "sequenceDiagram\nA->>B: hi\nactivate B",
        "sequenceDiagram\nA->>B: hi\nloop Again\nB->>A: hi\nend",
        "sequenceDiagram\nA-xB: unsupported",
        "sequenceDiagram\nA-)B: unsupported",
    };
    for (sources) |source| try std.testing.expectError(error.UnsupportedSyntax, parse(std.testing.allocator, source));
}

test "mermaid invalid and truncated input does not produce partial diagrams" {
    const sources = [_][]const u8{
        "",                         "%% comment",             "flowchart TD",                 "graph",                                 "flowchart sideways\nA --> B",
        "flowchart TD\nA[broken",   "flowchart TD\nA -->",    "flowchart TD\nA -->|broken B", "flowchart TD\nsubgraph Outer\nA --> B", "flowchart TD\nend\nA --> B",
        "stateDiagram-v2\n[*] -->", "sequenceDiagram\nA->>B", "sequenceDiagram\nparticipant",
    };
    for (sources) |source| try std.testing.expectError(error.InvalidSyntax, parse(std.testing.allocator, source));
}

test "mermaid bounds nodes edges and source before returning owned collections" {
    const alloc = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(alloc);
    try source.appendSlice(alloc, "flowchart TD\n");
    for (0..max_nodes) |index| {
        var buffer: [32]u8 = undefined;
        const declaration = try std.fmt.bufPrint(&buffer, "N{d}\n", .{index});
        try source.appendSlice(alloc, declaration);
    }
    var diagram = try parse(alloc, source.items);
    try std.testing.expectEqual(max_nodes, diagram.nodes.items.len);
    diagram.deinit(alloc);
    try source.appendSlice(alloc, "Overflow\n");
    try std.testing.expectError(error.TooManyNodes, parse(alloc, source.items));
    source.clearRetainingCapacity();
    try source.appendSlice(alloc, "graph TD\n");
    for (0..max_edges) |_| try source.appendSlice(alloc, "A --> B\n");
    diagram = try parse(alloc, source.items);
    try std.testing.expectEqual(max_edges, diagram.edges.items.len);
    diagram.deinit(alloc);
    try source.appendSlice(alloc, "A --> B\n");
    try std.testing.expectError(error.TooManyEdges, parse(alloc, source.items));

    var bounded: [max_source_bytes + 1]u8 = undefined;
    @memset(&bounded, ' ');
    const prefix = "graph TD\nA --> B\n%%";
    @memcpy(bounded[0..prefix.len], prefix);
    diagram = try parse(alloc, bounded[0..max_source_bytes]);
    diagram.deinit(alloc);
    try std.testing.expectError(error.SourceTooLarge, parse(alloc, &bounded));
}

test "mermaid colon labels keep punctuation and percent comment markers as text" {
    const cases = [_]struct { source: []const u8, label: []const u8 }{
        .{ .source = "stateDiagram-v2\nA --> B : choice (open; [x | value", .label = "choice (open; [x | value" },
        .{ .source = "sequenceDiagram\nparticipant A as Alice (team lead\nA->>B: choice (open; [x | value", .label = "choice (open; [x | value" },
        .{ .source = "stateDiagram-v2\nA --> B : 100%% complete\n%% real comment", .label = "100%% complete" },
        .{ .source = "sequenceDiagram\nA->>B: 100%% complete\n%% real comment", .label = "100%% complete" },
        .{ .source = "sequenceDiagram\nA->>B: literal %%{init: text}%%", .label = "literal %%{init: text}%%" },
    };
    for (cases) |case| {
        var diagram = try parse(std.testing.allocator, case.source);
        defer diagram.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.label, diagram.edges.items[0].label);
    }
}

test "mermaid parser releases every partial allocation on success and on failed grammar" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: Allocator) !void {
            var diagram = try parse(alloc, "flowchart TD\nA[Start] --> B{Choice} --> C((End)) --> D --> E --> F --> G --> H --> I --> J --> K --> L\nL --> A");
            defer diagram.deinit(alloc);
            if (parse(alloc, "flowchart TD\nA --> B --> C --> D\nstyle A fill:red")) |rejected| {
                var unexpected = rejected;
                unexpected.deinit(alloc);
                return error.TestExpectedError;
            } else |err| switch (err) {
                error.UnsupportedSyntax => {},
                else => return err,
            }
        }
    }.run, .{});
}

test "mermaid identifiers retain case hyphens unicode and first-use labels" {
    var diagram = try parse(std.testing.allocator, "graph TD\r\nStart-node --> 模块.name --> End\r\nStart-node[\"First\"]\r\nStart-node --> End");
    defer diagram.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), diagram.nodes.items.len);
    try std.testing.expectEqualStrings("First", diagram.nodes.items[0].label);
    try std.testing.expectEqualStrings("模块.name", diagram.nodes.items[1].id);
    try std.testing.expectEqualStrings("End", diagram.nodes.items[2].id);
    try std.testing.expectError(error.InvalidSyntax, parse(std.testing.allocator, "graph TD\nA[\xff]"));
}

test "mermaid labels on each supported flow edge and quoted infix arrows" {
    var diagram = try parse(std.testing.allocator, "graph LR\nA ---|one| B -.->|two| C ==>|three| D -- \"look --> here\" --> E");
    defer diagram.deinit(std.testing.allocator);
    const labels = [_][]const u8{ "one", "two", "three", "look --> here" };
    for (diagram.edges.items, labels) |edge, label| try std.testing.expectEqualStrings(label, edge.label);
}

test "mermaid rejects terminal controls and multiline labels" {
    const sources = [_][]const u8{
        "graph TD\nA[\x1b[31mred] --> B",
        "graph TD\nA[zero\x00byte] --> B",
        "graph TD\nA[delete\x7f] --> B",
        "sequenceDiagram\nA->>B: \xc2\x9b31mred",
        "graph TD\nA[first\nsecond] --> B",
        "sequenceDiagram\nA->>B: \"first\nsecond\"",
        "stateDiagram-v2\nA --> B: first\tsecond",
    };
    for (sources) |source| try std.testing.expectError(error.UnsupportedSyntax, parse(std.testing.allocator, source));
}

test "mermaid rejects unquoted parallelogram and trapezoid shape markers" {
    const sources = [_][]const u8{
        "graph TD\nA[/Input/] --> B",
        "graph TD\nA[/Input\\] --> B",
        "graph TD\nA[\\Input/] --> B",
        "graph TD\nA[\\Input\\] --> B",
    };
    for (sources) |source| try std.testing.expectError(error.UnsupportedSyntax, parse(std.testing.allocator, source));
    var diagram = try parse(std.testing.allocator, "graph TD\nA[\"/Input/\"] --> B[\"/Input\\\"] --> C[\"\\Input/\"] --> D[\"\\Input\\\"]");
    defer diagram.deinit(std.testing.allocator);
    const labels = [_][]const u8{ "/Input/", "/Input\\", "\\Input/", "\\Input\\" };
    for (diagram.nodes.items, labels) |node, label| try std.testing.expectEqualStrings(label, node.label);
}

test "mermaid rejects adjacent circle and cross edge endings without stealing node prefixes" {
    const sources = [_][]const u8{ "graph TD\nA---oB", "graph TD\nA---xB" };
    for (sources) |source| try std.testing.expectError(error.UnsupportedSyntax, parse(std.testing.allocator, source));
    var diagram = try parse(std.testing.allocator, "graph TD\nA--- oB\nA--- xB");
    defer diagram.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("oB", diagram.nodes.items[1].id);
    try std.testing.expectEqualStrings("xB", diagram.nodes.items[2].id);
    try std.testing.expect(!diagram.edges.items[0].directed);
    try std.testing.expect(!diagram.edges.items[1].directed);
}
