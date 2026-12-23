//! Tern Surface Protocol (TSP) v1 wire transport, streaming APC / OSC 877
//! input parser, chunked encoder, credits flow control, blob cache bridge,
//! and JSONL session recorder.
const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const protocol_version: u32 = 1;
pub const default_apc_limit: usize = 65_536;
pub const max_apc_wire_bytes: usize = 262_144;
pub const default_credits: u32 = 2;
pub const max_incoming_body_bytes: usize = 16 * 1024 * 1024;
pub const max_blob_bytes: usize = 16 * 1024 * 1024;

pub const Features = packed struct {
    blobs: bool = false,
    settle: bool = false,
    adopt: bool = false,
    dock: bool = false,
    reduce_motion: bool = false,
    aside: bool = false,
    scroll: bool = false,
    styles: bool = false,
    flow: bool = false,
    font: bool = false,
};

pub const HelloReply = struct {
    version: u32 = protocol_version,
    term: []u8 = &.{},
    ver: []u8 = &.{},
    kinds: std.StringHashMapUnmanaged(void) = .empty,
    features: Features = .{},
    apc_limit: usize = default_apc_limit,
    credits: u32 = default_credits,
    cols: u16 = 80,
    cell_w: u16 = 8,
    cell_h: u16 = 16,
    dark: bool = true,
    reduce_motion: bool = false,
    hour12: bool = false,

    pub fn deinit(self: *HelloReply, alloc: Allocator) void {
        if (self.term.len > 0) alloc.free(self.term);
        if (self.ver.len > 0) alloc.free(self.ver);
        var it = self.kinds.keyIterator();
        while (it.next()) |key| alloc.free(key.*);
        self.kinds.deinit(alloc);
        self.* = .{};
    }

    pub fn hasKind(self: *const HelloReply, kind: []const u8) bool {
        if (self.kinds.count() == 0) return true;
        return self.kinds.contains(kind);
    }

    pub fn defaultAssumed(alloc: Allocator, cols: u16) !HelloReply {
        return .{
            .version = protocol_version,
            .term = try alloc.dupe(u8, "tern"),
            .ver = try alloc.dupe(u8, ""),
            .features = .{
                .blobs = true,
                .settle = true,
                .adopt = true,
                .dock = true,
                .reduce_motion = true,
                .aside = true,
                .scroll = true,
                .styles = true,
                .flow = true,
                .font = true,
            },
            .apc_limit = default_apc_limit,
            .credits = default_credits,
            .cols = if (cols > 0) cols else 80,
        };
    }

    pub fn parseFromJson(alloc: Allocator, body: []const u8) !HelloReply {
        var parsed = try std.json.parseFromSlice(Value, alloc, body, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidHelloReply;
        const obj = parsed.value.object;
        const reply_tag = jsonString(obj.get("r")) orelse return error.InvalidHelloReply;
        if (!std.mem.eql(u8, reply_tag, "hello")) return error.InvalidHelloReply;

        var out: HelloReply = .{};
        errdefer out.deinit(alloc);

        if (jsonU64(obj.get("v"))) |v| {
            out.version = std.math.cast(u32, v) orelse protocol_version;
        }
        if (jsonString(obj.get("term"))) |term| {
            out.term = try alloc.dupe(u8, term);
        }
        if (jsonString(obj.get("ver"))) |ver| {
            out.ver = try alloc.dupe(u8, ver);
        }
        if (obj.get("kinds")) |kinds_val| {
            if (kinds_val == .array) {
                for (kinds_val.array.items) |item| {
                    const name = jsonString(item) orelse continue;
                    if (!out.kinds.contains(name)) {
                        const duped = try alloc.dupe(u8, name);
                        errdefer alloc.free(duped);
                        try out.kinds.put(alloc, duped, {});
                    }
                }
            }
        }
        if (obj.get("features")) |feat_val| {
            if (feat_val == .array) {
                for (feat_val.array.items) |item| {
                    const name = jsonString(item) orelse continue;
                    if (std.mem.eql(u8, name, "blobs")) out.features.blobs = true else if (std.mem.eql(u8, name, "settle")) out.features.settle = true else if (std.mem.eql(u8, name, "adopt")) out.features.adopt = true else if (std.mem.eql(u8, name, "dock")) out.features.dock = true else if (std.mem.eql(u8, name, "reduce-motion")) out.features.reduce_motion = true else if (std.mem.eql(u8, name, "aside")) out.features.aside = true else if (std.mem.eql(u8, name, "scroll")) out.features.scroll = true else if (std.mem.eql(u8, name, "styles")) out.features.styles = true else if (std.mem.eql(u8, name, "flow")) out.features.flow = true else if (std.mem.eql(u8, name, "font")) out.features.font = true;
                }
            }
        }
        if (jsonU64(obj.get("apc"))) |apc| {
            out.apc_limit = @intCast(std.math.clamp(apc, 1024, max_apc_wire_bytes - 512));
        }
        if (jsonU64(obj.get("credits"))) |credits| {
            out.credits = @intCast(@max(1, @min(credits, 64)));
        }
        if (jsonU64(obj.get("cols"))) |cols| {
            out.cols = @intCast(std.math.clamp(cols, 1, 2000));
        }
        if (obj.get("cell")) |cell_val| {
            if (cell_val == .object) {
                if (jsonU64(cell_val.object.get("w"))) |w| out.cell_w = @intCast(std.math.clamp(w, 1, 256));
                if (jsonU64(cell_val.object.get("h"))) |h| out.cell_h = @intCast(std.math.clamp(h, 1, 256));
            }
        }
        if (jsonBool(obj.get("dark"))) |d| out.dark = d;
        if (jsonBool(obj.get("reduceMotion"))) |rm| out.reduce_motion = rm;
        if (jsonBool(obj.get("hour12"))) |h12| out.hour12 = h12;
        return out;
    }
};

pub const IncomingMessage = struct {
    verb: u8,
    body: []u8,

    pub fn deinit(self: *IncomingMessage, alloc: Allocator) void {
        alloc.free(self.body);
        self.* = undefined;
    }
};

pub const Event = union(enum) {
    ack: struct { sf: []const u8, s: u64 },
    resize: struct { sf: []const u8, cols: u16, cell_w: u16, cell_h: u16, visible: bool },
    theme: struct { dark: bool },
    motion: struct { reduce: bool },
    visible: struct { sf: []const u8, visible: bool },
    toggle: struct {
        sf: []const u8,
        id: []const u8,
        collapsed: ?bool = null,
        open: ?bool = null,
        key: ?[]const u8 = null,
        item: ?[]const u8 = null,
    },
    select: struct {
        sf: []const u8,
        id: []const u8,
        item: []const u8,
        values_json: ?[]const u8 = null,
    },
    activate: struct {
        sf: []const u8,
        id: []const u8,
        item: []const u8,
        values_json: ?[]const u8 = null,
    },
    action: struct {
        sf: []const u8,
        id: []const u8,
        act: []const u8,
        value_json: ?[]const u8 = null,
        item: ?[]const u8 = null,
        checked: ?bool = null,
        values_json: ?[]const u8 = null,
    },
    change: struct {
        sf: []const u8,
        id: []const u8,
        value_json: ?[]const u8 = null,
        checked: ?bool = null,
        name: ?[]const u8 = null,
        item: ?[]const u8 = null,
        values_json: ?[]const u8 = null,
    },
    focus: struct { sf: []const u8, id: []const u8 },
    edit: struct {
        sf: []const u8,
        id: []const u8,
        from: usize,
        to: usize,
        text: []const u8,
        cursor: usize,
        len: usize,
    },
    undo: struct { sf: []const u8, id: []const u8 },
    send: struct { sf: []const u8, id: []const u8, text: []const u8 },
    gone: struct { sf: ?[]const u8, ids: [][]const u8 },
    error_event: struct { sf: ?[]const u8, s: ?u64, op: ?usize, msg: []const u8 },
    blobs_reply: struct { have: [][]const u8 },
    hello_reply: []const u8,
    unknown,
};

pub const ParsedEvent = struct {
    arena: std.heap.ArenaAllocator,
    event: Event,

    pub fn deinit(self: *ParsedEvent) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn parseIncoming(alloc: Allocator, msg: IncomingMessage) !ParsedEvent {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();

    const parsed = std.json.parseFromSlice(Value, a, msg.body, .{}) catch {
        return .{ .arena = arena, .event = .unknown };
    };
    if (parsed.value != .object) return .{ .arena = arena, .event = .unknown };
    const obj = parsed.value.object;

    if (msg.verb == 'r') {
        const kind = jsonString(obj.get("r")) orelse return .{ .arena = arena, .event = .unknown };
        if (std.mem.eql(u8, kind, "hello")) {
            return .{ .arena = arena, .event = .{ .hello_reply = try a.dupe(u8, msg.body) } };
        }
        if (std.mem.eql(u8, kind, "blobs")) {
            const have = try extractStringArray(a, obj.get("have"));
            return .{ .arena = arena, .event = .{ .blobs_reply = .{ .have = have } } };
        }
        return .{ .arena = arena, .event = .unknown };
    }
    if (msg.verb != 'e') return .{ .arena = arena, .event = .unknown };

    const ev = jsonString(obj.get("ev")) orelse return .{ .arena = arena, .event = .unknown };
    const sf = jsonString(obj.get("sf")) orelse "";

    if (std.mem.eql(u8, ev, "ack")) {
        return .{ .arena = arena, .event = .{ .ack = .{
            .sf = sf,
            .s = jsonU64(obj.get("s")) orelse 0,
        } } };
    }
    if (std.mem.eql(u8, ev, "resize")) {
        var cell_w: u16 = 8;
        var cell_h: u16 = 16;
        if (obj.get("cell")) |c| if (c == .object) {
            if (jsonU64(c.object.get("w"))) |w| cell_w = @intCast(std.math.clamp(w, 1, 256));
            if (jsonU64(c.object.get("h"))) |h| cell_h = @intCast(std.math.clamp(h, 1, 256));
        };
        return .{ .arena = arena, .event = .{ .resize = .{
            .sf = sf,
            .cols = @intCast(std.math.clamp(jsonU64(obj.get("cols")) orelse 80, 1, 2000)),
            .cell_w = cell_w,
            .cell_h = cell_h,
            .visible = jsonBool(obj.get("visible")) orelse true,
        } } };
    }
    if (std.mem.eql(u8, ev, "theme")) {
        return .{ .arena = arena, .event = .{ .theme = .{
            .dark = jsonBool(obj.get("dark")) orelse true,
        } } };
    }
    if (std.mem.eql(u8, ev, "motion")) {
        return .{ .arena = arena, .event = .{ .motion = .{
            .reduce = jsonBool(obj.get("reduce")) orelse false,
        } } };
    }
    if (std.mem.eql(u8, ev, "visible")) {
        return .{ .arena = arena, .event = .{ .visible = .{
            .sf = sf,
            .visible = jsonBool(obj.get("visible")) orelse true,
        } } };
    }
    if (std.mem.eql(u8, ev, "toggle")) {
        return .{ .arena = arena, .event = .{ .toggle = .{
            .sf = sf,
            .id = jsonString(obj.get("id")) orelse "",
            .collapsed = jsonBool(obj.get("collapsed")),
            .open = jsonBool(obj.get("open")),
            .key = jsonString(obj.get("key")),
            .item = jsonString(obj.get("item")),
        } } };
    }
    if (std.mem.eql(u8, ev, "select")) {
        return .{ .arena = arena, .event = .{ .select = .{
            .sf = sf,
            .id = jsonString(obj.get("id")) orelse "",
            .item = try jsonScalarToString(a, obj.get("item")) orelse "",
            .values_json = try encodeOptionalValue(a, obj.get("values")),
        } } };
    }
    if (std.mem.eql(u8, ev, "activate")) {
        return .{ .arena = arena, .event = .{ .activate = .{
            .sf = sf,
            .id = jsonString(obj.get("id")) orelse "",
            .item = try jsonScalarToString(a, obj.get("item")) orelse "",
            .values_json = try encodeOptionalValue(a, obj.get("values")),
        } } };
    }
    if (std.mem.eql(u8, ev, "action")) {
        return .{ .arena = arena, .event = .{ .action = .{
            .sf = sf,
            .id = jsonString(obj.get("id")) orelse "",
            .act = jsonString(obj.get("act")) orelse "",
            .value_json = try encodeOptionalValue(a, obj.get("value")),
            .item = try jsonScalarToString(a, obj.get("item")),
            .checked = jsonBool(obj.get("checked")),
            .values_json = try encodeOptionalValue(a, obj.get("values")),
        } } };
    }
    if (std.mem.eql(u8, ev, "change")) {
        return .{ .arena = arena, .event = .{ .change = .{
            .sf = sf,
            .id = jsonString(obj.get("id")) orelse "",
            .value_json = try encodeOptionalValue(a, obj.get("value")),
            .checked = jsonBool(obj.get("checked")),
            .name = jsonString(obj.get("name")),
            .item = try jsonScalarToString(a, obj.get("item")),
            .values_json = try encodeOptionalValue(a, obj.get("values")),
        } } };
    }
    if (std.mem.eql(u8, ev, "focus")) {
        return .{ .arena = arena, .event = .{ .focus = .{
            .sf = sf,
            .id = jsonString(obj.get("id")) orelse "",
        } } };
    }
    if (std.mem.eql(u8, ev, "edit")) {
        return .{ .arena = arena, .event = .{ .edit = .{
            .sf = sf,
            .id = jsonString(obj.get("id")) orelse "",
            .from = @intCast(jsonU64(obj.get("from")) orelse 0),
            .to = @intCast(jsonU64(obj.get("to")) orelse 0),
            .text = jsonString(obj.get("text")) orelse "",
            .cursor = @intCast(jsonU64(obj.get("cursor")) orelse 0),
            .len = @intCast(jsonU64(obj.get("len")) orelse 0),
        } } };
    }
    if (std.mem.eql(u8, ev, "undo")) {
        return .{ .arena = arena, .event = .{ .undo = .{
            .sf = sf,
            .id = jsonString(obj.get("id")) orelse "",
        } } };
    }
    if (std.mem.eql(u8, ev, "send")) {
        return .{ .arena = arena, .event = .{ .send = .{
            .sf = sf,
            .id = jsonString(obj.get("id")) orelse "",
            .text = jsonString(obj.get("text")) orelse "",
        } } };
    }
    if (std.mem.eql(u8, ev, "gone")) {
        return .{ .arena = arena, .event = .{ .gone = .{
            .sf = jsonString(obj.get("sf")),
            .ids = try extractStringArray(a, obj.get("ids")),
        } } };
    }
    if (std.mem.eql(u8, ev, "error")) {
        return .{ .arena = arena, .event = .{ .error_event = .{
            .sf = jsonString(obj.get("sf")),
            .s = jsonU64(obj.get("s")),
            .op = if (jsonU64(obj.get("op"))) |o| @intCast(o) else null,
            .msg = jsonString(obj.get("msg")) orelse "",
        } } };
    }
    return .{ .arena = arena, .event = .unknown };
}

/// Fixed-capacity prefix replay buffer used when a candidate escape prefix
/// turns out not to be a TSP message.
pub const ForwardSlice = struct {
    buf: [20]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const ForwardSlice) []const u8 {
        return self.buf[0..self.len];
    }

    fn from(bytes: []const u8, extra: ?u8) ForwardSlice {
        var out: ForwardSlice = .{};
        const n = @min(bytes.len, out.buf.len);
        @memcpy(out.buf[0..n], bytes[0..n]);
        out.len = n;
        if (extra) |b| {
            if (out.len < out.buf.len) {
                out.buf[out.len] = b;
                out.len += 1;
            }
        }
        return out;
    }
};

pub const FeedResult = union(enum) {
    pending,
    forward: ForwardSlice,
    message: IncomingMessage,
};

/// Streaming byte-level parser that intercepts both standard APC TSP frames
/// (`ESC _ tsp;<verb>;<body> ESC \`) and Windows ConPTY OSC 877 TSP frames
/// (`ESC ] 877;tsp;<verb>;<body> ESC \` or BEL-terminated) without dropping
/// or altering ordinary terminal input or escape sequences.
pub const InputParser = struct {
    const State = enum {
        idle,
        prefix,
        verb,
        verb_semi,
        body,
        body_esc,
    };

    const Framing = enum { none, apc, osc877 };

    const apc_prefix = "\x1b_tsp;";
    const osc_prefix = "\x1b]877;tsp;";
    const max_retained_body_capacity: usize = 64 * 1024;

    state: State = .idle,
    framing: Framing = .none,
    prefix_buf: [16]u8 = undefined,
    prefix_len: usize = 0,
    verb: u8 = 0,
    body: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *InputParser, alloc: Allocator) void {
        self.body.deinit(alloc);
        self.* = .{};
    }

    pub fn isPending(self: *const InputParser) bool {
        return self.state != .idle;
    }

    /// Flushes a lone pending prefix (such as a bare `ESC` key) after the
    /// caller's escape timeout expires. Does not abort an already matched
    /// TSP message body.
    pub fn flushPendingOnTimeout(self: *InputParser) ?ForwardSlice {
        if (self.state != .prefix or self.prefix_len == 0) return null;
        const out = ForwardSlice.from(self.prefix_buf[0..self.prefix_len], null);
        self.state = .idle;
        self.framing = .none;
        self.prefix_len = 0;
        return out;
    }

    pub fn feed(self: *InputParser, alloc: Allocator, byte: u8) !FeedResult {
        switch (self.state) {
            .idle => {
                if (byte == 0x1b) {
                    self.prefix_buf[0] = 0x1b;
                    self.prefix_len = 1;
                    self.state = .prefix;
                    return .pending;
                }
                return .{ .forward = ForwardSlice.from(&.{byte}, null) };
            },
            .prefix => {
                if (self.prefix_len < self.prefix_buf.len) {
                    self.prefix_buf[self.prefix_len] = byte;
                    self.prefix_len += 1;
                }
                const cur = self.prefix_buf[0..self.prefix_len];
                if (std.mem.eql(u8, cur, apc_prefix)) {
                    self.framing = .apc;
                    self.state = .verb;
                    self.prefix_len = 0;
                    return .pending;
                }
                if (std.mem.eql(u8, cur, osc_prefix)) {
                    self.framing = .osc877;
                    self.state = .verb;
                    self.prefix_len = 0;
                    return .pending;
                }
                const matches_apc = cur.len < apc_prefix.len and std.mem.startsWith(u8, apc_prefix, cur);
                const matches_osc = cur.len < osc_prefix.len and std.mem.startsWith(u8, osc_prefix, cur);
                if (matches_apc or matches_osc) return .pending;

                const out = ForwardSlice.from(cur, null);
                self.state = .idle;
                self.framing = .none;
                self.prefix_len = 0;
                return .{ .forward = out };
            },
            .verb => {
                if (byte >= 'a' and byte <= 'z') {
                    self.verb = byte;
                    self.state = .verb_semi;
                    return .pending;
                }
                // Malformed TSP header: discard and return to idle.
                self.reset(alloc);
                return .pending;
            },
            .verb_semi => {
                if (byte == ';') {
                    if (self.body.capacity > max_retained_body_capacity) {
                        self.body.clearAndFree(alloc);
                    } else {
                        self.body.clearRetainingCapacity();
                    }
                    self.state = .body;
                    return .pending;
                }
                self.reset(alloc);
                return .pending;
            },
            .body => {
                if (byte == 0x1b) {
                    self.state = .body_esc;
                    return .pending;
                }
                if (byte == 0x07 and self.framing == .osc877) {
                    return try self.finishMessage(alloc);
                }
                if (self.body.items.len < max_incoming_body_bytes) {
                    try self.body.append(alloc, byte);
                }
                return .pending;
            },
            .body_esc => {
                if (byte == '\\') {
                    return try self.finishMessage(alloc);
                }
                // Stray ESC inside body: preserve both bytes and keep scanning.
                if (self.body.items.len + 2 <= max_incoming_body_bytes) {
                    try self.body.append(alloc, 0x1b);
                    try self.body.append(alloc, byte);
                }
                self.state = .body;
                return .pending;
            },
        }
    }

    fn finishMessage(self: *InputParser, alloc: Allocator) !FeedResult {
        const verb = self.verb;
        const owned = try alloc.dupe(u8, self.body.items);
        self.reset(alloc);
        return .{ .message = .{ .verb = verb, .body = owned } };
    }

    fn reset(self: *InputParser, alloc: Allocator) void {
        self.state = .idle;
        self.framing = .none;
        self.prefix_len = 0;
        self.verb = 0;
        if (self.body.capacity > max_retained_body_capacity) {
            self.body.clearAndFree(alloc);
        } else {
            self.body.clearRetainingCapacity();
        }
    }
};

fn isParamKeyChar(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_' or c == '-';
}

/// Returns true if `slice` starts with a parameter-shaped segment
/// (`key=value;...`), which TSP would strip as a message parameter if placed
/// at the beginning of a continuation chunk.
pub fn startsWithParameterShape(slice: []const u8) bool {
    if (slice.len < 4 or !isParamKeyChar(slice[0])) return false;
    var i: usize = 0;
    while (i < slice.len and isParamKeyChar(slice[i])) : (i += 1) {}
    if (i == 0 or i >= slice.len or slice[i] != '=') return false;
    i += 1;
    const val_start = i;
    while (i < slice.len) : (i += 1) {
        const c = slice[i];
        if (c == ';') return i > val_start;
        if (c <= 0x20 or c >= 0x7f) return false;
    }
    return false;
}

/// Encodes one TSP message (`ESC _ tsp;<verb>[;<params>];<body> ESC \`),
/// automatically splitting bodies larger than `apc_limit` into chunks with
/// `c=<token>;m=1` (and `c=<token>` on the final chunk) while avoiding split
/// boundaries that leave a parameter-shaped prefix.
pub fn writeChunkedApc(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    verb: u8,
    params: []const u8,
    body: []const u8,
    apc_limit: usize,
    chunk_counter: *u64,
) !void {
    const limit = @max(apc_limit, 256);
    if (body.len <= limit) {
        try out.appendSlice(alloc, "\x1b_tsp;");
        try out.append(alloc, verb);
        if (params.len > 0) {
            try out.append(alloc, ';');
            try out.appendSlice(alloc, params);
        }
        try out.append(alloc, ';');
        try out.appendSlice(alloc, body);
        try out.appendSlice(alloc, "\x1b\\");
        return;
    }

    chunk_counter.* +%= 1;
    var cid_buf: [24]u8 = undefined;
    const cid = std.fmt.bufPrint(&cid_buf, "k{x}", .{chunk_counter.*}) catch "k1";

    var offset: usize = 0;
    var first = true;
    while (offset < body.len) {
        var end = @min(offset + limit, body.len);
        if (end < body.len) {
            // Avoid splitting where the NEXT chunk starts with a parameter shape.
            var safe = end;
            while (safe > offset + 1 and startsWithParameterShape(body[safe..])) {
                safe -= 1;
            }
            // If we backed up into a key char immediately after a key char, step
            // back to a non-key char or ';' if nearby.
            if (safe < end) {
                while (safe > offset + 1 and isParamKeyChar(body[safe])) : (safe -= 1) {}
            }
            if (safe > offset) end = safe;
        }
        const more = end < body.len;
        try out.appendSlice(alloc, "\x1b_tsp;");
        try out.append(alloc, verb);
        try out.appendSlice(alloc, ";c=");
        try out.appendSlice(alloc, cid);
        if (more) try out.appendSlice(alloc, ";m=1");
        if (first and params.len > 0) {
            try out.append(alloc, ';');
            try out.appendSlice(alloc, params);
        }
        try out.append(alloc, ';');
        try out.appendSlice(alloc, body[offset..end]);
        try out.appendSlice(alloc, "\x1b\\");
        offset = end;
        first = false;
    }
}

pub fn writeQueryHello(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    app_name: []const u8,
    app_version: []const u8,
    features: []const []const u8,
) !void {
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer };
    try jw.beginObject();
    try jw.objectField("q");
    try jw.write("hello");
    try jw.objectField("v");
    try jw.beginArray();
    try jw.write(protocol_version);
    try jw.endArray();
    try jw.objectField("app");
    try jw.write(app_name);
    if (app_version.len > 0) {
        try jw.objectField("ver");
        try jw.write(app_version);
    }
    if (features.len > 0) {
        try jw.objectField("features");
        try jw.beginArray();
        for (features) |f| try jw.write(f);
        try jw.endArray();
    }
    try jw.endObject();
    var dummy: u64 = 0;
    try writeChunkedApc(alloc, out, 'q', "", w.written(), default_apc_limit, &dummy);
}

pub fn writeQueryBlobs(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    ids: []const []const u8,
    apc_limit: usize,
    chunk_counter: *u64,
) !void {
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer };
    try jw.beginObject();
    try jw.objectField("q");
    try jw.write("blobs");
    try jw.objectField("ids");
    try jw.beginArray();
    for (ids) |id| try jw.write(id);
    try jw.endArray();
    try jw.endObject();
    try writeChunkedApc(alloc, out, 'q', "", w.written(), apc_limit, chunk_counter);
}

pub const OpenOptions = struct {
    id: []const u8,
    mode: []const u8 = "inline",
    title: ?[]const u8 = null,
    role: ?[]const u8 = null,
    font: ?[]const u8 = "sans",
    adopt: bool = false,
    listen: bool = true,
    closable: bool = false,
};

pub fn writeOpen(alloc: Allocator, out: *std.ArrayList(u8), opts: OpenOptions) !void {
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer };
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(opts.id);
    try jw.objectField("mode");
    try jw.write(opts.mode);
    if (opts.title) |t| {
        try jw.objectField("title");
        try jw.write(t);
    }
    if (opts.role) |r| {
        try jw.objectField("role");
        try jw.write(r);
    }
    if (opts.font) |f| {
        try jw.objectField("font");
        try jw.write(f);
    }
    if (opts.adopt) {
        try jw.objectField("adopt");
        try jw.write(true);
    }
    if (!opts.listen) {
        try jw.objectField("listen");
        try jw.write(false);
    }
    if (opts.closable) {
        try jw.objectField("closable");
        try jw.write(true);
    }
    try jw.endObject();
    var dummy: u64 = 0;
    try writeChunkedApc(alloc, out, 'o', "", w.written(), default_apc_limit, &dummy);
}

pub fn writeClose(alloc: Allocator, out: *std.ArrayList(u8), id: []const u8, keep: bool) !void {
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer };
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(id);
    try jw.objectField("keep");
    try jw.write(keep);
    try jw.endObject();
    var dummy: u64 = 0;
    try writeChunkedApc(alloc, out, 'x', "", w.written(), default_apc_limit, &dummy);
}

pub fn writeStylesheet(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    sf: []const u8,
    name: []const u8,
    css: []const u8,
    apc_limit: usize,
    chunk_counter: *u64,
) !void {
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer };
    try jw.beginObject();
    try jw.objectField("sf");
    try jw.write(sf);
    try jw.objectField("name");
    try jw.write(name);
    try jw.objectField("css");
    try jw.write(css);
    try jw.endObject();
    try writeChunkedApc(alloc, out, 's', "", w.written(), apc_limit, chunk_counter);
}

pub fn writeBlobBase64(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    mime: []const u8,
    raw_bytes: []const u8,
    apc_limit: usize,
    chunk_counter: *u64,
) !void {
    if (raw_bytes.len > max_blob_bytes) return error.BlobTooLarge;
    const encoded_len = std.base64.standard.Encoder.calcSize(raw_bytes.len);
    const encoded = try alloc.alloc(u8, encoded_len);
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, raw_bytes);
    var param_buf: [128]u8 = undefined;
    const params = if (mime.len > 0)
        std.fmt.bufPrint(&param_buf, "mime={s}", .{mime}) catch ""
    else
        "";
    try writeChunkedApc(alloc, out, 'b', params, encoded, apc_limit, chunk_counter);
}

/// Flow control + op coalescing queue for one surface.
/// Holds up to `credits` unacknowledged frames in flight; while waiting on
/// credits, coalesces consecutive `text append` ops targeting the same node id
/// and shallow-merges consecutive `set` ops on the same node id.
pub const CreditsFlow = struct {
    pub const PendingOp = union(enum) {
        raw: []u8,
        text_append: struct { id: []u8, delta: std.ArrayList(u8) },
        set_props: struct { id: []u8, props_json: []u8 },

        fn deinit(self: *PendingOp, alloc: Allocator) void {
            switch (self.*) {
                .raw => |s| alloc.free(s),
                .text_append => |*t| {
                    alloc.free(t.id);
                    t.delta.deinit(alloc);
                },
                .set_props => |*s| {
                    alloc.free(s.id);
                    alloc.free(s.props_json);
                },
            }
        }
    };

    credits: u32 = default_credits,
    next_seq: u64 = 1,
    in_flight: std.ArrayList(u64) = .empty,
    pending: std.ArrayList(PendingOp) = .empty,

    pub fn deinit(self: *CreditsFlow, alloc: Allocator) void {
        for (self.pending.items) |*op| op.deinit(alloc);
        self.pending.deinit(alloc);
        self.in_flight.deinit(alloc);
        self.* = .{};
    }

    pub fn reset(self: *CreditsFlow, alloc: Allocator) void {
        for (self.pending.items) |*op| op.deinit(alloc);
        self.pending.clearRetainingCapacity();
        self.in_flight.clearRetainingCapacity();
        self.next_seq = 1;
    }

    pub fn canSend(self: *const CreditsFlow) bool {
        return self.in_flight.items.len < self.credits;
    }

    pub fn hasPending(self: *const CreditsFlow) bool {
        return self.pending.items.len > 0;
    }

    pub fn onAck(self: *CreditsFlow, seq: u64) void {
        var write_idx: usize = 0;
        for (self.in_flight.items) |s| {
            if (s > seq) {
                self.in_flight.items[write_idx] = s;
                write_idx += 1;
            }
        }
        self.in_flight.items.len = write_idx;
    }

    pub fn queueRawOp(self: *CreditsFlow, alloc: Allocator, op_json: []const u8) !void {
        // Detect simple `["text","<id>","append","<delta>"]` or `["set","<id>",{...}]`
        // so callers can pass uniform raw op strings and still get automatic coalescing.
        if (try self.tryCoalesceJsonOp(alloc, op_json)) return;
        const owned = try alloc.dupe(u8, op_json);
        errdefer alloc.free(owned);
        try self.pending.append(alloc, .{ .raw = owned });
    }

    pub fn queueTextAppend(self: *CreditsFlow, alloc: Allocator, id: []const u8, delta: []const u8) !void {
        if (delta.len == 0) return;
        if (self.pending.items.len > 0) {
            switch (self.pending.items[self.pending.items.len - 1]) {
                .text_append => |*last| {
                    if (std.mem.eql(u8, last.id, id)) {
                        try last.delta.appendSlice(alloc, delta);
                        return;
                    }
                },
                else => {},
            }
        }
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(alloc);
        try buf.appendSlice(alloc, delta);
        const owned_id = try alloc.dupe(u8, id);
        errdefer alloc.free(owned_id);
        try self.pending.append(alloc, .{ .text_append = .{ .id = owned_id, .delta = buf } });
    }

    pub fn queueSetProps(self: *CreditsFlow, alloc: Allocator, id: []const u8, props_json: []const u8) !void {
        if (self.pending.items.len > 0) {
            switch (self.pending.items[self.pending.items.len - 1]) {
                .set_props => |*last| {
                    if (std.mem.eql(u8, last.id, id)) {
                        const merged = try mergeJsonObjects(alloc, last.props_json, props_json);
                        alloc.free(last.props_json);
                        last.props_json = merged;
                        return;
                    }
                },
                else => {},
            }
        }
        const owned_id = try alloc.dupe(u8, id);
        errdefer alloc.free(owned_id);
        const owned_props = try alloc.dupe(u8, props_json);
        errdefer alloc.free(owned_props);
        try self.pending.append(alloc, .{ .set_props = .{ .id = owned_id, .props_json = owned_props } });
    }

    fn tryCoalesceJsonOp(self: *CreditsFlow, alloc: Allocator, op_json: []const u8) !bool {
        if (std.mem.startsWith(u8, op_json, "[\"text\",")) {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const parsed = std.json.parseFromSlice(Value, arena.allocator(), op_json, .{}) catch return false;
            if (parsed.value != .array or parsed.value.array.items.len != 4) return false;
            const items = parsed.value.array.items;
            const id = jsonString(items[1]) orelse return false;
            const mode = jsonString(items[2]) orelse return false;
            const text = jsonString(items[3]) orelse return false;
            if (!std.mem.eql(u8, mode, "append")) return false;
            try self.queueTextAppend(alloc, id, text);
            return true;
        }
        if (std.mem.startsWith(u8, op_json, "[\"set\",")) {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const parsed = std.json.parseFromSlice(Value, arena.allocator(), op_json, .{}) catch return false;
            if (parsed.value != .array or parsed.value.array.items.len != 3) return false;
            const items = parsed.value.array.items;
            const id = jsonString(items[1]) orelse return false;
            if (items[2] != .object) return false;
            const props = try encodeValueCompact(alloc, items[2]);
            defer alloc.free(props);
            try self.queueSetProps(alloc, id, props);
            return true;
        }
        return false;
    }

    pub const FramePayload = struct {
        seq: u64,
        json: []u8,
    };

    /// Builds one atomic TSP frame JSON from all queued ops if credits allow.
    pub fn takePendingFrameJson(self: *CreditsFlow, alloc: Allocator, sf: []const u8) !?FramePayload {
        if (self.pending.items.len == 0 or !self.canSend()) return null;
        const seq = self.next_seq;
        self.next_seq += 1;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);

        try out.appendSlice(alloc, "{\"sf\":");
        try appendJsonString(alloc, &out, sf);
        var seq_buf: [32]u8 = undefined;
        const seq_str = std.fmt.bufPrint(&seq_buf, ",\"s\":{d},\"ops\":[", .{seq}) catch unreachable;
        try out.appendSlice(alloc, seq_str);

        for (self.pending.items, 0..) |*op, idx| {
            if (idx > 0) try out.append(alloc, ',');
            switch (op.*) {
                .raw => |raw| try out.appendSlice(alloc, raw),
                .text_append => |t| {
                    try out.appendSlice(alloc, "[\"text\",");
                    try appendJsonString(alloc, &out, t.id);
                    try out.appendSlice(alloc, ",\"append\",");
                    try appendJsonString(alloc, &out, t.delta.items);
                    try out.append(alloc, ']');
                },
                .set_props => |s| {
                    try out.appendSlice(alloc, "[\"set\",");
                    try appendJsonString(alloc, &out, s.id);
                    try out.append(alloc, ',');
                    try out.appendSlice(alloc, s.props_json);
                    try out.append(alloc, ']');
                },
            }
        }
        try out.appendSlice(alloc, "]}");

        try self.in_flight.append(alloc, seq);
        for (self.pending.items) |*op| op.deinit(alloc);
        self.pending.clearRetainingCapacity();

        return .{ .seq = seq, .json = try out.toOwnedSlice(alloc) };
    }
};

fn mergeJsonObjects(alloc: Allocator, older_json: []const u8, newer_json: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const p1 = std.json.parseFromSlice(Value, a, older_json, .{}) catch return alloc.dupe(u8, newer_json);
    const p2 = std.json.parseFromSlice(Value, a, newer_json, .{}) catch return alloc.dupe(u8, newer_json);
    if (p1.value != .object or p2.value != .object) return alloc.dupe(u8, newer_json);

    var merged: std.json.ObjectMap = .empty;
    var it1 = p1.value.object.iterator();
    while (it1.next()) |entry| {
        try merged.put(a, entry.key_ptr.*, entry.value_ptr.*);
    }
    var it2 = p2.value.object.iterator();
    while (it2.next()) |entry| {
        try merged.put(a, entry.key_ptr.*, entry.value_ptr.*);
    }
    return encodeValueCompact(alloc, .{ .object = merged });
}

/// Content-addressed blob registry using lowercase hex SHA-256 ids.
/// Prefers zero-copy atomic writes into `TERN_BLOB_DIR` when available on the
/// local host, falling back cleanly to chunked `tsp;b` base64 over the PTY.
pub const BlobStore = struct {
    const PendingWireBlob = struct {
        id: [64]u8,
        mime: []u8,
        bytes: []u8,
    };

    known: std.StringHashMapUnmanaged(void) = .empty,
    pending_wire: std.ArrayList(PendingWireBlob) = .empty,
    pending_queries: std.ArrayList([64]u8) = .empty,
    /// Blobs staged into TERN_BLOB_DIR awaiting `blobs` query confirmation;
    /// if missing from `have`, we fall back to wire `tsp;b`.
    staged: std.StringHashMapUnmanaged(PendingWireBlob) = .empty,
    tmp_seq: u64 = 0,

    pub fn deinit(self: *BlobStore, alloc: Allocator) void {
        var it = self.known.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        self.known.deinit(alloc);

        for (self.pending_wire.items) |item| {
            alloc.free(item.mime);
            alloc.free(item.bytes);
        }
        self.pending_wire.deinit(alloc);
        self.pending_queries.deinit(alloc);

        var sit = self.staged.iterator();
        while (sit.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            alloc.free(entry.value_ptr.mime);
            alloc.free(entry.value_ptr.bytes);
        }
        self.staged.deinit(alloc);
        self.* = .{};
    }

    pub fn sha256Hex(bytes: []const u8) [64]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return std.fmt.bytesToHex(digest, .lower);
    }

    pub fn registerBlob(
        self: *BlobStore,
        alloc: Allocator,
        mime: []const u8,
        bytes: []const u8,
        blob_dir: ?[]const u8,
    ) ![64]u8 {
        if (bytes.len > max_blob_bytes) return error.BlobTooLarge;
        const id = sha256Hex(bytes);
        if (self.known.contains(&id)) return id;

        const key_dup = try alloc.dupe(u8, &id);
        errdefer alloc.free(key_dup);
        try self.known.put(alloc, key_dup, {});

        if (blob_dir) |dir_path| {
            if (dir_path.len > 0 and self.tryWriteToBlobDir(alloc, dir_path, &id, bytes)) {
                try self.pending_queries.append(alloc, id);
                // Keep a fallback copy until `blobs` reply confirms `have`.
                const stage_key = try alloc.dupe(u8, &id);
                errdefer alloc.free(stage_key);
                const mime_dup = try alloc.dupe(u8, mime);
                errdefer alloc.free(mime_dup);
                const bytes_dup = try alloc.dupe(u8, bytes);
                errdefer alloc.free(bytes_dup);
                try self.staged.put(alloc, stage_key, .{
                    .id = id,
                    .mime = mime_dup,
                    .bytes = bytes_dup,
                });
                return id;
            }
        }

        const mime_dup = try alloc.dupe(u8, mime);
        errdefer alloc.free(mime_dup);
        const bytes_dup = try alloc.dupe(u8, bytes);
        errdefer alloc.free(bytes_dup);
        try self.pending_wire.append(alloc, .{
            .id = id,
            .mime = mime_dup,
            .bytes = bytes_dup,
        });
        return id;
    }

    fn tryWriteToBlobDir(self: *BlobStore, alloc: Allocator, dir_path: []const u8, id: *const [64]u8, bytes: []const u8) bool {
        const io = io_mod.getIo();
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch return false;
        defer dir.close(io);

        // Skip write if the content-addressed file is already present.
        if (dir.statFile(io, id, .{})) |_| return true else |_| {}

        self.tmp_seq +%= 1;
        const tmp_name = std.fmt.allocPrint(alloc, "{s}.tmp{d}", .{ id, self.tmp_seq }) catch return false;
        defer alloc.free(tmp_name);

        var file = dir.createFile(io, tmp_name, .{ .truncate = true }) catch return false;
        const write_ok = blk: {
            file.writeStreamingAll(io, bytes) catch break :blk false;
            break :blk true;
        };
        file.close(io);
        if (!write_ok) {
            dir.deleteFile(io, tmp_name) catch {};
            return false;
        }
        dir.rename(tmp_name, dir, id, io) catch {
            dir.deleteFile(io, tmp_name) catch {};
            return false;
        };
        return true;
    }

    /// Reconciles a `blobs` query reply: drops staged bytes confirmed in `have`
    /// and schedules base64 wire transfer for any staged blob not in `have`.
    pub fn handleBlobsReply(self: *BlobStore, alloc: Allocator, have: []const []const u8) !void {
        var confirmed: std.StringHashMapUnmanaged(void) = .empty;
        defer confirmed.deinit(alloc);
        for (have) |id| try confirmed.put(alloc, id, {});

        var to_remove: std.ArrayList([]const u8) = .empty;
        defer to_remove.deinit(alloc);

        var it = self.staged.iterator();
        while (it.next()) |entry| {
            try to_remove.append(alloc, entry.key_ptr.*);
            if (!confirmed.contains(entry.key_ptr.*)) {
                try self.pending_wire.append(alloc, .{
                    .id = entry.value_ptr.id,
                    .mime = try alloc.dupe(u8, entry.value_ptr.mime),
                    .bytes = try alloc.dupe(u8, entry.value_ptr.bytes),
                });
            }
        }
        for (to_remove.items) |k| {
            if (self.staged.fetchRemove(k)) |removed| {
                alloc.free(removed.key);
                alloc.free(removed.value.mime);
                alloc.free(removed.value.bytes);
            }
        }
    }

    pub fn flushWireMessages(
        self: *BlobStore,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        apc_limit: usize,
        chunk_counter: *u64,
    ) !void {
        if (self.pending_queries.items.len > 0) {
            var slices = try alloc.alloc([]const u8, self.pending_queries.items.len);
            defer alloc.free(slices);
            for (self.pending_queries.items, 0..) |*id, i| slices[i] = id;
            try writeQueryBlobs(alloc, out, slices, apc_limit, chunk_counter);
            self.pending_queries.clearRetainingCapacity();
        }
        for (self.pending_wire.items) |item| {
            try writeBlobBase64(alloc, out, item.mime, item.bytes, apc_limit, chunk_counter);
            alloc.free(item.mime);
            alloc.free(item.bytes);
        }
        self.pending_wire.clearRetainingCapacity();
    }
};

/// Optional JSONL recorder producing lines compatible with `tern surface-play`.
pub const Recorder = struct {
    file: ?std.Io.File = null,

    pub fn open(path: []const u8) !Recorder {
        const io = io_mod.getIo();
        const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        return .{ .file = file };
    }

    pub fn deinit(self: *Recorder) void {
        if (self.file) |file| {
            file.close(io_mod.getIo());
            self.file = null;
        }
    }

    pub fn record(self: *Recorder, alloc: Allocator, dir: []const u8, verb: u8, body_is_json: bool, body: []const u8) void {
        const file = self.file orelse return;
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(alloc);

        var ts_buf: [64]u8 = undefined;
        const head = std.fmt.bufPrint(&ts_buf, "{{\"t\":{d},\"dir\":\"{s}\",\"verb\":\"{c}\",\"params\":{{}},\"body\":", .{
            io_mod.milliTimestamp(), dir, verb,
        }) catch return;
        line.appendSlice(alloc, head) catch return;
        if (body_is_json and body.len > 0) {
            line.appendSlice(alloc, body) catch return;
        } else {
            appendJsonString(alloc, &line, body) catch return;
        }
        line.appendSlice(alloc, "}\n") catch return;
        file.writeStreamingAll(io_mod.getIo(), line.items) catch {};
    }
};

pub fn appendJsonString(alloc: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer };
    try jw.write(s);
    try out.appendSlice(alloc, w.written());
}

fn encodeValueCompact(alloc: Allocator, value: Value) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer };
    try jw.write(value);
    return w.toOwnedSlice();
}

fn encodeOptionalValue(alloc: Allocator, maybe_val: ?Value) !?[]const u8 {
    const val = maybe_val orelse return null;
    if (val == .null) return null;
    return try encodeValueCompact(alloc, val);
}

fn jsonString(maybe_val: ?Value) ?[]const u8 {
    const val = maybe_val orelse return null;
    return if (val == .string) val.string else null;
}

fn jsonScalarToString(alloc: Allocator, maybe_val: ?Value) !?[]const u8 {
    const val = maybe_val orelse return null;
    return switch (val) {
        .string => |s| s,
        .integer => |n| try std.fmt.allocPrint(alloc, "{d}", .{n}),
        .float => |f| try std.fmt.allocPrint(alloc, "{d}", .{f}),
        .bool => |b| if (b) "true" else "false",
        else => null,
    };
}

fn jsonBool(maybe_val: ?Value) ?bool {
    const val = maybe_val orelse return null;
    return if (val == .bool) val.bool else null;
}

fn jsonU64(maybe_val: ?Value) ?u64 {
    const val = maybe_val orelse return null;
    return switch (val) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        .float => |f| if (f >= 0) @intFromFloat(f) else null,
        else => null,
    };
}

fn extractStringArray(alloc: Allocator, maybe_val: ?Value) ![][]const u8 {
    const val = maybe_val orelse return &.{};
    if (val != .array) return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    for (val.array.items) |item| {
        if (item == .string) try list.append(alloc, item.string);
    }
    return list.toOwnedSlice(alloc);
}

test "HelloReply parses full Tern hello JSON" {
    const raw =
        \\{"r":"hello","v":1,"term":"tern","ver":"0.9.34","kinds":["col","row","md","tool","chart","stats","editor","status"],"features":["blobs","settle","dock","aside","font"],"apc":32768,"credits":3,"cols":132,"cell":{"w":9,"h":18},"dark":false,"reduceMotion":true,"hour12":true}
    ;
    var hello = try HelloReply.parseFromJson(std.testing.allocator, raw);
    defer hello.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 1), hello.version);
    try std.testing.expectEqualStrings("tern", hello.term);
    try std.testing.expectEqualStrings("0.9.34", hello.ver);
    try std.testing.expect(hello.hasKind("chart"));
    try std.testing.expect(!hello.hasKind("nonexistent"));
    try std.testing.expect(hello.features.blobs);
    try std.testing.expect(hello.features.aside);
    try std.testing.expect(hello.features.font);
    try std.testing.expect(!hello.features.flow);
    try std.testing.expectEqual(@as(usize, 32768), hello.apc_limit);
    try std.testing.expectEqual(@as(u32, 3), hello.credits);
    try std.testing.expectEqual(@as(u16, 132), hello.cols);
    try std.testing.expectEqual(@as(u16, 9), hello.cell_w);
    try std.testing.expectEqual(@as(u16, 18), hello.cell_h);
    try std.testing.expect(!hello.dark);
    try std.testing.expect(hello.reduce_motion);
    try std.testing.expect(hello.hour12);
}

test "InputParser intercepts APC and Windows OSC 877 while forwarding ordinary escapes" {
    var parser: InputParser = .{};
    defer parser.deinit(std.testing.allocator);

    const stream = "a\x1b[A\x1b_tsp;e;{\"ev\":\"ack\",\"sf\":\"s1\",\"s\":4}\x1b\\\x1b]877;tsp;e;{\"ev\":\"undo\",\"sf\":\"s1\",\"id\":\"dock.ed\"}\x07z";
    var forwarded: std.ArrayList(u8) = .empty;
    defer forwarded.deinit(std.testing.allocator);
    var msgs: std.ArrayList(IncomingMessage) = .empty;
    defer {
        for (msgs.items) |*m| m.deinit(std.testing.allocator);
        msgs.deinit(std.testing.allocator);
    }

    for (stream) |b| {
        switch (try parser.feed(std.testing.allocator, b)) {
            .pending => {},
            .forward => |f| try forwarded.appendSlice(std.testing.allocator, f.slice()),
            .message => |m| try msgs.append(std.testing.allocator, m),
        }
    }

    try std.testing.expectEqualStrings("a\x1b[Az", forwarded.items);
    try std.testing.expectEqual(@as(usize, 2), msgs.items.len);

    var e0 = try parseIncoming(std.testing.allocator, msgs.items[0]);
    defer e0.deinit();
    try std.testing.expectEqual(@as(u64, 4), e0.event.ack.s);

    var e1 = try parseIncoming(std.testing.allocator, msgs.items[1]);
    defer e1.deinit();
    try std.testing.expectEqualStrings("dock.ed", e1.event.undo.id);
}

test "writeChunkedApc splits safely around parameter-shaped prefixes" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    // Construct a body whose byte at offset 256 starts with `foo=1;bar`!
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    try body.appendNTimes(std.testing.allocator, 'A', 255);
    try body.append(std.testing.allocator, ' ');
    try body.appendSlice(std.testing.allocator, "foo=1;bar_rest_of_payload");

    var counter: u64 = 0;
    try writeChunkedApc(std.testing.allocator, &out, 'f', "", body.items, 256, &counter);

    // Verify chunk 1 has m=1 and chunk 2 does NOT start with `foo=1;`.
    const second_apc = std.mem.findPos(u8, out.items, 1, "\x1b_tsp;f;c=k1;") orelse return error.TestUnexpectedResult;
    const chunk2_body_start = second_apc + "\x1b_tsp;f;c=k1;".len;
    const chunk2_end = std.mem.findPos(u8, out.items, chunk2_body_start, "\x1b\\") orelse return error.TestUnexpectedResult;
    const chunk2_body = out.items[chunk2_body_start..chunk2_end];
    try std.testing.expect(!startsWithParameterShape(chunk2_body));

    // Reassemble chunk bodies and ensure byte-for-byte equality.
    const c1_prefix = "\x1b_tsp;f;c=k1;m=1;";
    try std.testing.expect(std.mem.startsWith(u8, out.items, c1_prefix));
    const c1_end = std.mem.findPos(u8, out.items, c1_prefix.len, "\x1b\\") orelse return error.TestUnexpectedResult;
    const joined = try std.mem.concat(std.testing.allocator, u8, &.{ out.items[c1_prefix.len..c1_end], chunk2_body });
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings(body.items, joined);
}

test "CreditsFlow respects credits, coalesces text appends and set props, and releases on ack" {
    var flow: CreditsFlow = .{ .credits = 1 };
    defer flow.deinit(std.testing.allocator);

    try flow.queueTextAppend(std.testing.allocator, "b1.md", "hello ");
    try flow.queueTextAppend(std.testing.allocator, "b1.md", "world");
    try flow.queueSetProps(std.testing.allocator, "t1", "{\"status\":\"running\",\"age\":10}");
    try flow.queueSetProps(std.testing.allocator, "t1", "{\"status\":\"done\",\"took\":50}");

    const f1 = (try flow.takePendingFrameJson(std.testing.allocator, "s1")).?;
    defer std.testing.allocator.free(f1.json);
    try std.testing.expectEqual(@as(u64, 1), f1.seq);
    try std.testing.expect(std.mem.find(u8, f1.json, "hello world") != null);
    try std.testing.expect(std.mem.find(u8, f1.json, "\"status\":\"done\"") != null);
    try std.testing.expect(std.mem.find(u8, f1.json, "\"took\":50") != null);

    // Credits exhausted: next frame waits until ack.
    try flow.queueTextAppend(std.testing.allocator, "b1.md", "!");
    try std.testing.expect((try flow.takePendingFrameJson(std.testing.allocator, "s1")) == null);

    flow.onAck(1);
    const f2 = (try flow.takePendingFrameJson(std.testing.allocator, "s1")).?;
    defer std.testing.allocator.free(f2.json);
    try std.testing.expectEqual(@as(u64, 2), f2.seq);
}

test "BlobStore stages to TERN_BLOB_DIR and falls back to base64 when absent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir_path);

    var store: BlobStore = .{};
    defer store.deinit(std.testing.allocator);

    const png_stub = "\x89PNG\r\n\x1a\nhello";
    const id = try store.registerBlob(std.testing.allocator, "image/png", png_stub, dir_path);
    try std.testing.expectEqual(@as(usize, 64), id.len);

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(std.testing.allocator);
    var counter: u64 = 0;
    try store.flushWireMessages(std.testing.allocator, &wire, 65536, &counter);
    // Should emit a `blobs` query (not base64) because TERN_BLOB_DIR succeeded.
    try std.testing.expect(std.mem.find(u8, wire.items, "\"q\":\"blobs\"") != null);
    try std.testing.expect(std.mem.find(u8, wire.items, &id) != null);

    // Confirm file exists in dir_path with exact bytes.
    const saved = try tmp.dir.readFileAlloc(io, &id, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(saved);
    try std.testing.expectEqualStrings(png_stub, saved);

    // If Tern replies without id in `have`, fallback queues base64 `b` message.
    try store.handleBlobsReply(std.testing.allocator, &.{});
    wire.clearRetainingCapacity();
    try store.flushWireMessages(std.testing.allocator, &wire, 65536, &counter);
    try std.testing.expect(std.mem.startsWith(u8, wire.items, "\x1b_tsp;b;mime=image/png;"));
}
