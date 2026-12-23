//! Top-level Stencil Tern Surface Protocol (TSP) session controller.
//! Coordinates surface lifecycle (`inline` + `screen`), incremental transcript
//! and chrome projections, 2x SSAA visual blob transfers, credits-paced
//! flushing, and incoming APC / OSC 877 event handling.
const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const protocol = @import("protocol.zig");
const probe = @import("probe.zig");
const utf16 = @import("utf16.zig");
const visual_bridge = @import("visual_bridge.zig");
const transcript_projector = @import("transcript_projector.zig");
const chrome_projector = @import("chrome_projector.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const inline_surface_id = "s1";
pub const screen_surface_id = "s_scr";
pub const session_stylesheet =
    \\[data-role='reirin.main'], [data-role='reirin.transcript-viewer'] { max-width: 728px; width: 100%; margin: 0 auto; padding: 24px 16px 32px; box-sizing: border-box; }
    \\[data-role='reirin.dock-item'], [data-role='reirin.composer'], [data-role='reirin.status'] { max-width: 728px; width: 100%; box-sizing: border-box; }
    \\[data-role='reirin.dock-item'] { margin: 0 auto; }
    \\[data-role='reirin.composer'] { margin: 4px auto 2px; border: 1px solid var(--border, rgba(127, 127, 127, .28)); border-radius: 14px; padding: 10px 12px; min-height: 46px; background: var(--card); }
    \\[data-role='reirin.status'] { margin: 0 auto 6px; padding: 0 2px; opacity: 0.82; }
    \\[data-role='reirin.user'] { background: transparent; border-inline-start: 1px solid var(--accent, var(--border, currentColor)); padding-inline-start: 14px; }
    \\[data-role='reirin.welcome'] { padding: 12px 0 18px; }
    \\[data-role='reirin.visual'] { padding: 6px 0; }
    \\[data-role='reirin.transcript-chapter'] { border-top: 1px solid var(--border, rgba(127, 127, 127, .28)); padding-top: 12px; }
;

pub const ActiveScreen = enum {
    none,
    visual,
    full_transcript,
    crew,
    file_approval,

    fn fromModel(model: chrome_projector.ScreenModel) ActiveScreen {
        return switch (model) {
            .none => .none,
            .visual => .visual,
            .full_transcript => .full_transcript,
            .crew => .crew,
            .file_approval => .file_approval,
        };
    }
};

pub const Session = struct {
    hello: protocol.HelloReply,
    tmux_title_disabled: bool = false,
    blob_dir: ?[]u8 = null,
    input_parser: protocol.InputParser = .{},
    inline_flow: protocol.CreditsFlow = .{},
    screen_flow: protocol.CreditsFlow = .{},
    blobs: protocol.BlobStore = .{},
    recorder: protocol.Recorder = .{},
    transcript: transcript_projector.Projector = transcript_projector.Projector.init(),
    chrome: chrome_projector.ChromeProjector = .{},
    inline_opened: bool = false,
    main_mounted: bool = false,
    active_screen: ActiveScreen = .none,
    /// Set when the user closed the screen surface natively (Tern screen bar
    /// or Esc); the app clears its viewer state so the screen is not reopened.
    screen_dismissed: bool = false,
    suspended: bool = false,
    visible: bool = true,
    chunk_counter: u64 = 0,
    theme_changed: bool = false,
    resize_changed: bool = false,

    pub fn init(
        alloc: Allocator,
        hello: protocol.HelloReply,
        tmux_title_disabled: bool,
        record_path: ?[]const u8,
    ) !Session {
        var session: Session = .{
            .hello = hello,
            .tmux_title_disabled = tmux_title_disabled,
            .inline_flow = .{ .credits = hello.credits },
            .screen_flow = .{ .credits = hello.credits },
        };
        if (io_mod.getenv("TERN_BLOB_DIR")) |dir| {
            if (dir.len > 0) session.blob_dir = try alloc.dupe(u8, dir);
        }
        if (record_path) |path| {
            session.recorder = protocol.Recorder.open(path) catch .{};
        }
        return session;
    }

    pub fn deinit(self: *Session, alloc: Allocator) void {
        if (self.tmux_title_disabled) {
            probe.restoreTmuxAllowSetTitle(alloc, io_mod.getenv("TMUX_PANE"));
            self.tmux_title_disabled = false;
        }
        self.recorder.deinit();
        self.chrome.deinit();
        self.transcript.deinit(alloc);
        self.blobs.deinit(alloc);
        self.screen_flow.deinit(alloc);
        self.inline_flow.deinit(alloc);
        self.input_parser.deinit(alloc);
        if (self.blob_dir) |d| alloc.free(d);
        self.hello.deinit(alloc);
        self.* = undefined;
    }

    pub fn openInline(self: *Session, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        if (self.inline_opened) return;
        const before = out.items.len;
        try protocol.writeOpen(alloc, out, .{
            .id = inline_surface_id,
            .mode = "inline",
            .title = "reirin",
            .role = "reirin.session",
            .font = if (self.hello.features.font) "sans" else null,
            .listen = true,
            .closable = false,
        });
        self.recordWireSlice(alloc, "out", 'o', out.items[before..]);
        if (self.hello.features.styles) {
            const s_before = out.items.len;
            try protocol.writeStylesheet(alloc, out, inline_surface_id, "reirin", session_stylesheet, self.hello.apc_limit, &self.chunk_counter);
            self.recordWireSlice(alloc, "out", 's', out.items[s_before..]);
        }
        self.inline_opened = true;
        self.main_mounted = false;
        self.suspended = false;
        self.transcript.reset(alloc);
        self.chrome.reset();
        self.inline_flow.reset(alloc);
        try self.ensureMainRegion(alloc);
    }

    fn ensureMainRegion(self: *Session, alloc: Allocator) !void {
        if (self.main_mounted) return;
        try self.inline_flow.queueRawOp(alloc, "[\"add\",\"main\",\"s1\",null,{\"id\":\"main\",\"k\":\"col\",\"p\":{\"role\":\"reirin.main\",\"gap\":\"md\"},\"c\":[]}]");
        self.main_mounted = true;
    }

    pub fn resetTranscript(self: *Session, alloc: Allocator) void {
        if (self.main_mounted) {
            self.inline_flow.queueRawOp(alloc, "[\"del\",\"main\"]") catch {};
            self.main_mounted = false;
        }
        self.transcript.reset(alloc);
        self.ensureMainRegion(alloc) catch {};
    }

    pub fn emitLocalNotice(
        self: *Session,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        tone: []const u8,
        body: []const u8,
    ) !void {
        try self.openInline(alloc, out);
        try self.ensureMainRegion(alloc);
        var sink = FlowOpSink{ .alloc = alloc, .flow = &self.inline_flow };
        try self.transcript.emitLocalNotice(alloc, tone, body, &sink);
        try self.flushPending(alloc, out);
    }

    /// Synchronizes `main`, `dock`, `layer`, and optional `screen` surfaces
    /// and emits wire frames into `out` within available credits.
    /// Returns true if any wire bytes were appended to `out`.
    pub fn syncFrame(
        self: *Session,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        blocks: []const Value,
        active_turn_id: ?[]const u8,
        dock: chrome_projector.DockModel,
        layer: chrome_projector.LayerModel,
        screen: chrome_projector.ScreenModel,
    ) !bool {
        const start_len = out.items.len;
        try self.openInline(alloc, out);
        try self.ensureMainRegion(alloc);

        // 1. Project inline transcript (`main`) + native inline visuals.
        var inline_sink = FlowOpSink{ .alloc = alloc, .flow = &self.inline_flow };
        var vis_hook = VisualHook{ .session = self, .alloc = alloc };
        try self.transcript.sync(alloc, blocks, .{
            .dark = self.hello.dark,
            .reduce_motion = self.hello.reduce_motion,
            .active_turn_id = active_turn_id,
            .supports_settle = self.hello.features.settle,
        }, &inline_sink, &vis_hook);

        // 2. Project inline chrome (`dock` + `layer`).
        try self.chrome.sync(alloc, dock, layer, .{
            .sf_id = inline_surface_id,
            .supports_aside = self.hello.features.aside and self.hello.hasKind("prefs"),
            .reduce_motion = self.hello.reduce_motion or screen != .none,
            .supports_spinner = self.hello.hasKind("spinner"),
            .supports_shimmer = self.hello.hasKind("shimmer"),
        }, &inline_sink);

        // 3. Manage covering `screen` surface (`Ctrl+T`, `Ctrl+O`, `/crew`, diff approval).
        const desired_screen = ActiveScreen.fromModel(screen);
        if (desired_screen == .none) {
            if (self.active_screen != .none) {
                try self.closeScreen(alloc, out);
            }
        } else {
            if (self.active_screen != desired_screen) {
                if (self.active_screen != .none) {
                    try self.closeScreen(alloc, out);
                }
                try self.openScreen(alloc, out, screen);
            }
            var scr_sink = FlowOpSink{ .alloc = alloc, .flow = &self.screen_flow };
            try self.chrome.syncScreen(alloc, screen_surface_id, screen, &scr_sink);
        }

        // 4. Flush any new PNG blobs before frames referencing them, then flush frames.
        try self.flushPending(alloc, out);
        return out.items.len > start_len;
    }

    pub fn compileVisualNodeJson(
        self: *Session,
        alloc: Allocator,
        out: *std.ArrayList(u8),
        root_id: []const u8,
        block: Value,
        fullscreen: bool,
    ) !void {
        if (block != .object) return;
        const obj = block.object;
        const vid = if (obj.get("visual_id")) |v| if (v == .string) v.string else "vis" else "vis";
        const title = if (obj.get("title")) |v| if (v == .string) v.string else "" else "";
        const summary = if (obj.get("summary")) |v| if (v == .string) v.string else "" else "";
        const mode = if (obj.get("mode")) |v| if (v == .string) v.string else "passive" else "passive";
        const streaming = if (obj.get("streaming")) |v| (v == .bool and v.bool) else false;
        const closed = if (obj.get("closed")) |v| (v == .bool and v.bool) else false;
        const scene = obj.get("scene");

        var registrar = SessionBlobRegistrar{ .session = self, .alloc = alloc };
        try visual_bridge.compileVisualNode(alloc, out, root_id, scene, .{
            .surface_prefix = if (fullscreen) "sv" else "v",
            .visual_id = vid,
            .title = title,
            .summary = summary,
            .mode = mode,
            .streaming = streaming,
            .closed = closed,
            .dark = self.hello.dark,
            .fullscreen = fullscreen,
            .has_chart = self.hello.hasKind("chart"),
            .has_stats = self.hello.hasKind("stats"),
            .has_table = self.hello.hasKind("table"),
            .has_tree = self.hello.hasKind("tree"),
            .has_split = self.hello.hasKind("split"),
            .has_tabs = self.hello.hasKind("tabs"),
            .has_switch = self.hello.hasKind("switch"),
            .has_slider = self.hello.hasKind("slider"),
            .has_select = self.hello.hasKind("select"),
            .has_progress = self.hello.hasKind("progress"),
        }, &registrar);
    }

    fn openScreen(self: *Session, alloc: Allocator, out: *std.ArrayList(u8), model: chrome_projector.ScreenModel) !void {
        const title: []const u8 = switch (model) {
            .visual => |v| if (v.title.len > 0) v.title else "Visual",
            .full_transcript => |f| if (f.title.len > 0) f.title else "Transcript",
            .crew => "Crew",
            .file_approval => |a| if (a.title.len > 0) a.title else "Approval",
            .none => "reirin",
        };
        const before = out.items.len;
        try protocol.writeOpen(alloc, out, .{
            .id = screen_surface_id,
            .mode = chrome_projector.screen_mode,
            .title = title,
            .role = "reirin.screen",
            .font = if (self.hello.features.font) chrome_projector.screen_font else null,
            .listen = true,
            .closable = true,
        });
        self.recordWireSlice(alloc, "out", 'o', out.items[before..]);
        if (model == .full_transcript and self.hello.features.styles) {
            const style_before = out.items.len;
            try protocol.writeStylesheet(alloc, out, screen_surface_id, "reirin", session_stylesheet, self.hello.apc_limit, &self.chunk_counter);
            self.recordWireSlice(alloc, "out", 's', out.items[style_before..]);
        }
        self.chrome.resetScreen();
        self.active_screen = ActiveScreen.fromModel(model);
        self.screen_flow.reset(alloc);
    }

    fn closeScreen(self: *Session, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        if (self.active_screen == .none) return;
        const before = out.items.len;
        try protocol.writeClose(alloc, out, screen_surface_id, false);
        self.recordWireSlice(alloc, "out", 'x', out.items[before..]);
        self.active_screen = .none;
        self.chrome.resetScreen();
        self.screen_flow.reset(alloc);
    }

    pub fn flushPending(self: *Session, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        try self.blobs.flushWireMessages(alloc, out, self.hello.apc_limit, &self.chunk_counter);

        while (try self.inline_flow.takePendingFrameJson(alloc, inline_surface_id)) |frame| {
            defer alloc.free(frame.json);
            self.recorder.record(alloc, "out", 'f', true, frame.json);
            try protocol.writeChunkedApc(alloc, out, 'f', "", frame.json, self.hello.apc_limit, &self.chunk_counter);
        }
        if (self.active_screen != .none) {
            while (try self.screen_flow.takePendingFrameJson(alloc, screen_surface_id)) |frame| {
                defer alloc.free(frame.json);
                self.recorder.record(alloc, "out", 'f', true, frame.json);
                try protocol.writeChunkedApc(alloc, out, 'f', "", frame.json, self.hello.apc_limit, &self.chunk_counter);
            }
        }
    }

    pub fn feedInputByte(self: *Session, alloc: Allocator, byte: u8) !protocol.FeedResult {
        return self.input_parser.feed(alloc, byte);
    }

    pub fn flushPendingInputOnTimeout(self: *Session) ?protocol.ForwardSlice {
        return self.input_parser.flushPendingOnTimeout();
    }

    pub fn handleIncoming(
        self: *Session,
        alloc: Allocator,
        msg: protocol.IncomingMessage,
        out: *std.ArrayList(u8),
    ) !protocol.ParsedEvent {
        self.recorder.record(alloc, "in", msg.verb, true, msg.body);
        var parsed = try protocol.parseIncoming(alloc, msg);
        errdefer parsed.deinit();

        switch (parsed.event) {
            .ack => |ack| {
                if (std.mem.eql(u8, ack.sf, screen_surface_id)) {
                    self.screen_flow.onAck(ack.s);
                } else {
                    self.inline_flow.onAck(ack.s);
                }
                try self.flushPending(alloc, out);
            },
            .blobs_reply => |reply| {
                try self.blobs.handleBlobsReply(alloc, reply.have);
                try self.flushPending(alloc, out);
            },
            .theme => |t| {
                if (self.hello.dark != t.dark) {
                    self.hello.dark = t.dark;
                    self.theme_changed = true;
                }
            },
            .motion => |m| {
                self.hello.reduce_motion = m.reduce;
            },
            .visible => |v| {
                self.visible = v.visible;
            },
            .resize => |r| {
                self.hello.cols = r.cols;
                self.hello.cell_w = r.cell_w;
                self.hello.cell_h = r.cell_h;
                self.visible = r.visible;
                self.resize_changed = true;
            },
            .gone => |g| {
                self.transcript.handleGone(alloc, g.ids);
                for (g.ids) |id| {
                    if (std.mem.eql(u8, id, inline_surface_id)) {
                        self.inline_opened = false;
                        self.main_mounted = false;
                        self.chrome.reset();
                    } else if (std.mem.eql(u8, id, screen_surface_id)) {
                        if (self.active_screen != .none) self.screen_dismissed = true;
                        self.active_screen = .none;
                        self.chrome.resetScreen();
                    }
                }
            },
            else => {},
        }
        return parsed;
    }

    pub fn suspendInline(self: *Session, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        if (self.active_screen != .none) try self.closeScreen(alloc, out);
        if (!self.inline_opened or self.suspended) return;
        try self.inline_flow.queueRawOp(alloc, "[\"suspend\"]");
        self.suspended = true;
        try self.flushPending(alloc, out);
    }

    pub fn resumeInline(self: *Session, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        if (!self.inline_opened) {
            try self.openInline(alloc, out);
            return;
        }
        if (!self.suspended) return;
        try self.inline_flow.queueRawOp(alloc, "[\"resume\"]");
        self.suspended = false;
        try self.flushPending(alloc, out);
    }

    pub fn closeAll(self: *Session, alloc: Allocator, out: *std.ArrayList(u8)) !void {
        if (self.active_screen != .none) {
            try self.closeScreen(alloc, out);
        }
        if (self.inline_opened) {
            const before = out.items.len;
            try protocol.writeClose(alloc, out, inline_surface_id, true);
            self.recordWireSlice(alloc, "out", 'x', out.items[before..]);
            self.inline_opened = false;
            self.main_mounted = false;
        }
        if (self.tmux_title_disabled) {
            probe.restoreTmuxAllowSetTitle(alloc, io_mod.getenv("TMUX_PANE"));
            self.tmux_title_disabled = false;
        }
    }

    fn recordWireSlice(self: *Session, alloc: Allocator, dir: []const u8, verb: u8, wire: []const u8) void {
        if (self.recorder.file == null) return;
        // Strip `\x1b_tsp;<v>;` prefix and `\x1b\\` suffix for clean JSONL body recording.
        if (wire.len > 10 and std.mem.startsWith(u8, wire, "\x1b_tsp;") and std.mem.endsWith(u8, wire, "\x1b\\")) {
            self.recorder.record(alloc, dir, verb, true, wire[8 .. wire.len - 2]);
        }
    }

    const FlowOpSink = struct {
        alloc: Allocator,
        flow: *protocol.CreditsFlow,
        pub fn pushRawOp(self: *FlowOpSink, op_json: []const u8) !void {
            try self.flow.queueRawOp(self.alloc, op_json);
        }
    };

    const SessionBlobRegistrar = struct {
        session: *Session,
        alloc: Allocator,
        pub fn registerPng(self: *SessionBlobRegistrar, png_bytes: []const u8) ![64]u8 {
            return self.session.blobs.registerBlob(self.alloc, "image/png", png_bytes, self.session.blob_dir);
        }
        pub fn registerSvg(self: *SessionBlobRegistrar, svg_bytes: []const u8) ![64]u8 {
            return self.session.blobs.registerBlob(self.alloc, "image/svg+xml", svg_bytes, self.session.blob_dir);
        }
    };

    const VisualHook = struct {
        session: *Session,
        alloc: Allocator,
        pub fn writeVisualNodeJson(self: *VisualHook, alloc: Allocator, out: *std.ArrayList(u8), node_id: []const u8, block: Value) !void {
            try self.session.compileVisualNodeJson(alloc, out, node_id, block, false);
        }
    };
};

pub fn applyNativeEditorSplice(
    alloc: Allocator,
    current_text: []const u8,
    from_u16: usize,
    to_u16: usize,
    replacement: []const u8,
    cursor_u16: usize,
    expected_len_u16: usize,
) !?struct { text: []u8, cursor_byte: usize } {
    if (utf16.utf16Len(current_text) != expected_len_u16) return null;
    const next_text = try utf16.spliceUtf16(alloc, current_text, from_u16, to_u16, replacement);
    const next_cursor = utf16.utf16OffsetToByte(next_text, cursor_u16);
    return .{ .text = next_text, .cursor_byte = next_cursor };
}

test "Session opens inline surface, streams frames with credits, toggles screen surface, and closes cleanly" {
    const hello = try protocol.HelloReply.defaultAssumed(std.testing.allocator, 120);
    var session = try Session.init(std.testing.allocator, hello, false, null);
    defer session.deinit(std.testing.allocator);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    var blocks = try std.json.parseFromSlice(Value, std.testing.allocator, "[{\"block_id\":\"a1\",\"kind\":\"assistant\",\"turn_id\":\"t1\",\"text\":\"Hi\"}]", .{});
    defer blocks.deinit();

    const emitted = try session.syncFrame(
        std.testing.allocator,
        &out,
        blocks.value.array.items,
        "t1",
        .{ .editor_text = "hello", .editor_cursor_u16 = 5 },
        .none,
        .none,
    );
    try std.testing.expect(emitted);
    try std.testing.expect(std.mem.find(u8, out.items, "\"mode\":\"inline\"") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"font\":\"sans\"") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"id\":\"dock.ed\"") != null);

    // The same archive mounts each time a fresh screen is opened.
    const block_items = blocks.value.array.items;
    const dock: chrome_projector.DockModel = .{ .editor_text = "hello", .editor_cursor_u16 = 5 };
    const archive: chrome_projector.ScreenModel = .{ .full_transcript = .{ .title = "Full", .blocks = block_items } };
    for (0..2) |index| {
        out.clearRetainingCapacity();
        _ = try session.syncFrame(std.testing.allocator, &out, block_items, "t1", dock, .none, archive);
        try std.testing.expect(std.mem.find(u8, out.items, "\"id\":\"s_scr\"") != null);
        try std.testing.expect(std.mem.find(u8, out.items, "\"mode\":\"screen\"") != null);
        try std.testing.expect(std.mem.find(u8, out.items, "\"role\":\"reirin.transcript-viewer\"") != null);
        try std.testing.expect(std.mem.find(u8, out.items, "\"head\":\"Turn 1\"") != null);
        if (index == 0) _ = try session.syncFrame(std.testing.allocator, &out, block_items, "t1", dock, .none, .none);
    }

    // Acknowledge frame 1 via incoming event.
    var ack_msg: protocol.IncomingMessage = .{
        .verb = 'e',
        .body = try std.testing.allocator.dupe(u8, "{\"ev\":\"ack\",\"sf\":\"s1\",\"s\":1}"),
    };
    defer ack_msg.deinit(std.testing.allocator);
    out.clearRetainingCapacity();
    var ev = try session.handleIncoming(std.testing.allocator, ack_msg, &out);
    defer ev.deinit();
    try std.testing.expectEqual(@as(u64, 1), ev.event.ack.s);

    // Close all cleanly emits close for screen (`keep:false`) and inline (`keep:true`).
    out.clearRetainingCapacity();
    try session.closeAll(std.testing.allocator, &out);
    try std.testing.expect(std.mem.find(u8, out.items, "\"id\":\"s_scr\",\"keep\":false") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"id\":\"s1\",\"keep\":true") != null);
}

test "applyNativeEditorSplice verifies UTF-16 length guard and maps cursor" {
    const ok = (try applyNativeEditorSplice(std.testing.allocator, "hi\xe4\xb8\xad!", 2, 3, "OK", 4, 4)).?;
    defer std.testing.allocator.free(ok.text);
    try std.testing.expectEqualStrings("hiOK!", ok.text);
    try std.testing.expectEqual(@as(usize, 4), ok.cursor_byte);

    // Stale length (keys in flight) is safely ignored.
    const stale = try applyNativeEditorSplice(std.testing.allocator, "hi!", 0, 1, "X", 1, 99);
    try std.testing.expect(stale == null);
}
