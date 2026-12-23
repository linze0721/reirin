//! Zero-leak streaming splitter for inline visual directives interleaved with
//! assistant prose in a single turn.
//!
//! Recognizes two explicit markers:
//!   1. `<reirin-visual id="..." title="..." mode="..." placement="..." tick_ms="...">JSON</reirin-visual>`
//!   2. Line-leading fenced block:
//!      ```reirin-visual
//!      JSON
//!      ```
//!
//! Partial opening tags at chunk boundaries are buffered until they either
//! confirm as a visual block (never emitted as prose) or diverge (flushed as
//! normal prose). Inside a visual block, raw JSON/JS and closing tags never
//! leak into assistant prose, even on 1-byte chunks or truncated streams.

const std = @import("std");
const schema = @import("schema.zig");
const stream_parser = @import("stream_parser.zig");

const Allocator = std.mem.Allocator;

const open_tag = "<reirin-visual";
const close_tag = "</reirin-visual>";
const open_fence = "```reirin-visual";

pub const Event = union(enum) {
    prose: []const u8,
    visual_chunk: struct {
        meta: stream_parser.InlineHeaderMeta,
        body: []const u8,
        complete: bool,
    },
};

pub const Sink = struct {
    ctx: *anyopaque,
    emit_fn: *const fn (ctx: *anyopaque, event: Event) anyerror!void,

    pub fn emit(self: Sink, event: Event) anyerror!void {
        try self.emit_fn(self.ctx, event);
    }
};

const State = enum {
    prose,
    pending_open,
    in_open_tag_attrs,
    in_xml_body,
    in_fence_body,
};

pub const Splitter = struct {
    state: State = .prose,
    at_line_start: bool = true,
    pending: std.ArrayList(u8) = .empty,
    attr_buf: std.ArrayList(u8) = .empty,
    attr_quote: ?u8 = null,
    body_buf: std.ArrayList(u8) = .empty,
    /// Trailing holdback inside `in_xml_body` so a split `</reirin-visual>` never leaks into body.
    close_hold: std.ArrayList(u8) = .empty,
    /// JSON string awareness inside body so `"</reirin-visual>"` inside a JS/JSON string does not close early.
    in_json_string: bool = false,
    json_escape: bool = false,
    /// Fence line accumulator when scanning for closing ``` on its own line.
    fence_line_start: bool = true,
    fence_hold: std.ArrayList(u8) = .empty,
    /// Parsed header metadata owned for the current open visual block.
    current_id: []u8 = &.{},
    current_title: []u8 = &.{},
    current_summary: []u8 = &.{},
    current_placement: ?schema.Placement = null,
    current_mode: ?schema.Mode = null,
    current_tick_ms: ?u64 = null,
    next_auto_id: u32 = 1,

    pub fn deinit(self: *Splitter, alloc: Allocator) void {
        self.pending.deinit(alloc);
        self.attr_buf.deinit(alloc);
        self.body_buf.deinit(alloc);
        self.close_hold.deinit(alloc);
        self.fence_hold.deinit(alloc);
        self.clearCurrentMeta(alloc);
        self.* = .{};
    }

    pub fn reset(self: *Splitter, alloc: Allocator) void {
        self.state = .prose;
        self.at_line_start = true;
        self.pending.clearRetainingCapacity();
        self.attr_buf.clearRetainingCapacity();
        self.attr_quote = null;
        self.body_buf.clearRetainingCapacity();
        self.close_hold.clearRetainingCapacity();
        self.fence_hold.clearRetainingCapacity();
        self.in_json_string = false;
        self.json_escape = false;
        self.fence_line_start = true;
        self.clearCurrentMeta(alloc);
    }

    fn clearCurrentMeta(self: *Splitter, alloc: Allocator) void {
        if (self.current_id.len > 0) alloc.free(self.current_id);
        if (self.current_title.len > 0) alloc.free(self.current_title);
        if (self.current_summary.len > 0) alloc.free(self.current_summary);
        self.current_id = &.{};
        self.current_title = &.{};
        self.current_summary = &.{};
        self.current_placement = null;
        self.current_mode = null;
        self.current_tick_ms = null;
    }

    fn currentMeta(self: *const Splitter) stream_parser.InlineHeaderMeta {
        return .{
            .visual_id = self.current_id,
            .title = self.current_title,
            .summary = self.current_summary,
            .placement = self.current_placement,
            .mode = self.current_mode,
            .tick_ms = self.current_tick_ms,
        };
    }

    pub fn push(self: *Splitter, alloc: Allocator, chunk: []const u8, sink: Sink) anyerror!void {
        if (chunk.len == 0) return;
        var prose_run: std.ArrayList(u8) = .empty;
        defer prose_run.deinit(alloc);
        var body_dirty = false;

        for (chunk) |byte| {
            switch (self.state) {
                .prose => {
                    if (byte == '<' or (self.at_line_start and byte == '`')) {
                        try flushProseRun(alloc, &prose_run, sink);
                        try self.pending.append(alloc, byte);
                        self.state = .pending_open;
                    } else {
                        try prose_run.append(alloc, byte);
                        self.at_line_start = (byte == '\n');
                    }
                },
                .pending_open => {
                    try self.pending.append(alloc, byte);
                    const p = self.pending.items;
                    if (p[0] == '<') {
                        if (p.len <= open_tag.len) {
                            if (!std.mem.eql(u8, p, open_tag[0..p.len])) {
                                try self.flushPendingAsProse(alloc, &prose_run, sink);
                            }
                        } else if (p.len == open_tag.len + 1) {
                            if (byte == '>') {
                                self.pending.clearRetainingCapacity();
                                try self.beginVisual(alloc, "");
                                self.state = .in_xml_body;
                            } else if (byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n') {
                                self.pending.clearRetainingCapacity();
                                self.attr_buf.clearRetainingCapacity();
                                self.attr_quote = null;
                                self.state = .in_open_tag_attrs;
                            } else {
                                try self.flushPendingAsProse(alloc, &prose_run, sink);
                            }
                        }
                    } else {
                        // Fence candidate starting with '`'.
                        if (p.len <= open_fence.len) {
                            if (!std.mem.eql(u8, p, open_fence[0..p.len])) {
                                try self.flushPendingAsProse(alloc, &prose_run, sink);
                            }
                        } else if (p.len == open_fence.len + 1 and
                            byte != ' ' and byte != '\t' and byte != '\r' and byte != '\n')
                        {
                            // e.g. ```reirin-visual-spec is a normal fenced code block, not a visual directive.
                            try self.flushPendingAsProse(alloc, &prose_run, sink);
                        } else {
                            if (byte == '\n') {
                                const attrs = std.mem.trim(u8, p[open_fence.len .. p.len - 1], " \t\r");
                                try self.beginVisual(alloc, attrs);
                                self.pending.clearRetainingCapacity();
                                self.fence_line_start = true;
                                self.fence_hold.clearRetainingCapacity();
                                self.state = .in_fence_body;
                            } else if (p.len > open_fence.len + 512) {
                                try self.flushPendingAsProse(alloc, &prose_run, sink);
                            }
                        }
                    }
                },
                .in_open_tag_attrs => {
                    if (self.attr_quote) |q| {
                        if (byte == q) self.attr_quote = null;
                        if (self.attr_buf.items.len < 2048) {
                            try self.attr_buf.append(alloc, byte);
                        } else {
                            self.attr_buf.clearRetainingCapacity();
                            self.attr_quote = null;
                            self.state = .prose;
                            self.at_line_start = (byte == '\n');
                        }
                    } else if (byte == '"' or byte == '\'') {
                        self.attr_quote = byte;
                        if (self.attr_buf.items.len < 2048) {
                            try self.attr_buf.append(alloc, byte);
                        } else {
                            self.attr_buf.clearRetainingCapacity();
                            self.attr_quote = null;
                            self.state = .prose;
                            self.at_line_start = (byte == '\n');
                        }
                    } else if (byte == '>') {
                        try self.beginVisual(alloc, self.attr_buf.items);
                        self.attr_buf.clearRetainingCapacity();
                        self.attr_quote = null;
                        self.state = .in_xml_body;
                    } else if (self.attr_buf.items.len >= 2048) {
                        // Malformed runaway tag; abandon safely without emitting raw visual markup.
                        self.attr_buf.clearRetainingCapacity();
                        self.attr_quote = null;
                        self.state = .prose;
                        self.at_line_start = (byte == '\n');
                    } else {
                        try self.attr_buf.append(alloc, byte);
                    }
                },
                .in_xml_body => {
                    if (try self.pushXmlBodyByte(alloc, byte)) {
                        // Closing tag matched!
                        try sink.emit(.{ .visual_chunk = .{
                            .meta = self.currentMeta(),
                            .body = self.body_buf.items,
                            .complete = true,
                        } });
                        self.finishVisualState(alloc);
                        body_dirty = false;
                    } else {
                        body_dirty = true;
                    }
                },
                .in_fence_body => {
                    if (try self.pushFenceBodyByte(alloc, byte)) {
                        try sink.emit(.{ .visual_chunk = .{
                            .meta = self.currentMeta(),
                            .body = self.body_buf.items,
                            .complete = true,
                        } });
                        self.finishVisualState(alloc);
                        self.at_line_start = true;
                        body_dirty = false;
                    } else {
                        body_dirty = true;
                    }
                },
            }
        }

        try flushProseRun(alloc, &prose_run, sink);
        if (body_dirty and (self.state == .in_xml_body or self.state == .in_fence_body) and self.body_buf.items.len > 0) {
            try sink.emit(.{ .visual_chunk = .{
                .meta = self.currentMeta(),
                .body = self.body_buf.items,
                .complete = false,
            } });
        }
    }

    /// Finalizes stream end: flushes non-tag prose holdbacks, and cleanly
    /// finalizes any unclosed visual block without leaking raw tags or JS.
    pub fn finish(self: *Splitter, alloc: Allocator, sink: Sink) anyerror!void {
        switch (self.state) {
            .prose => {},
            .pending_open => {
                // If pending was only a short prefix like "<" or "<re", emit as prose.
                // Never emit a full `<reirin-visual` opening tag as prose.
                if (self.pending.items.len > 0 and
                    !std.mem.startsWith(u8, self.pending.items, open_tag) and
                    !std.mem.startsWith(u8, self.pending.items, open_fence))
                {
                    try sink.emit(.{ .prose = self.pending.items });
                }
                self.pending.clearRetainingCapacity();
                self.state = .prose;
            },
            .in_open_tag_attrs => {
                // Unclosed opening tag `<reirin-visual ...` is suppressed completely.
                self.attr_buf.clearRetainingCapacity();
                self.state = .prose;
            },
            .in_xml_body => {
                if (self.close_hold.items.len > 0) {
                    // Only append non-closing-tag tail bytes.
                    if (!std.mem.startsWith(u8, close_tag, self.close_hold.items)) {
                        try self.body_buf.appendSlice(alloc, self.close_hold.items);
                    }
                    self.close_hold.clearRetainingCapacity();
                }
                if (self.body_buf.items.len > 0 or self.current_id.len > 0) {
                    try sink.emit(.{ .visual_chunk = .{
                        .meta = self.currentMeta(),
                        .body = self.body_buf.items,
                        .complete = true,
                    } });
                }
                self.finishVisualState(alloc);
            },
            .in_fence_body => {
                if (self.fence_hold.items.len > 0) {
                    const trimmed_hold = std.mem.trim(u8, self.fence_hold.items, " \t\r");
                    if (!std.mem.startsWith(u8, "```", trimmed_hold) and !std.mem.eql(u8, trimmed_hold, "```")) {
                        try self.body_buf.appendSlice(alloc, self.fence_hold.items);
                    }
                }
                self.fence_hold.clearRetainingCapacity();
                if (self.body_buf.items.len > 0 or self.current_id.len > 0) {
                    try sink.emit(.{ .visual_chunk = .{
                        .meta = self.currentMeta(),
                        .body = self.body_buf.items,
                        .complete = true,
                    } });
                }
                self.finishVisualState(alloc);
            },
        }
    }

    fn flushPendingAsProse(self: *Splitter, alloc: Allocator, prose_run: *std.ArrayList(u8), sink: Sink) anyerror!void {
        _ = sink;
        const p = self.pending.items;
        // Re-check if the last byte itself could start a new `<` or line-leading `` ` ``.
        const last = p[p.len - 1];
        const prev_nl = if (p.len >= 2) p[p.len - 2] == '\n' else self.at_line_start;
        if (last == '<' or (prev_nl and last == '`')) {
            try prose_run.appendSlice(alloc, p[0 .. p.len - 1]);
            self.pending.items[0] = last;
            self.pending.items.len = 1;
            self.at_line_start = prev_nl;
            return;
        }
        try prose_run.appendSlice(alloc, p);
        self.at_line_start = (last == '\n');
        self.pending.clearRetainingCapacity();
        self.state = .prose;
    }

    fn flushProseRun(alloc: Allocator, prose_run: *std.ArrayList(u8), sink: Sink) anyerror!void {
        _ = alloc;
        if (prose_run.items.len == 0) return;
        try sink.emit(.{ .prose = prose_run.items });
        prose_run.clearRetainingCapacity();
    }

    fn beginVisual(self: *Splitter, alloc: Allocator, attrs: []const u8) Allocator.Error!void {
        self.clearCurrentMeta(alloc);
        self.body_buf.clearRetainingCapacity();
        self.close_hold.clearRetainingCapacity();
        self.fence_hold.clearRetainingCapacity();
        self.in_json_string = false;
        self.json_escape = false;

        try self.parseAttrs(alloc, attrs);
        if (self.current_id.len == 0) {
            self.current_id = try std.fmt.allocPrint(alloc, "inline-v{d}", .{self.next_auto_id});
            self.next_auto_id += 1;
        }
    }

    fn finishVisualState(self: *Splitter, alloc: Allocator) void {
        self.body_buf.clearRetainingCapacity();
        self.close_hold.clearRetainingCapacity();
        self.fence_hold.clearRetainingCapacity();
        self.in_json_string = false;
        self.json_escape = false;
        self.clearCurrentMeta(alloc);
        self.state = .prose;
        self.at_line_start = false;
    }

    fn pushXmlBodyByte(self: *Splitter, alloc: Allocator, byte: u8) Allocator.Error!bool {
        if (self.in_json_string) {
            try self.body_buf.append(alloc, byte);
            if (self.json_escape) {
                self.json_escape = false;
            } else if (byte == '\\') {
                self.json_escape = true;
            } else if (byte == '"') {
                self.in_json_string = false;
            }
            return false;
        }

        if (self.close_hold.items.len > 0 or byte == '<') {
            try self.close_hold.append(alloc, byte);
            const h = self.close_hold.items;
            if (h.len <= close_tag.len and std.mem.eql(u8, h, close_tag[0..h.len])) {
                if (h.len == close_tag.len) {
                    self.close_hold.clearRetainingCapacity();
                    return true;
                }
                return false;
            }
            // Diverged from `</reirin-visual>`: flush hold into body and track string state.
            const held = try alloc.dupe(u8, h);
            defer alloc.free(held);
            self.close_hold.clearRetainingCapacity();
            for (held, 0..) |hb, idx| {
                if (!self.in_json_string and idx > 0 and hb == '<') {
                    // Start fresh holdback for trailing `<`.
                    try self.close_hold.append(alloc, hb);
                    continue;
                }
                try self.appendBodyByte(alloc, hb);
            }
            return false;
        }

        try self.appendBodyByte(alloc, byte);
        return false;
    }

    fn pushFenceBodyByte(self: *Splitter, alloc: Allocator, byte: u8) Allocator.Error!bool {
        if (self.in_json_string) {
            try self.body_buf.append(alloc, byte);
            if (self.json_escape) {
                self.json_escape = false;
            } else if (byte == '\\') {
                self.json_escape = true;
            } else if (byte == '"') {
                self.in_json_string = false;
            }
            self.fence_line_start = (byte == '\n');
            return false;
        }

        if (self.fence_line_start or self.fence_hold.items.len > 0) {
            self.fence_line_start = false;
            try self.fence_hold.append(alloc, byte);
            const h = self.fence_hold.items;
            const trimmed = std.mem.trimStart(u8, h, " \t");
            if (trimmed.len <= 3) {
                if (std.mem.eql(u8, trimmed, "```"[0..trimmed.len])) {
                    return false;
                }
            } else if (std.mem.startsWith(u8, trimmed, "```")) {
                const after = trimmed[3..];
                if (byte == '\n') {
                    const rest = std.mem.trim(u8, after[0 .. after.len - 1], " \t\r");
                    if (rest.len == 0) {
                        self.fence_hold.clearRetainingCapacity();
                        return true;
                    }
                } else if (byte == ' ' or byte == '\t' or byte == '\r') {
                    return false;
                }
            }
            // Not a closing fence line: flush into body.
            for (h) |hb| {
                try self.appendBodyByte(alloc, hb);
            }
            self.fence_line_start = (byte == '\n');
            self.fence_hold.clearRetainingCapacity();
            return false;
        }

        try self.appendBodyByte(alloc, byte);
        self.fence_line_start = (byte == '\n');
        return false;
    }

    fn appendBodyByte(self: *Splitter, alloc: Allocator, byte: u8) Allocator.Error!void {
        try self.body_buf.append(alloc, byte);
        if (self.in_json_string) {
            if (self.json_escape) {
                self.json_escape = false;
            } else if (byte == '\\') {
                self.json_escape = true;
            } else if (byte == '"') {
                self.in_json_string = false;
            }
        } else if (byte == '"') {
            self.in_json_string = true;
            self.json_escape = false;
        }
    }

    fn parseAttrs(self: *Splitter, alloc: Allocator, attrs: []const u8) Allocator.Error!void {
        var i: usize = 0;
        while (i < attrs.len) {
            while (i < attrs.len and (attrs[i] == ' ' or attrs[i] == '\t' or attrs[i] == '\r' or attrs[i] == '\n')) : (i += 1) {}
            const key_start = i;
            while (i < attrs.len and attrs[i] != '=' and attrs[i] != ' ' and attrs[i] != '\t' and attrs[i] != '\r' and attrs[i] != '\n') : (i += 1) {}
            const key = attrs[key_start..i];
            while (i < attrs.len and (attrs[i] == ' ' or attrs[i] == '\t')) : (i += 1) {}
            if (i >= attrs.len or attrs[i] != '=') continue;
            i += 1;
            while (i < attrs.len and (attrs[i] == ' ' or attrs[i] == '\t')) : (i += 1) {}
            if (i >= attrs.len) break;

            var value: []const u8 = "";
            if (attrs[i] == '"' or attrs[i] == '\'') {
                const quote = attrs[i];
                i += 1;
                const val_start = i;
                while (i < attrs.len and attrs[i] != quote) : (i += 1) {}
                value = attrs[val_start..i];
                if (i < attrs.len) i += 1;
            } else {
                const val_start = i;
                while (i < attrs.len and attrs[i] != ' ' and attrs[i] != '\t' and attrs[i] != '\r' and attrs[i] != '\n') : (i += 1) {}
                value = attrs[val_start..i];
            }

            if (std.mem.eql(u8, key, "id") or std.mem.eql(u8, key, "visual_id")) {
                if (self.current_id.len > 0) alloc.free(self.current_id);
                self.current_id = try alloc.dupe(u8, value);
            } else if (std.mem.eql(u8, key, "title")) {
                if (self.current_title.len > 0) alloc.free(self.current_title);
                self.current_title = try alloc.dupe(u8, value);
            } else if (std.mem.eql(u8, key, "summary")) {
                if (self.current_summary.len > 0) alloc.free(self.current_summary);
                self.current_summary = try alloc.dupe(u8, value);
            } else if (std.mem.eql(u8, key, "placement")) {
                self.current_placement = schema.Placement.parse(value);
            } else if (std.mem.eql(u8, key, "mode")) {
                self.current_mode = schema.Mode.parse(value);
            } else if (std.mem.eql(u8, key, "tick_ms")) {
                self.current_tick_ms = std.fmt.parseInt(u64, value, 10) catch null;
            }
        }
    }
};

const testing = std.testing;

const Capture = struct {
    alloc: Allocator,
    prose: std.ArrayList(u8) = .empty,
    completed_ids: std.ArrayList([]u8) = .empty,
    completed_bodies: std.ArrayList([]u8) = .empty,
    partial_updates: usize = 0,

    fn deinit(self: *Capture) void {
        self.prose.deinit(self.alloc);
        for (self.completed_ids.items) |id| self.alloc.free(id);
        self.completed_ids.deinit(self.alloc);
        for (self.completed_bodies.items) |b| self.alloc.free(b);
        self.completed_bodies.deinit(self.alloc);
    }

    fn emit(raw: *anyopaque, event: Event) anyerror!void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        switch (event) {
            .prose => |p| try self.prose.appendSlice(self.alloc, p),
            .visual_chunk => |v| {
                if (v.complete) {
                    try self.completed_ids.append(self.alloc, try self.alloc.dupe(u8, v.meta.visual_id));
                    try self.completed_bodies.append(self.alloc, try self.alloc.dupe(u8, v.body));
                } else {
                    self.partial_updates += 1;
                }
            },
        }
    }

    fn sink(self: *Capture) Sink {
        return .{ .ctx = self, .emit_fn = emit };
    }
};

test "inline stream splits interleaved prose and visuals cleanly even 1 byte at a time" {
    const input =
        \\Intro with <b>html</b> and a < b.
        \\<reirin-visual id="s1" title="One" mode="interactive">
        \\{"type":"text","text":"hello </reirin-visual> safe"}
        \\</reirin-visual>
        \\Middle prose.
        \\```reirin-visual id="s2" title="Two"
        \\{"type":"progress","value":42,"max":100}
        \\```
        \\Tail prose <x.
    ;

    var splitter: Splitter = .{};
    defer splitter.deinit(testing.allocator);
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();

    // Feed 1 byte at a time to stress every boundary holdback path.
    for (input) |b| {
        const slice = [_]u8{b};
        try splitter.push(testing.allocator, &slice, cap.sink());
    }
    try splitter.finish(testing.allocator, cap.sink());

    try testing.expect(std.mem.find(u8, cap.prose.items, "reirin-visual") == null);
    try testing.expect(std.mem.find(u8, cap.prose.items, "progress") == null);
    try testing.expect(std.mem.find(u8, cap.prose.items, "Intro with <b>html</b> and a < b.") != null);
    try testing.expect(std.mem.find(u8, cap.prose.items, "Middle prose.") != null);
    try testing.expect(std.mem.find(u8, cap.prose.items, "Tail prose <x.") != null);

    try testing.expectEqual(@as(usize, 2), cap.completed_ids.items.len);
    try testing.expectEqualStrings("s1", cap.completed_ids.items[0]);
    try testing.expectEqualStrings("s2", cap.completed_ids.items[1]);
    try testing.expect(std.mem.find(u8, cap.completed_bodies.items[0], "hello </reirin-visual> safe") != null);
    try testing.expect(std.mem.find(u8, cap.completed_bodies.items[1], "\"value\":42") != null);
    try testing.expect(cap.partial_updates > 0);
}

test "inline stream never leaks unclosed visual tag or raw script JS on truncated stream" {
    const input =
        \\Before
        \\<reirin-visual id="cut" title="Cut" mode="interactive">
        \\{"script":"function init(){return {n:0};} // unclosed
    ;
    var splitter: Splitter = .{};
    defer splitter.deinit(testing.allocator);
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();

    try splitter.push(testing.allocator, input, cap.sink());
    try splitter.finish(testing.allocator, cap.sink());

    try testing.expectEqualStrings("Before\n", cap.prose.items);
    try testing.expectEqual(@as(usize, 1), cap.completed_ids.items.len);
    try testing.expectEqualStrings("cut", cap.completed_ids.items[0]);
}

test "inline stream handles quoted '>' in attrs, multiline attrs, EOF fence without newline, and non-visual fence suffix" {
    const input =
        \\```reirin-visual-spec
        \\not a visual
        \\```
        \\<reirin-visual
        \\  id="gt"
        \\  title="A > B">
        \\{"type":"text","text":"ok"}
        \\</reirin-visual>
        \\```reirin-visual id="eof-fence"
        \\{"type":"text","text":"tail"}
        \\  ```  
    ;
    var splitter: Splitter = .{};
    defer splitter.deinit(testing.allocator);
    var cap: Capture = .{ .alloc = testing.allocator };
    defer cap.deinit();

    try splitter.push(testing.allocator, input, cap.sink());
    try splitter.finish(testing.allocator, cap.sink());

    try testing.expect(std.mem.find(u8, cap.prose.items, "```reirin-visual-spec") != null);
    try testing.expect(std.mem.find(u8, cap.prose.items, "not a visual") != null);
    try testing.expectEqual(@as(usize, 2), cap.completed_ids.items.len);
    try testing.expectEqualStrings("gt", cap.completed_ids.items[0]);
    try testing.expect(std.mem.find(u8, cap.completed_bodies.items[0], "\"ok\"") != null);
    try testing.expectEqualStrings("eof-fence", cap.completed_ids.items[1]);
    try testing.expect(std.mem.find(u8, cap.completed_bodies.items[1], "```") == null);
    try testing.expect(std.mem.find(u8, cap.completed_bodies.items[1], "\"tail\"") != null);
}
