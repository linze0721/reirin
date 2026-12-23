//! Runtime bridge connecting `App` (`daemon_app` / `daemon_render` /
//! `daemon_footer` / `daemon_surfaces` / `daemon_input`) to `tsp.session.Session`.
//! Keeps all TSP view-model extraction and two-way event dispatch in one
//! cohesive module so existing daemon client files need only small hooks.
const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const ui_wake = @import("../../core/shared/ui_wake.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const ui_render = @import("../render.zig");
const daemon_footer = @import("../daemon_footer.zig");
const daemon_surfaces = @import("../daemon_surfaces.zig");
const daemon_catalogs = @import("../daemon_catalogs.zig");
const daemon_input = @import("../daemon_input.zig");
const render_input = @import("../footer/render_input.zig");
const protocol = @import("protocol.zig");
const utf16 = @import("utf16.zig");
const visual_bridge = @import("visual_bridge.zig");
const chrome_projector = @import("chrome_projector.zig");
const session_mod = @import("session.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn Runtime(comptime App: type) type {
    return struct {
        const Footer = daemon_footer.Runtime(App);
        const Surfaces = daemon_surfaces.Runtime(App);
        const Catalogs = daemon_catalogs.Runtime(App);
        const Input = daemon_input.Runtime(App);

        pub fn writeBytes(app: *App, bytes: []const u8) !void {
            if (bytes.len == 0) return;
            try app.shell.stdout_file.writeStreamingAll(io_mod.getIo(), bytes);
        }

        pub fn openInline(app: *App) !void {
            const session = if (app.tsp) |*s| s else return;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(app.alloc);
            try session.openInline(app.alloc, &out);
            try writeBytes(app, out.items);
        }

        /// `topic` is an internal notice slug; it never reaches the inline transcript.
        pub fn emitLocalNotice(app: *App, tone: []const u8, topic: []const u8, body: []const u8) !void {
            _ = topic;
            const session = if (app.tsp) |*s| s else return;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(app.alloc);
            try session.emitLocalNotice(app.alloc, &out, tone, body);
            try writeBytes(app, out.items);
        }

        pub fn suspendInline(app: *App) !void {
            const session = if (app.tsp) |*s| s else return;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(app.alloc);
            try session.suspendInline(app.alloc, &out);
            try writeBytes(app, out.items);
        }

        pub fn resumeInline(app: *App) !void {
            const session = if (app.tsp) |*s| s else return;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(app.alloc);
            try session.resumeInline(app.alloc, &out);
            try writeBytes(app, out.items);
        }

        pub fn closeAndDrain(app: *App) void {
            const session = if (app.tsp) |*s| s else return;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(app.alloc);
            session.closeAll(app.alloc, &out) catch {};
            writeBytes(app, out.items) catch {};

            // Drain any in-flight terminal events briefly so they never leak to the shell.
            const deadline = io_mod.milliTimestamp() + 30;
            var scratch: [256]u8 = undefined;
            while (io_mod.milliTimestamp() < deadline) {
                const polled = app.terminal.pollInput(10) catch break;
                if (polled.closed() or !polled.readable) break;
                const n = app.terminal.read(&scratch) catch break;
                if (n == 0) break;
            }
        }

        /// Projects current SessionStore + footer + surfaces + screens onto TSP
        /// and flushes frames within credits. Returns true when committed.
        pub fn commitFrame(app: *App) !bool {
            const session = if (app.tsp) |*s| s else return false;
            var attempt = (try app.shell.render_requests.beginAttempt()) orelse return false;
            defer attempt.deinit();

            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            const a = arena.allocator();

            const snap = app.snapshot();
            const blocks: []const Value = if (snap) |s| blk: {
                if (s == .object) {
                    if (s.object.get("blocks")) |b| if (b == .array) break :blk b.array.items;
                }
                break :blk &.{};
            } else &.{};

            const active_turn_id: ?[]const u8 = if (snap) |s| blk: {
                if (s == .object) {
                    if (s.object.get("status")) |st| if (st == .object) {
                        const phase = jsonStr(st.object.get("phase")) orelse "idle";
                        if (!std.mem.eql(u8, phase, "idle")) {
                            break :blk jsonStr(st.object.get("turn_id"));
                        }
                    };
                }
                break :blk null;
            } else null;

            var ctx = try Footer.context(app);
            const pending_sub_id = pendingSubmissionId(app);
            ctx.pending_prompt_activity = ctx.pending_prompt_activity or (pending_sub_id != null and !ctx.pending_prompt_auth);
            const dock = try buildDockModel(app, a, ctx);
            const layer = try buildLayerModel(app, a, ctx);
            const screen = try buildScreenModel(app, a, session, blocks);

            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(app.alloc);
            _ = try session.syncFrame(app.alloc, &out, blocks, active_turn_id, dock, layer, screen);
            try writeBytes(app, out.items);

            Input.footer_committed(app, true, ctx.file_query_active);
            if (pending_sub_id) |id| {
                if (app.render.pending_submission_frame_id != id) {
                    app.render.pending_submission_frame_id = id;
                    ui_wake.notify();
                }
            }
            attempt.commit(.{});
            try Footer.after_commit(app, true, ctx.danger_status.len > 0);
            app.shell.has_committed_frame = true;
            return true;
        }

        fn pendingSubmissionId(app: *App) ?u64 {
            if (comptime !@hasField(App, "intents")) return null;
            if (!app.terminal_started or app.running()) return null;
            const state = &app.intents;
            if (state.awaiting_auth) |sub| return sub.id;
            if (state.head == state.queue.items.len) return null;
            return switch (state.queue.items[state.head]) {
                .command, .visual_action => null,
                .submission => |sub| if (sub.mode == .prompt or sub.mode == .background) sub.id else null,
            };
        }

        pub fn handleIncomingMessage(app: *App, msg: protocol.IncomingMessage) anyerror!void {
            const session = if (app.tsp) |*s| s else return;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(app.alloc);

            var parsed = try session.handleIncoming(app.alloc, msg, &out);
            defer parsed.deinit();
            try writeBytes(app, out.items);

            if (session.theme_changed) {
                session.theme_changed = false;
                ui_render.initTheme(!session.hello.dark, null);
                app.shell.render_requests.request(.transcript);
                app.shell.render_requests.request(.footer);
            }
            if (session.resize_changed) {
                session.resize_changed = false;
                app.shell.layout.cols = session.hello.cols;
                app.shell.render_requests.request(.resize);
            }

            switch (parsed.event) {
                .ack, .theme, .visible, .resize, .blobs_reply, .hello_reply, .error_event, .unknown => {},
                .motion => app.shell.render_requests.request(.footer),
                .gone => {
                    if (!session.inline_opened) {
                        try openInline(app);
                        app.shell.render_requests.request(.first_frame);
                    }
                    if (session.screen_dismissed) {
                        session.screen_dismissed = false;
                        try dismissScreen(app);
                    }
                },
                .edit => |ed| try handleNativeEdit(app, ed.id, ed.from, ed.to, ed.text, ed.cursor, ed.len),
                .undo => |u| try handleNativeUndo(app, u.id),
                .send => |s| try handleNativeSend(app, s.id, s.text),
                .focus => app.shell.render_requests.request(.footer),
                .action => |a_ev| {
                    if (visual_bridge.decodeTspEvent("action", a_ev.id, a_ev.act, a_ev.item, a_ev.value_json)) |vev| {
                        try handleVisualEvent(app, vev);
                        return;
                    }
                    try handleChromeEventJson(app, msg.body);
                },
                .change => |c_ev| {
                    if (visual_bridge.decodeTspEvent("change", c_ev.id, null, c_ev.item, c_ev.value_json)) |vev| {
                        try handleVisualEvent(app, vev);
                        return;
                    }
                    try handleChromeEventJson(app, msg.body);
                },
                .select => |s_ev| {
                    if (visual_bridge.decodeTspEvent("select", s_ev.id, null, s_ev.item, s_ev.values_json)) |vev| {
                        try handleVisualEvent(app, vev);
                        return;
                    }
                    try handleChromeEventJson(app, msg.body);
                },
                .activate => |act_ev| {
                    if (visual_bridge.decodeTspEvent("activate", act_ev.id, null, act_ev.item, act_ev.values_json)) |vev| {
                        try handleVisualEvent(app, vev);
                        return;
                    }
                    try handleChromeEventJson(app, msg.body);
                },
                .toggle => |t_ev| {
                    const open_json: ?[]const u8 = if (t_ev.open) |o|
                        (if (o) "true" else "false")
                    else if (t_ev.collapsed) |c|
                        (if (c) "false" else "true")
                    else
                        null;
                    if (visual_bridge.decodeTspEvent("toggle", t_ev.id, null, t_ev.item, open_json)) |vev| {
                        try handleVisualEvent(app, vev);
                        return;
                    }
                    try handleChromeEventJson(app, msg.body);
                },
            }
        }

        fn handleNativeEdit(
            app: *App,
            node_id: []const u8,
            from_u16: usize,
            to_u16: usize,
            replacement: []const u8,
            cursor_u16: usize,
            expected_len_u16: usize,
        ) !void {
            if (std.mem.eql(u8, node_id, "dock.ed") or std.mem.eql(u8, node_id, "layer.cat.q")) {
                const edit = &app.input_runtime.edit_state;
                const applied = (try session_mod.applyNativeEditorSplice(
                    app.alloc,
                    edit.input.items,
                    from_u16,
                    to_u16,
                    replacement,
                    cursor_u16,
                    expected_len_u16,
                )) orelse return;
                defer app.alloc.free(applied.text);

                const text_changed = !std.mem.eql(u8, edit.input.items, applied.text);
                if (text_changed) {
                    const start_byte = utf16.utf16OffsetToByte(edit.input.items, @min(from_u16, to_u16));
                    const end_byte = @max(start_byte, utf16.utf16OffsetToByte(edit.input.items, @max(from_u16, to_u16)));
                    const cursor_before = edit.cursor;
                    var prepared = try app.input_runtime.edit_history.prepare(
                        app.alloc,
                        start_byte,
                        edit.input.items[start_byte..end_byte],
                        replacement,
                        cursor_before,
                        applied.cursor_byte,
                    );
                    errdefer prepared.deinit(app.alloc);

                    // Keep atomic entity spans consistent when edits alter text.
                    const delta: isize = @as(isize, @intCast(replacement.len)) - @as(isize, @intCast(end_byte - start_byte));
                    adjustEntitiesForSplice(&app.input_runtime.entities, app.alloc, start_byte, end_byte, delta);

                    try edit.setText(app.alloc, applied.text);
                    app.input_runtime.edit_history.commit(app.alloc, &prepared);
                    app.draft_edited();
                }
                _ = edit.setCursor(applied.cursor_byte);
                app.shell.render_requests.request(.footer);
                return;
            }
            if (std.mem.eql(u8, node_id, "layer.q.in")) {
                // Freeform question input edits route into question_prompt editor.
                if (Surfaces.question_freeform_selected(app)) {
                    const qp = &app.surfaces.question_prompt;
                    if (qp.current_index < qp.entries.items.len) {
                        const entry = &qp.entries.items[qp.current_index];
                        const applied = (try session_mod.applyNativeEditorSplice(
                            app.alloc,
                            entry.freeform_buffer.items,
                            from_u16,
                            to_u16,
                            replacement,
                            cursor_u16,
                            expected_len_u16,
                        )) orelse return;
                        defer app.alloc.free(applied.text);
                        entry.freeform_buffer.clearRetainingCapacity();
                        try entry.freeform_buffer.appendSlice(app.alloc, applied.text);
                        entry.freeform_cursor = applied.cursor_byte;
                        app.shell.render_requests.request(.footer);
                    }
                }
            }
        }

        fn handleNativeUndo(app: *App, node_id: []const u8) !void {
            if (!std.mem.eql(u8, node_id, "dock.ed")) return;
            if (Surfaces.active(app)) return;
            if (try app.input_runtime.undoState().undo(app.alloc)) {
                app.draft_edited();
                app.shell.render_requests.request(.footer);
            }
        }

        fn handleNativeSend(app: *App, node_id: []const u8, text: []const u8) !void {
            if (!std.mem.eql(u8, node_id, "dock.ed")) return;
            if (Surfaces.active(app)) return;
            const trimmed = std.mem.trim(u8, text, " \t\r\n");
            if (trimmed.len == 0) return;

            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            var draft_obj: std.json.ObjectMap = .empty;
            try draft_obj.put(a, "text", .{ .string = trimmed });
            try draft_obj.put(a, "attachments", .{ .array = std.json.Array.init(a) });
            try draft_obj.put(a, "skills", .{ .array = std.json.Array.init(a) });
            _ = try app.submit_draft(if (app.running()) .steer else .prompt, .{ .object = draft_obj });
            app.shell.render_requests.request(.footer);
            ui_wake.notify();
        }

        fn handleVisualEvent(app: *App, ev: visual_bridge.VisualEvent) !void {
            switch (ev) {
                .open_fullscreen => |open| {
                    try Surfaces.open_visual_viewer(app, open.visual_id);
                    app.shell.render_requests.request(.modal);
                },
                .dispatch => |disp| {
                    const session_id = app.session_id() orelse return;
                    const blk = findVisualBlockForApp(app, disp.visual_id);
                    const is_live_visual = if (blk) |b|
                        (if (b.object.get("streaming")) |st| (st == .bool and st.bool) else false) or
                            (if (b.object.get("tick_ms")) |tm| (tm == .integer and tm.integer > 0) else false)
                    else
                        false;
                    // Continuous slider/control changes and interactions on streaming/ticking visuals
                    // omit base_rev so rapid drags/clicks never drop on StaleRevision.
                    const use_base_rev = !std.mem.eql(u8, disp.event_kind, "change") and !is_live_visual;
                    const base_rev: ?u64 = if (use_base_rev) findVisualRev(app, disp.visual_id) else null;
                    var arena = std.heap.ArenaAllocator.init(app.alloc);
                    defer arena.deinit();
                    const a = arena.allocator();
                    var event_name = disp.event_kind;
                    var payload: std.json.ObjectMap = .empty;
                    if (std.mem.eql(u8, disp.event_kind, "change")) {
                        if (blk) |b| if (b.object.get("scene")) |scene_val| {
                            if (findControlActionInScene(scene_val, disp.control_id, 0)) |action_obj| {
                                if (std.mem.eql(u8, jsonStr(action_obj.get("kind")) orelse "", "dispatch")) {
                                    if (jsonStr(action_obj.get("event"))) |ev_str| event_name = ev_str;
                                    if (action_obj.get("payload")) |ap| if (ap == .object) {
                                        var it = ap.object.iterator();
                                        while (it.next()) |entry| {
                                            try payload.put(a, entry.key_ptr.*, entry.value_ptr.*);
                                        }
                                    };
                                }
                            }
                        };
                    }
                    try payload.put(a, "event", .{ .string = event_name });
                    try payload.put(a, "control", .{ .string = disp.control_id });
                    try payload.put(a, "control_id", .{ .string = disp.control_id });
                    try payload.put(a, "node_id", .{ .string = disp.control_id });
                    if (disp.value_json) |vj| {
                        const parsed = std.json.parseFromSliceLeaky(Value, a, vj, .{}) catch Value{ .string = vj };
                        try payload.put(a, "value", parsed);
                    }
                    if (base_rev) |rev| {
                        _ = try app.send("_reirin/visual/dispatch", .{
                            .session_id = session_id,
                            .visual_id = disp.visual_id,
                            .event = event_name,
                            .control_id = disp.control_id,
                            .payload = Value{ .object = payload },
                            .base_rev = rev,
                        });
                    } else {
                        _ = try app.send("_reirin/visual/dispatch", .{
                            .session_id = session_id,
                            .visual_id = disp.visual_id,
                            .event = event_name,
                            .control_id = disp.control_id,
                            .payload = Value{ .object = payload },
                        });
                    }
                },
                .submit => |sub| {
                    const rev = findVisualRev(app, sub.visual_id);
                    const interaction_id = findVisualInteractionId(app, sub.visual_id);
                    var arena = std.heap.ArenaAllocator.init(app.alloc);
                    defer arena.deinit();
                    const a = arena.allocator();
                    const payload = if (sub.payload_json) |pj|
                        std.json.parseFromSliceLeaky(Value, a, pj, .{}) catch Value{ .object = .empty }
                    else
                        Value{ .object = .empty };

                    var action: std.json.ObjectMap = .empty;
                    try action.put(a, "visual_id", .{ .string = sub.visual_id });
                    try action.put(a, "state_rev", .{ .integer = std.math.cast(i64, rev) orelse std.math.maxInt(i64) });
                    try action.put(a, "action_id", .{ .string = sub.action_id });
                    try action.put(a, "label", .{ .string = sub.label });
                    try action.put(a, "payload", payload);

                    if (interaction_id) |iid| {
                        if (app.session_id()) |sid| {
                            _ = try app.send("_reirin/interaction/respond", .{
                                .session_id = sid,
                                .interaction_id = iid,
                                .value = Value{ .object = action },
                            });
                        }
                    } else {
                        try app.submit_visual_action(if (app.running()) .steer else .prompt, .{ .object = action });
                    }
                    if (Surfaces.visual_open(app)) try Surfaces.close_visual_viewer(app);
                    app.shell.render_requests.request(.footer);
                },
            }
        }

        fn handleChromeEventJson(app: *App, body: []const u8) !void {
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            const ev = (try chrome_projector.decodeEventJson(arena.allocator(), body)) orelse return;
            switch (ev) {
                .status_click => |act| {
                    if (std.mem.eql(u8, act, "model")) {
                        _ = try Catalogs.open(app, "model_picker");
                    } else if (std.mem.eql(u8, act, "settings")) {
                        _ = try Catalogs.open(app, "settings");
                    } else if (std.mem.eql(u8, act, "visual")) {
                        try Surfaces.open_visual_viewer(app, null);
                    } else if (std.mem.eql(u8, act, "permission")) {
                        try app.execute_command("/permissions");
                    }
                    app.shell.render_requests.request(.footer);
                },
                .composer_send => {
                    try @import("../daemon_input.zig").Runtime(App).loop_handle_byte(app, '\r');
                },
                .activity_skip => {
                    _ = try Surfaces.route_input(app, .{ .raw = .{ .byte = '\r' } });
                    app.shell.render_requests.request(.footer);
                },
                .completion_select => |item_id| {
                    const idx = std.fmt.parseInt(usize, item_id, 10) catch return;
                    switch (app.input_runtime.picker.inlinePickerTriggerKind(&app.input_runtime.edit_state) orelse .slash) {
                        .file => app.input_runtime.picker.file_completion_index = idx,
                        .model => app.input_runtime.picker.model_completion_index = idx,
                        .provider => app.input_runtime.picker.provider_column_index = idx,
                        .slash, .skill => app.input_runtime.picker.slash_completion_index = idx,
                    }
                    app.shell.render_requests.request(.footer);
                },
                .completion_activate => |item_id| {
                    const idx = std.fmt.parseInt(usize, item_id, 10) catch return;
                    switch (app.input_runtime.picker.inlinePickerTriggerKind(&app.input_runtime.edit_state) orelse .slash) {
                        .file => app.input_runtime.picker.file_completion_index = idx,
                        .model => app.input_runtime.picker.model_completion_index = idx,
                        .provider => app.input_runtime.picker.provider_column_index = idx,
                        .slash, .skill => app.input_runtime.picker.slash_completion_index = idx,
                    }
                    // Route Tab to commit the selected completion via the existing pipeline.
                    try @import("../daemon_input.zig").Runtime(App).loop_handle_byte(app, '\t');
                },
                .approval_decision => |dec| {
                    // Map click on Allow / Always / Deny directly onto existing approval shortcuts.
                    const key: u8 = switch (dec.decision) {
                        .allow => if (dec.scope != null and std.mem.eql(u8, dec.scope.?, "always")) '2' else '1',
                        .always => '2',
                        .deny => '3',
                    };
                    _ = try Surfaces.route_input(app, .{ .raw = .{ .byte = key } });
                    app.shell.render_requests.request(.footer);
                },
                .question_select => |item_id| {
                    if (std.fmt.parseInt(usize, item_id, 10)) |idx| {
                        const qp = &app.surfaces.question_prompt;
                        if (qp.current_index < qp.entries.items.len) {
                            const entry = &qp.entries.items[qp.current_index];
                            if (idx < entry.options.items.len) {
                                entry.choice_index = idx;
                                app.shell.render_requests.request(.footer);
                            }
                        }
                    } else |_| {}
                },
                .question_activate => |item_id| {
                    if (std.fmt.parseInt(usize, item_id, 10)) |idx| {
                        const qp = &app.surfaces.question_prompt;
                        if (qp.current_index < qp.entries.items.len) {
                            const entry = &qp.entries.items[qp.current_index];
                            if (idx < entry.options.items.len) entry.choice_index = idx;
                        }
                    } else |_| {}
                    _ = try Surfaces.route_input(app, .{ .raw = .{ .byte = '\r' } });
                },
                .question_submit => {
                    _ = try Surfaces.route_input(app, .{ .raw = .{ .byte = '\r' } });
                },
                .question_cancel => {
                    _ = try Surfaces.route_input(app, .{ .action = .{ .action = .escape } });
                },
                .catalog_tab => {
                    _ = try Surfaces.route_input(app, .{ .raw = .{ .byte = '\t' } });
                },
                .catalog_select => {
                    app.shell.render_requests.request(.footer);
                },
                .catalog_activate => {
                    _ = try Surfaces.route_input(app, .{ .raw = .{ .byte = '\r' } });
                },
                .catalog_close => {
                    _ = try Surfaces.route_input(app, .{ .action = .{ .action = .escape } });
                },
                .crew_tab => |tab_id| {
                    const page_byte: u8 = if (std.mem.eql(u8, tab_id, "fortress"))
                        '1'
                    else if (std.mem.eql(u8, tab_id, "party"))
                        '2'
                    else if (std.mem.eql(u8, tab_id, "quests"))
                        '3'
                    else if (std.mem.eql(u8, tab_id, "hall"))
                        '4'
                    else
                        '5';
                    _ = try Surfaces.route_input(app, .{ .raw = .{ .byte = page_byte } });
                },
                .crew_select => {},
                .focus_request => {
                    app.shell.render_requests.request(.footer);
                },
            }
        }

        /// Clears whichever view owned the screen surface after Tern closed it
        /// natively (screen bar close or Esc).
        fn dismissScreen(app: *App) !void {
            if (Surfaces.visual_open(app)) {
                try Surfaces.close_visual_viewer(app);
            } else if (Surfaces.crew_open(app)) {
                _ = try Surfaces.crew_dismiss(app);
            } else if (app.terminal.fullTranscriptScreenActive()) {
                app.terminal.alternate_screen_owner = .none;
            } else {
                _ = try Surfaces.route_input(app, .{ .action = .{ .action = .escape } });
            }
            app.shell.render_requests.request(.footer);
        }

        // -------------------------------------------------------------------
        // View-model builders (pure structured data -> chrome_projector)
        // -------------------------------------------------------------------

        fn buildDockModel(app: *App, a: Allocator, ctx: render_input.RenderContext) !chrome_projector.DockModel {
            const edit = &app.input_runtime.edit_state;
            const text = edit.input.items;
            const cursor_u16 = utf16.byteOffsetToUtf16(text, edit.cursor);
            const anchor_u16: ?usize = if (edit.selection_anchor) |anc| utf16.byteOffsetToUtf16(text, anc) else null;

            // Entity decorations: highlight pasted blocks, image badges, and $skill tokens.
            var decors: std.ArrayList(chrome_projector.EditorDecor) = .empty;
            for (app.input_runtime.entities.pasted_blocks.items) |blk| {
                if (blk.span.raw_end <= text.len) {
                    try decors.append(a, .{
                        .from_u16 = utf16.byteOffsetToUtf16(text, blk.span.raw_start),
                        .to_u16 = utf16.byteOffsetToUtf16(text, blk.span.raw_end),
                        .style = "accent",
                    });
                }
            }
            for (app.input_runtime.entities.image_tokens.items) |img| {
                if (img.span.raw_end <= text.len) {
                    try decors.append(a, .{
                        .from_u16 = utf16.byteOffsetToUtf16(text, img.span.raw_start),
                        .to_u16 = utf16.byteOffsetToUtf16(text, img.span.raw_end),
                        .style = "info",
                    });
                }
            }
            for (app.input_runtime.entities.skill_tokens.items) |sk| {
                if (sk.raw_end <= text.len) {
                    try decors.append(a, .{
                        .from_u16 = utf16.byteOffsetToUtf16(text, sk.raw_start),
                        .to_u16 = utf16.byteOffsetToUtf16(text, sk.raw_end),
                        .style = "accent",
                    });
                }
            }

            // Queued prompts (steering + follow-up).
            var queued: std.ArrayList([]const u8) = .empty;
            for (ctx.steering_messages) |m| try queued.append(a, m);
            for (ctx.follow_up_messages) |m| try queued.append(a, m);

            // Activity indicator (clocked natively by Tern).
            var activity_label: ?[]const u8 = null;
            var activity_age_ms: ?i64 = null;
            var activity_marker: []const u8 = "·";
            var activity_skip_label: ?[]const u8 = null;
            if (admissionSkipInfo(app)) |skip_info| {
                activity_label = skip_info.label;
                activity_skip_label = skip_info.skip_label;
            } else if (ctx.compaction.operation) |op| {
                if (op.active()) {
                    activity_label = i18n.ui_misc.text(app.locale, .tsp_compacting_context);
                    if (ctx.now_ms >= op.started_at_ms) activity_age_ms = ctx.now_ms - op.started_at_ms;
                }
            } else if (ctx.stream.active or ctx.pending_prompt_activity) {
                activity_label = switch (ctx.stream.phase) {
                    .thinking => if (ctx.turn_status.planning) i18n.output.text(app.locale, .activity_planning) else i18n.output.text(app.locale, .activity_thinking),
                    .generating => i18n.output.text(app.locale, .activity_answering),
                    .running => i18n.output.text(app.locale, .activity_running),
                    .waiting_for_subagent => i18n.ui_misc.text(app.locale, .tsp_waiting_for_subagent),
                };
                if (ctx.stream.phase == .running) activity_marker = "▸";
                if (ctx.stream.turn_started_ms > 0 and ctx.now_ms >= ctx.stream.turn_started_ms) {
                    activity_age_ms = ctx.now_ms - ctx.stream.turn_started_ms;
                }
            }
            // Banner (disconnect, danger warning, compaction notice).
            var banner_tone: ?[]const u8 = null;
            var banner_text: ?[]const u8 = null;
            if (app.connection_state == .disconnected or app.connection_state == .reconnecting) {
                banner_tone = "warning";
                banner_text = i18n.ui_misc.text(app.locale, .tsp_reconnecting);
            } else if (ctx.danger_status.len > 0) {
                banner_tone = "warning";
                banner_text = ctx.danger_status;
            } else if (app.render.footer.compaction_notice) |cn| {
                banner_tone = switch (cn.tone) {
                    .danger => "error",
                    .warning => "warning",
                    else => "info",
                };
                banner_text = cn.text;
            }

            // Status bar segments with priority-based narrow-pane trimming.
            var segs: std.ArrayList(chrome_projector.StatusSeg) = .empty;
            if (ctx.model.len > 0) {
                try segs.append(a, .{
                    .id = "model",
                    .text = compactModelLabel(ctx.model),
                    .priority = 6,
                    .min_w = "10ch",
                    .click_act = "model",
                });
            }
            if (ctx.statusline.git_branch) |br| {
                if (br.len > 0) {
                    try segs.append(a, .{
                        .id = "branch",
                        .text = br,
                        .icon = "branch",
                        .priority = 3,
                    });
                }
            }
            if (ctx.permission_mode != .ask) {
                try segs.append(a, .{
                    .id = "perm",
                    .text = switch (ctx.permission_mode) {
                        .auto => i18n.ui_misc.text(app.locale, .permission_auto),
                        .full_access => i18n.ui_misc.text(app.locale, .permission_full_access),
                        .ask => i18n.ui_misc.text(app.locale, .permission_ask),
                    },
                    .tone = if (ctx.permission_mode == .full_access) "warning" else null,
                    .priority = 5,
                    .click_act = "permission",
                });
            }
            if (ctx.model_supports_effort and ctx.effort != .auto) {
                try segs.append(a, .{
                    .id = "effort",
                    .text = @tagName(ctx.effort),
                    .priority = 3,
                });
            }
            if (ctx.fast_indicator_active) {
                try segs.append(a, .{
                    .id = "fast",
                    .text = "fast",
                    .tone = "accent",
                    .priority = 2,
                });
            }
            if (ctx.statusline.context_total) |total| {
                if (total > 0) {
                    const pct = @min(@as(u64, 100), (ctx.statusline.context_used * 100) / total);
                    const ctx_label = try std.fmt.allocPrint(a, "{d}%", .{pct});
                    try segs.append(a, .{
                        .id = "ctx",
                        .text = ctx_label,
                        .tone = if (pct >= 90) "error" else if (pct >= 75) "warning" else null,
                        .side_right = true,
                        .priority = 4,
                    });
                }
            }
            if (ctx.background.count > 0) {
                const bg_label = try i18n.ui_misc.allocPrint(a, app.locale, .tsp_bg_count, .{ctx.background.count});
                try segs.append(a, .{
                    .id = "bg",
                    .text = bg_label,
                    .tone = "info",
                    .side_right = true,
                    .priority = 3,
                });
            }
            if (hasBlockingVisualBlock(app)) {
                try segs.append(a, .{
                    .id = "visual",
                    .text = i18n.ui_misc.text(app.locale, .tsp_visual),
                    .tone = "warning",
                    .side_right = true,
                    .priority = 4,
                    .click_act = "visual",
                });
            }

            const is_admission_skip = admissionSkipInfo(app) != null;
            const blocking_surface = Surfaces.active(app) and !is_admission_skip;
            return .{
                .motion_level = app.shell.render_requests.motion_level,
                .activity_marker = activity_marker,
                .activity_label = activity_label,
                .activity_age_ms = activity_age_ms,
                .activity_skip_label = activity_skip_label,
                .banner_tone = banner_tone,
                .banner_text = banner_text,
                .queued_prompts = queued.items,
                .composer_visible = ctx.composer_visible or is_admission_skip,
                .editor_text = text,
                .editor_cursor_u16 = cursor_u16,
                .editor_anchor_u16 = anchor_u16,
                .editor_decor = decors.items,
                .editor_ghost = ctx.inline_completion_suffix,
                .editor_placeholder = i18n.ui_misc.text(app.locale, .tsp_ask_anything),
                .editor_sendable = !blocking_surface and app.connection_state == .connected and app.attached,
                .editor_readonly = false,
                .editor_focused = !blocking_surface,
                .status_segs = segs.items,
            };
        }

        fn buildLayerModel(app: *App, a: Allocator, ctx: render_input.RenderContext) !chrome_projector.LayerModel {
            // 1. Active host interaction (approval or question/form/secret).
            if (app.surfaces.interaction) |*interaction| {
                // Transient admission checks render quietly in `dock.act`, never as a modal dialog.
                if (isAdmissionSkip(interaction.owned.value)) return .none;
                if (interaction.presentation == .approval and interaction.review == null) {
                    const val = interaction.owned.value;
                    const action = if (val == .object) val.object.get("action") else null;
                    const title = jsonStr(if (val == .object) val.object.get("title") else null) orelse i18n.ui_misc.text(app.locale, .tsp_approval);
                    const summary = jsonStr(if (action) |ac| if (ac == .object) ac.object.get("summary") else null else null) orelse "";
                    const target = jsonStr(if (action) |ac| if (ac == .object) ac.object.get("command") orelse ac.object.get("path") else null else null) orelse
                        if (std.mem.eql(u8, summary, title)) "" else summary;
                    return .{ .approval = .{
                        .interaction_id = interaction.id,
                        .tool_name = jsonStr(if (action) |ac| if (ac == .object) ac.object.get("tool") else null else null) orelse "",
                        .title = title,
                        .target = target,
                        .question = if (std.mem.eql(u8, summary, title) or std.mem.eql(u8, summary, target)) "" else summary,
                        .allow_always = true,
                    } };
                }
                if (ctx.question) |qproj| {
                    if (qproj.current_entry) |entry| {
                        var opts: std.ArrayList(chrome_projector.QuestionOption) = .empty;
                        var has_freeform = false;
                        for (entry.options, 0..) |opt, idx| {
                            if (opt.is_freeform_slot) has_freeform = true;
                            const oid = try std.fmt.allocPrint(a, "{d}", .{idx});
                            try opts.append(a, .{
                                .id = oid,
                                .label = opt.label,
                                .selected = idx == entry.choice_index,
                            });
                        }
                        return .{ .question = .{
                            .interaction_id = interaction.id,
                            .title = "",
                            .prompt = entry.question,
                            .multi = false,
                            .secret = entry.masked,
                            .options = opts.items,
                            .freeform_text = entry.freeform_buffer,
                            .freeform_cursor_u16 = utf16.byteOffsetToUtf16(entry.freeform_buffer, entry.freeform_cursor),
                            .allow_other = has_freeform or entry.options.len == 0,
                        } };
                    }
                }
            }

            // 2. Active catalog overlay (`/settings`, `/model`, `/resume`, `/help`, `/skills`, `/mcp`, `/usage`, `/workspace`).
            if (app.surfaces.catalogs.active()) {
                const cats = &app.surfaces.catalogs;
                const query = app.input_runtime.edit_state.input.items;
                const q_u16 = utf16.byteOffsetToUtf16(query, app.input_runtime.edit_state.cursor);
                if (cats.settings.active) {
                    return .{ .catalog = .{
                        .kind = .prefs,
                        .title = i18n.ui_misc.text(app.locale, .tsp_settings),
                        .query = query,
                        .query_cursor_u16 = q_u16,
                    } };
                }
                if (cats.compact()) {
                    return .{ .catalog = .{
                        .kind = .compact,
                        .title = if (cats.usage.active())
                            i18n.ui_misc.text(app.locale, .tsp_usage)
                        else
                            i18n.ui_misc.text(app.locale, .tsp_workspace),
                    } };
                }
                const title: []const u8 = if (cats.help.active)
                    i18n.ui_misc.text(app.locale, .tsp_help)
                else if (cats.sessions.active)
                    i18n.ui_misc.text(app.locale, .tsp_sessions)
                else if (cats.extras.active)
                    i18n.ui_misc.text(app.locale, .tsp_extensions)
                else
                    "";
                return .{ .catalog = .{
                    .kind = .picker,
                    .title = title,
                    .query = query,
                    .query_cursor_u16 = q_u16,
                } };
            }

            // 3. Inline composer completions (`@` file, `/model `, `/provider `).
            if (ctx.file_query_active) {
                var items: std.ArrayList(chrome_projector.CompletionItem) = .empty;
                const limit = @min(ctx.file_completions.len, 12);
                for (ctx.file_completions[0..limit], 0..) |hit, i| {
                    const id = try std.fmt.allocPrint(a, "{d}", .{i});
                    try items.append(a, .{ .id = id, .label = hit.path, .icon = "file" });
                }
                const sel = if (ctx.file_completion_has_selection and ctx.file_completion_index < limit)
                    try std.fmt.allocPrint(a, "{d}", .{ctx.file_completion_index})
                else
                    null;
                return .{ .completion = .{
                    .filter = "",
                    .items = items.items,
                    .selected_id = sel,
                    .loading = ctx.file_completions_loading,
                } };
            }
            if (ctx.model_query_active) {
                var items: std.ArrayList(chrome_projector.CompletionItem) = .empty;
                const limit = @min(ctx.model_completions.len, 12);
                for (ctx.model_completions[0..limit], 0..) |m, i| {
                    const id = try std.fmt.allocPrint(a, "{d}", .{i});
                    try items.append(a, .{ .id = id, .label = m, .icon = "sparkles" });
                }
                const sel = if (ctx.model_completion_index < limit)
                    try std.fmt.allocPrint(a, "{d}", .{ctx.model_completion_index})
                else
                    null;
                return .{ .completion = .{
                    .filter = "",
                    .items = items.items,
                    .selected_id = sel,
                    .loading = ctx.model_completions_loading,
                } };
            }
            if (ctx.provider_query_active) {
                var items: std.ArrayList(chrome_projector.CompletionItem) = .empty;
                const limit = @min(ctx.provider_picker_completions.len, 12);
                for (ctx.provider_picker_completions[0..limit], 0..) |p, i| {
                    const id = try std.fmt.allocPrint(a, "{d}", .{i});
                    const ann = if (i < ctx.provider_picker_annotations.len) ctx.provider_picker_annotations[i] else "";
                    try items.append(a, .{ .id = id, .label = p, .detail = ann });
                }
                const sel = if (ctx.provider_picker_completion_index < limit)
                    try std.fmt.allocPrint(a, "{d}", .{ctx.provider_picker_completion_index})
                else
                    null;
                return .{ .completion = .{
                    .filter = "",
                    .items = items.items,
                    .selected_id = sel,
                } };
            }

            return .none;
        }

        fn buildScreenModel(
            app: *App,
            a: Allocator,
            session: *session_mod.Session,
            blocks: []const Value,
        ) !chrome_projector.ScreenModel {
            // 1. Fullscreen Visual viewer (`Ctrl+T` / `/visual` / inline Full screen button).
            if (Surfaces.visual_open(app)) {
                if (app.surfaces.visual.viewer) |*viewer| {
                    const block = findVisualBlock(blocks, viewer.visual_id);
                    var body_json: std.ArrayList(u8) = .empty;
                    if (block) |blk| {
                        try session.compileVisualNodeJson(a, &body_json, "screen.vis", blk, true);
                    } else {
                        try body_json.print(a, "{{\"id\":\"screen.vis\",\"k\":\"text\",\"p\":{{\"text\":\"{s}\",\"tone\":\"muted\"}}}}", .{i18n.ui_misc.text(app.locale, .tsp_loading)});
                    }
                    return .{ .visual = .{
                        .visual_id = viewer.visual_id,
                        .title = viewer.title,
                        .body_node_json = body_json.items,
                    } };
                }
            }

            // 2. Large file diff approval promoted to screen.
            if (app.surfaces.interaction) |*interaction| {
                if (interaction.presentation == .approval and interaction.review != null) {
                    const val = interaction.owned.value;
                    const path = jsonStr(if (val == .object) val.object.get("title") else null) orelse "";
                    const rev = &interaction.review.?.review;
                    var diff_buf: std.ArrayList(u8) = .empty;
                    switch (rev.mode) {
                        .projected => |lines| {
                            for (lines) |ln| {
                                const prefix: u8 = switch (ln.op) {
                                    .addition => '+',
                                    .deletion => '-',
                                    else => ' ',
                                };
                                try diff_buf.append(a, prefix);
                                try diff_buf.appendSlice(a, ln.text);
                                try diff_buf.append(a, '\n');
                            }
                        },
                        else => {},
                    }
                    return .{ .file_approval = .{
                        .interaction_id = interaction.id,
                        .tool_name = "edit",
                        .title = i18n.ui_misc.text(app.locale, .tsp_approve_file_changes),
                        .target = "",
                        .target_kind = "path",
                        .question = "",
                        .diff_path = if (path.len > 0) path else null,
                        .diff_text = diff_buf.items,
                    } };
                }
            }

            // 3. Crew fortress view (`/crew`).
            if (Surfaces.crew_open(app)) {
                const page = app.surfaces.crew.view.page;
                const tabs = [_]chrome_projector.CatalogTab{
                    .{ .id = "fortress", .label = i18n.ui_crew.text(app.locale, .tab_office), .active = page == .fortress },
                    .{ .id = "party", .label = i18n.ui_crew.text(app.locale, .tab_roster), .active = page == .party },
                    .{ .id = "quests", .label = i18n.ui_crew.text(app.locale, .tab_mission), .active = page == .quests },
                    .{ .id = "hall", .label = i18n.ui_crew.text(app.locale, .tab_trophies), .active = page == .hall },
                    .{ .id = "cemetery", .label = i18n.ui_crew.text(app.locale, .tab_cemetery), .active = page == .cemetery },
                };
                const owned_tabs = try a.dupe(chrome_projector.CatalogTab, &tabs);
                return .{ .crew = .{
                    .active_tab = @tagName(page),
                    .tabs = owned_tabs,
                } };
            }

            // 4. Full transcript viewer (`Ctrl+O`).
            if (app.terminal.fullTranscriptScreenActive()) {
                return .{ .full_transcript = .{
                    .title = i18n.ui_footer.text(app.locale, .viewer_title),
                    .blocks = blocks,
                    .supports_sections = session.hello.hasKind("section"),
                } };
            }

            return .none;
        }

        /// True only while a visual is waiting on the user, so the status bar
        /// stays quiet for passive graphics.
        fn hasBlockingVisualBlock(app: *App) bool {
            const snap = app.snapshot() orelse return false;
            if (snap != .object) return false;
            const blocks = snap.object.get("blocks") orelse return false;
            if (blocks != .array) return false;
            for (blocks.array.items) |blk| {
                if (blk != .object) continue;
                if (!std.mem.eql(u8, jsonStr(blk.object.get("kind")) orelse "", "visual")) continue;
                if (std.mem.eql(u8, jsonStr(blk.object.get("mode")) orelse "", "blocking")) return true;
            }
            return false;
        }

        fn findVisualBlock(blocks: []const Value, visual_id: []const u8) ?Value {
            for (blocks) |blk| {
                if (blk != .object) continue;
                if (!std.mem.eql(u8, jsonStr(blk.object.get("kind")) orelse "", "visual")) continue;
                if (std.mem.eql(u8, jsonStr(blk.object.get("visual_id")) orelse "", visual_id)) return blk;
            }
            return null;
        }

        fn findVisualBlockForApp(app: *App, visual_id: []const u8) ?Value {
            const snap = app.snapshot() orelse return null;
            if (snap != .object) return null;
            const blocks = snap.object.get("blocks") orelse return null;
            if (blocks != .array) return null;
            return findVisualBlock(blocks.array.items, visual_id);
        }

        fn findVisualRev(app: *App, visual_id: []const u8) u64 {
            const blk = findVisualBlockForApp(app, visual_id) orelse return 0;
            if (blk.object.get("state_rev")) |rv| if (rv == .integer and rv.integer >= 0) return @intCast(rv.integer);
            return 0;
        }

        fn findVisualInteractionId(app: *App, visual_id: []const u8) ?[]const u8 {
            const blk = findVisualBlockForApp(app, visual_id) orelse return null;
            return jsonStr(blk.object.get("interaction_id"));
        }

        fn admissionSkipInfo(app: *App) ?struct { label: []const u8, skip_label: []const u8 } {
            const interaction = if (app.surfaces.interaction) |*i| i else return null;
            if (!isAdmissionSkip(interaction.owned.value)) return null;
            const val = interaction.owned.value;
            const title = jsonStr(if (val == .object) val.object.get("title") else null) orelse i18n.ui_misc.text(app.locale, .tsp_checking_request);
            var skip_label: []const u8 = i18n.app_input.text(app.locale, .admission_skip);
            if (val == .object) {
                if (val.object.get("payload")) |pl| if (pl == .object) {
                    if (pl.object.get("options")) |opts| if (opts == .array and opts.array.items.len > 0) {
                        if (opts.array.items[0] == .object) {
                            if (jsonStr(opts.array.items[0].object.get("label"))) |lbl| skip_label = lbl;
                        }
                    };
                };
            }
            return .{ .label = title, .skip_label = skip_label };
        }

        fn isAdmissionSkip(val: Value) bool {
            if (val != .object) return false;
            if (val.object.get("scope")) |sc| if (sc == .object) {
                if (jsonStr(sc.object.get("app"))) |app_scope| {
                    if (std.mem.eql(u8, app_scope, "admission_skip")) return true;
                }
            };
            return false;
        }
    };
}

fn adjustEntitiesForSplice(entities: anytype, alloc: Allocator, start: usize, end: usize, delta: isize) void {
    adjustSpanList(&entities.pasted_blocks, alloc, start, end, delta, true);
    adjustSpanList(&entities.image_tokens, alloc, start, end, delta, false);
    var i: usize = 0;
    while (i < entities.skill_tokens.items.len) {
        const sk = &entities.skill_tokens.items[i];
        if (sk.raw_end <= start) {
            i += 1;
            continue;
        }
        if (sk.raw_start >= end) {
            sk.raw_start = @intCast(@as(isize, @intCast(sk.raw_start)) + delta);
            sk.raw_end = @intCast(@as(isize, @intCast(sk.raw_end)) + delta);
            i += 1;
            continue;
        }
        const removed = entities.skill_tokens.orderedRemove(i);
        alloc.free(removed.name);
        alloc.free(removed.path);
    }
}

fn adjustSpanList(list: anytype, alloc: Allocator, start: usize, end: usize, delta: isize, comptime free_text: bool) void {
    var i: usize = 0;
    while (i < list.items.len) {
        const span = &list.items[i].span;
        if (span.raw_end <= start) {
            i += 1;
            continue;
        }
        if (span.raw_start >= end) {
            span.raw_start = @intCast(@as(isize, @intCast(span.raw_start)) + delta);
            span.raw_end = @intCast(@as(isize, @intCast(span.raw_end)) + delta);
            i += 1;
            continue;
        }
        // Edit overlapped an atomic entity: drop the stale entity marker safely.
        const removed = list.orderedRemove(i);
        if (free_text) {
            alloc.free(removed.text);
        }
    }
}

fn jsonStr(maybe_val: ?Value) ?[]const u8 {
    const v = maybe_val orelse return null;
    return if (v == .string) v.string else null;
}

fn findControlActionInScene(node: Value, control_id: []const u8, depth: usize) ?std.json.ObjectMap {
    if (depth > 32 or node != .object) return null;
    const obj = node.object;
    if (std.mem.eql(u8, jsonStr(obj.get("type")) orelse "", "controls")) {
        const items_val = obj.get("items") orelse obj.get("controls");
        if (items_val) |iv| if (iv == .array) {
            for (iv.array.items) |item| {
                if (item != .object) continue;
                if (std.mem.eql(u8, jsonStr(item.object.get("id")) orelse "", control_id)) {
                    if (item.object.get("action")) |act| if (act == .object) return act.object;
                    return null;
                }
            }
        };
    }
    if (obj.get("children")) |kids| if (kids == .array) {
        for (kids.array.items) |child| {
            if (findControlActionInScene(child, control_id, depth + 1)) |found| return found;
        }
    };
    inline for (.{ "primary", "secondary", "content" }) |k| {
        if (obj.get(k)) |child| {
            if (findControlActionInScene(child, control_id, depth + 1)) |found| return found;
        }
    }
    if (obj.get("tabs")) |tabs_val| if (tabs_val == .array) {
        for (tabs_val.array.items) |tab| {
            if (tab == .object) {
                if (tab.object.get("content")) |child| {
                    if (findControlActionInScene(child, control_id, depth + 1)) |found| return found;
                }
            }
        }
    };
    return null;
}

fn compactModelLabel(model: []const u8) []const u8 {
    var start: usize = 0;
    for (model, 0..) |b, i| {
        if (b == '/') start = i + 1;
    }
    const bare = model[start..];
    if (std.mem.startsWith(u8, bare, "claude-")) return bare["claude-".len..];
    return bare;
}
