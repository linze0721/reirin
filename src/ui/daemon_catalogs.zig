//! Client-local catalog navigation over daemon-owned product snapshots.
const std = @import("std");
const input_action = @import("../core/input/input_action.zig");
const composer_stash = @import("../core/input/composer_stash.zig");
const text_boundaries = @import("../core/input/text_boundaries.zig");
const text_scalar = @import("../core/input/text_scalar.zig");
const input_reset = @import("../core/input/input_reset.zig");
const input_limits = @import("../core/input/paste_framing.zig").default_input_limits;
const command_specs = @import("../core/slash_commands/command_specs.zig");
const i18n = @import("../core/i18n/i18n.zig");
const render_input = @import("footer/render_input.zig");
const daemon_input = @import("daemon_input.zig");
const settings_mod = @import("daemon_catalog_settings.zig");
const sessions_mod = @import("daemon_catalog_sessions.zig");
const extras_mod = @import("daemon_catalog_mcp_skills.zig");
const provider_mod = @import("daemon_catalog_provider.zig");
const usage_mod = @import("daemon_catalog_usage.zig");
const workspace_mod = @import("daemon_catalog_workspace.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const State = struct {
    help: command_specs.HelpMenu = .{},
    help_request: ?u64 = null,
    provider_request: ?u64 = null,
    settings: settings_mod.State = .{},
    sessions: sessions_mod.State = .{},
    extras: extras_mod.State = .{},
    provider: provider_mod.State = .{},
    usage: usage_mod.State = .{},
    workspace: workspace_mod.State = .{},

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.settings.deinit(alloc);
        self.sessions.deinit(alloc);
        self.extras.deinit(alloc);
        self.provider.deinit(alloc);
        self.usage.deinit(alloc);
        self.workspace.deinit(alloc);
        self.* = .{};
    }
    pub fn close(self: *State, alloc: Allocator) void {
        self.help.close();
        self.help_request = null;
        self.settings.deinit(alloc);
        self.sessions.deinit(alloc);
        self.extras.close(alloc);
        self.usage.close(alloc);
        self.workspace.deinit(alloc);
    }

    pub fn active(self: *const State) bool {
        return self.help.active or self.settings.active or self.sessions.active or self.extras.active or self.usage.active() or self.workspace.active();
    }

    /// Compact panels stay inline in the footer and never own a catalog screen.
    pub fn compact(self: *const State) bool {
        return self.usage.active() or self.workspace.compact();
    }
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const Settings = settings_mod.Runtime(App);
        const Sessions = sessions_mod.Runtime(App);
        const Extras = extras_mod.Runtime(App);
        const Provider = provider_mod.Runtime(App);
        const Usage = usage_mod.Runtime(App);
        const Workspace = workspace_mod.Runtime(App);
        const Input = daemon_input.Runtime(App);

        pub fn changed(app: *App) void {
            app.shell.render_requests.request(.footer);
            app.shell.render_requests.request(.modal);
        }

        pub fn clear_query(app: *App) void {
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
        }

        pub fn replace_query(app: *App, text: []const u8) !void {
            try app.input_runtime.edit_state.setText(app.alloc, text);
            changed(app);
        }

        pub fn open(app: *App, target: []const u8) !bool {
            return open_at(app, target, "");
        }

        pub fn execute_local_command(app: *App, line: []const u8) !bool {
            if (try Provider.execute_local_command(app, line)) return true;
            var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
            const head = words.next() orelse return false;
            const is_fork = std.mem.eql(u8, head, "/fork");
            if (!is_fork and !std.mem.eql(u8, head, "/tree")) return false;
            const args = std.mem.trim(u8, words.rest(), " \t\r\n");
            const parsed = @import("../core/session/session_navigation.zig").parse_command(if (is_fork) .fork else .tree, args) catch return false;
            return switch (parsed) {
                .select => try open_at(app, if (is_fork) "fork" else "tree", args),
                // Bare `/fork` is main's fork browser (user turns, Enter forks a
                // new session), never the in-place `/tree` navigation.
                .browse => is_fork and try open_at(app, "fork", ""),
                .recover => |backup| try open_at(app, "tree_recover", backup orelse ""),
                else => false,
            };
        }

        pub fn open_at(app: *App, target: []const u8, selector: []const u8) !bool {
            const state = &app.surfaces.catalogs;
            if (std.mem.eql(u8, target, "provider_add")) {
                // A surface-owned command cannot enter the FIFO: the FIFO waits
                // for active surfaces, while this command creates the wizard.
                state.provider_request = try app.send("_reirin/command/execute", .{
                    .session_id = app.session_id(),
                    .line = "/provider add",
                });
                return true;
            }
            const known = std.mem.eql(u8, target, "help") or std.mem.eql(u8, target, "settings") or
                std.mem.eql(u8, target, "model_picker") or std.mem.eql(u8, target, "session_picker") or
                std.mem.eql(u8, target, "tree") or std.mem.eql(u8, target, "mcp") or
                std.mem.eql(u8, target, "skills") or std.mem.eql(u8, target, "retro") or
                std.mem.eql(u8, target, "fork") or std.mem.eql(u8, target, "tree_recover") or
                std.mem.eql(u8, target, "all_sessions") or std.mem.eql(u8, target, "retro_sessions") or
                std.mem.eql(u8, target, "usage");
            if (!known) return false;
            if (state.active()) try close(app);
            if (app.surfaces.composer == null) {
                app.surfaces.composer = composer_stash.State.capture(app.input_runtime.composerStashView());
            }
            clear_query(app);
            errdefer close(app) catch {};
            if (std.mem.eql(u8, target, "help")) {
                state.help.open();
                state.help_request = try app.send("_reirin/command/list", @as(struct {}, .{}));
            } else if (std.mem.eql(u8, target, "tree") or std.mem.eql(u8, target, "fork") or std.mem.eql(u8, target, "tree_recover")) {
                _ = try Sessions.open_at(app, target, selector);
            } else if (!(try Usage.open(app, target)) and !(try Settings.open(app, target)) and !(try Sessions.open(app, target))) {
                _ = try Extras.open(app, target);
            }
            if (!state.active()) try close(app);
            changed(app);
            return true;
        }

        pub fn close(app: *App) !void {
            app.surfaces.catalogs.close(app.alloc);
            if (app.surfaces.composer) |saved_value| {
                var saved = saved_value;
                app.surfaces.composer = null;
                saved.restore(app.alloc, app.input_runtime.composerStashView());
                if (app.surfaces.deferred_draft) |owned| {
                    var draft = owned;
                    app.surfaces.deferred_draft = null;
                    defer draft.deinit();
                    if (!app.draft_dirty and app.draft_inflight == null and app.submit_inflight == null) {
                        try app.install_draft(draft.value);
                    }
                }
            }
            // Catalogs render inline; reconciliation releases any stale catalog
            // screen through the normal committed-frame viewport recovery path.
            changed(app);
            app.shell.render_requests.request(.transcript);
        }
        pub fn apply_command_result(app: *App, line: []const u8, result: Value) !bool {
            if (try Workspace.apply_command_result(app, line, result)) return true;
            if (try Extras.apply_command_result(app, result)) return true;
            return Sessions.apply_command_result(app, line, result);
        }

        pub fn tick(app: *App, now_ms: i64) !void {
            try Settings.tick(app, now_ms);
        }

        pub fn next_wake_ms(app: *const App) ?i64 {
            return Settings.next_wake_ms(app);
        }

        pub fn apply_response(app: *App, id: u64, method: []const u8, result: Value) !bool {
            // Observes every settings response; claims only its own request.
            if (try Provider.apply_response(app, id, method, result)) return true;
            const state = &app.surfaces.catalogs;
            if (state.provider_request == id) {
                state.provider_request = null;
                try app.command_result("/provider add", result);
                return true;
            }
            if (state.help_request == id) {
                state.help_request = null;
                try Input.install_commands(app, result);
                changed(app);
                return true;
            }
            if (try Usage.apply_response(app, id, result)) return true;
            if (try Settings.apply_response(app, id, method, result)) return true;
            if (try Sessions.apply_response(app, id, method, result)) return true;
            return Extras.apply_response(app, id, method, result);
        }

        pub fn apply_request_failed(app: *App, id: u64, message: ?[]const u8) !bool {
            if (try Provider.apply_request_failed(app, id, message)) return true;
            if (try Usage.apply_request_failed(app, id)) return true;
            const state = &app.surfaces.catalogs;
            if (state.help_request == id or state.provider_request == id) {
                if (state.help_request == id) state.help_request = null;
                if (state.provider_request == id) state.provider_request = null;
                try app.notice("error", message orelse i18n.app_input.text(app.locale, .catalog_request_failed));
                changed(app);
                return true;
            }
            if (try Settings.apply_request_failed(app, id, message)) return true;
            if (try Sessions.apply_request_failed(app, id, message)) return true;
            return Extras.apply_request_failed(app, id, message);
        }

        pub fn route_input(app: *App, event: input_action.TerminalInputEvent) !bool {
            if (try Extras.route_project_prompt(app, event)) return true;
            const state = &app.surfaces.catalogs;
            // Compact dashboard keys never reach the hidden composer query.
            if (state.usage.active()) return Usage.route_input(app, event);
            if (state.workspace.active()) return Workspace.route_input(app, event);
            if (state.active() and event == .raw and event.raw.byte >= 0x80) {
                // Compact panels have no query; a pending scalar is dropped.
                if (state.compact()) {
                    input_reset.resetPendingTextScalarWithTrace(&app.input_runtime.text_scalar, "compact_command_menu_active");
                    return true;
                }
                const transition = text_scalar.advance(app.input_runtime.text_scalar, .composer, event.raw.byte);
                app.input_runtime.text_scalar = transition.next;
                if (transition.step.scalar) |scalar| {
                    if (Sessions.attaching(app)) {
                        try Sessions.type_ahead(app, scalar.slice());
                        return true;
                    }
                    _ = try app.input_runtime.replacementState(null).replaceSelectionOrInsertSliceBounded(app.alloc, scalar.slice(), input_limits.composer_bytes, .preserve);
                    try query_changed(app);
                }
                return true;
            }
            if (event == .raw and event.raw.byte == 3) {
                const settings = &state.settings;
                // Main's menus stay open: Ctrl+C clears the query and arms the
                // exit hint. Ctrl+P pickers and local settings editors close.
                if (state.help.active or (settings.active and !settings.shortcut and settings.editor == null)) {
                    try Input.handle_ctrl_c(app);
                    if (state.active()) try query_changed(app);
                    return true;
                }
            }
            if (state.settings.active) return Settings.route_input(app, event);
            if (state.sessions.active) return Sessions.route_input(app, event);
            if (state.extras.active) return Extras.route_input(app, event);
            if (!state.help.active) return false;
            const byte: ?u8 = switch (event) {
                .raw => |raw| raw.byte,
                else => null,
            };
            if (byte == 3 or (event == .action and event.action.action == .escape)) {
                try close(app);
                return true;
            }
            if (byte == '\r' or byte == '\n') {
                const registry = Input.slash_registry(app);
                if (registry.matchExact(app.input_runtime.edit_state.input.items) != null) {
                    const exact = try app.alloc.dupe(u8, app.input_runtime.edit_state.input.items);
                    defer app.alloc.free(exact);
                    try close(app);
                    try app.execute_command(exact);
                    return true;
                }
                const selected = state.help.selectedSpec(registry, app.input_runtime.edit_state.input.items, app.locale) orelse return true;
                const command = try app.alloc.dupe(u8, selected.command);
                defer app.alloc.free(command);
                const has_args = selected.has_args;
                try close(app);
                if (has_args) {
                    const text = try std.fmt.allocPrint(app.alloc, "{s} ", .{command});
                    defer app.alloc.free(text);
                    try replace_query(app, text);
                    try app.draft_changed();
                } else try app.execute_command(command);
                return true;
            }
            if (byte == '\t') {
                _ = state.help.cycleCategory(1);
            } else if (event == .action) {
                switch (event.action.action) {
                    .toggle_permission_mode => _ = state.help.cycleCategory(-1),
                    .cursor_up, .history_up => _ = state.help.move(Input.slash_registry(app), app.input_runtime.edit_state.input.items, -1, app.shell.layout.rows -| 9, app.locale),
                    .cursor_down, .history_down => _ = state.help.move(Input.slash_registry(app), app.input_runtime.edit_state.input.items, 1, app.shell.layout.rows -| 9, app.locale),
                    .mouse_wheel => |scroll| _ = state.help.move(Input.slash_registry(app), app.input_runtime.edit_state.input.items, if (scroll.direction == .up) -1 else 1, @min(app.shell.layout.rows -| 9, 20), app.locale),
                    else => if (try edit_query(app, event)) state.help.resetForQuery(),
                }
            } else if (try edit_query(app, event)) state.help.resetForQuery();
            changed(app);
            return true;
        }

        const PasteError = Allocator.Error || @typeInfo(@typeInfo(@TypeOf(query_changed)).@"fn".return_type.?).error_union.error_set;

        pub fn insert_paste(app: *App, text: []const u8) PasteError!void {
            // Compact panels have no query; paste is ignored, never inserted.
            if (!std.unicode.utf8ValidateSlice(text) or app.surfaces.catalogs.compact()) return;
            _ = try app.input_runtime.replacementState(null).replaceSelectionOrInsertSliceBounded(app.alloc, text, input_limits.composer_bytes, .preserve);
            try query_changed(app);
            changed(app);
        }

        fn query_changed(app: *App) !void {
            const state = &app.surfaces.catalogs;
            const event: input_action.TerminalInputEvent = .{ .action = .{ .action = .ignore } };
            if (state.help.active) state.help.resetForQuery();
            if (state.settings.active) _ = try Settings.route_input(app, event);
            if (state.sessions.active) try Sessions.query_changed(app);
            if (state.extras.active) _ = try Extras.route_input(app, event);
            changed(app);
        }

        pub fn fill_footer(app: *App, ctx: *render_input.RenderContext) void {
            if (!app.surfaces.catalogs.active()) Provider.fill_footer(app, ctx);
            if (app.surfaces.catalogs.active()) {
                ctx.inline_completion_suffix = "";
                ctx.file_query_active = false;
                ctx.model_query_active = false;
                ctx.provider_query_active = false;
            }
            if (app.surfaces.catalogs.help.active) {
                ctx.help_menu = render_input.helpMenuProjection(&app.surfaces.catalogs.help, Input.slash_registry(app), app.input_runtime.edit_state.input.items, app.locale);
            }
            if (app.surfaces.catalogs.settings.active) Settings.fill_footer(app, ctx);
            if (app.surfaces.catalogs.sessions.active) Sessions.fill_footer(app, ctx);
            if (app.surfaces.catalogs.extras.active) Extras.fill_footer(app, ctx);
            Usage.fill_footer(app, ctx);
            Workspace.fill_footer(app, ctx);
        }

        /// Query editing deliberately never publishes a shared draft mutation.
        pub fn edit_query(app: *App, event: input_action.TerminalInputEvent) !bool {
            const edit = &app.input_runtime.edit_state;
            if (event == .raw) {
                if (event.raw.composer_shortcut) |shortcut| return edit_shortcut(app, shortcut);
                const byte = event.raw.byte;
                if (byte >= 32 and byte < 127) {
                    return switch (try app.input_runtime.replacementState(null).replaceSelectionOrInsertSliceBounded(app.alloc, &.{byte}, input_limits.composer_bytes, .preserve)) {
                        .inserted => true,
                        .inactive, .limit_exceeded => false,
                    };
                }
                if (byte == 127 or byte == 8) return app.input_runtime.deletionState(null).delete(app.alloc, .character_left, .preserve);
                if (byte == 21) {
                    clear_query(app);
                    return true;
                }
                if (byte == 1) {
                    _ = edit.setCursor(0);
                    return false;
                }
                if (byte == 5) {
                    _ = edit.setCursor(edit.input.items.len);
                    return false;
                }
                return false;
            }
            if (event != .action) return false;
            switch (event.action.action) {
                .clear_line => {
                    clear_query(app);
                    return true;
                },
                .delete_next => return app.input_runtime.deletionState(null).delete(app.alloc, .character_right, .preserve),
                .delete_word_left => return app.input_runtime.deletionState(null).delete(app.alloc, .word_left, .preserve),
                .delete_word_right => return app.input_runtime.deletionState(null).delete(app.alloc, .word_right, .preserve),
                .cursor_left => _ = edit.setCursor(text_boundaries.previousCharacterStart(edit.input.items, edit.cursor)),
                .cursor_right => _ = edit.setCursor(text_boundaries.nextCharacterEnd(edit.input.items, edit.cursor)),
                .home => _ = edit.setCursor(0),
                .end => _ = edit.setCursor(edit.input.items.len),
                .composer_shortcut => |shortcut| return edit_shortcut(app, shortcut),
                else => {},
            }
            return false;
        }

        fn edit_shortcut(app: *App, shortcut: input_action.ShortcutAction) !bool {
            return switch (shortcut) {
                .delete_backward => app.input_runtime.deletionState(null).delete(app.alloc, .character_left, .preserve),
                .delete_forward => app.input_runtime.deletionState(null).delete(app.alloc, .character_right, .preserve),
                .delete_word_left => app.input_runtime.deletionState(null).delete(app.alloc, .word_left, .preserve),
                .delete_word_right => app.input_runtime.deletionState(null).delete(app.alloc, .word_right, .preserve),
                .delete_whitespace_word_left => app.input_runtime.killRingState(null).delete(app.alloc, .whitespace_word_left),
                .delete_to_line_start => app.input_runtime.killRingState(null).delete(app.alloc, .line_start),
                .delete_to_line_end => app.input_runtime.killRingState(null).delete(app.alloc, .line_end),
                .undo => app.input_runtime.undoState().undo(app.alloc),
                .redo => app.input_runtime.undoState().redo(app.alloc),
                .move => |intent| blk: {
                    _ = app.input_runtime.moveInputCursor(intent);
                    break :blk false;
                },
                .select_all => blk: {
                    _ = app.input_runtime.selectionState().selectAll();
                    break :blk false;
                },
                else => false,
            };
        }
    };
}

test "catalog query deletion preserves Unicode character boundaries and draft isolation" {
    const QueryApp = struct {
        alloc: Allocator,
        input_runtime: @import("../core/input/runtime.zig").Runtime = .{},
    };
    var app: QueryApp = .{ .alloc = std.testing.allocator };
    defer app.input_runtime.deinit(app.alloc);
    try app.input_runtime.edit_state.setText(app.alloc, "effort 日本");
    try std.testing.expect(try Runtime(QueryApp).edit_query(&app, .{ .raw = .{ .byte = 127 } }));
    try std.testing.expectEqualStrings("effort 日", app.input_runtime.edit_state.input.items);
    try std.testing.expect(try Runtime(QueryApp).edit_query(&app, .{ .raw = .{ .byte = 127 } }));
    try std.testing.expectEqualStrings("effort ", app.input_runtime.edit_state.input.items);
    try std.testing.expect(try Runtime(QueryApp).edit_query(&app, .{ .raw = .{ .byte = 'h' } }));
    try std.testing.expectEqualStrings("effort h", app.input_runtime.edit_state.input.items);
    try std.testing.expect(!try Runtime(QueryApp).edit_query(&app, .{ .action = .{ .action = .{ .composer_shortcut = .select_all } } }));
    try std.testing.expect(try Runtime(QueryApp).edit_query(&app, .{ .raw = .{ .byte = 'm' } }));
    try std.testing.expectEqualStrings("m", app.input_runtime.edit_state.input.items);
    try std.testing.expect(try Runtime(QueryApp).edit_query(&app, .{ .action = .{ .action = .{ .composer_shortcut = .undo } } }));
    try std.testing.expectEqualStrings("effort h", app.input_runtime.edit_state.input.items);
    try std.testing.expect(try Runtime(QueryApp).edit_query(&app, .{ .raw = .{ .byte = 21 } }));
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "catalog Ctrl+C dismisses a settings editor before clearing the search" {
    const alloc = std.testing.allocator;
    const App = @import("../core/app/daemon_app.zig").App;
    var app: App = app: {
        const root = try alloc.dupe(u8, "/tmp");
        errdefer alloc.free(root);
        break :app .{
            .alloc = alloc,
            .connection = try @import("../client/connection.zig").Connection.create(alloc, .{}),
            .shell = @import("transcript/runtime.zig").TranscriptRuntime.init(std.Io.File.stdout()),
            .store = @import("../client/store.zig").SessionStore.init(alloc),
            .workspace_root = root,
            .environment = std.process.Environ.Map.init(alloc),
            .locale = .en,
        };
    };
    defer app.deinit();
    const Catalog = Runtime(App);
    const ctrl_c: input_action.TerminalInputEvent = .{ .raw = .{ .byte = 3 } };
    const scope = &app.surfaces.catalogs.settings;
    scope.active = true;
    scope.menu.open();
    try Catalog.replace_query(&app, "threshold");
    scope.menu.resetForQuery(&scope.snapshot, "threshold");
    try std.testing.expect(try Catalog.route_input(&app, .{ .raw = .{ .byte = '\r' } }));
    try std.testing.expect(scope.editor_prompt.projection() != null);

    try std.testing.expect(try Catalog.route_input(&app, ctrl_c));
    try std.testing.expect(scope.editor_prompt.projection() == null);
    try std.testing.expect(app.surfaces.catalogs.active());
    try std.testing.expectEqualStrings("threshold", app.input_runtime.edit_state.input.items);
    try std.testing.expect(!app.input_runtime.gestures.ctrlCExitArmed());

    try std.testing.expect(try Catalog.route_input(&app, ctrl_c));
    try std.testing.expect(app.surfaces.catalogs.active());
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.gestures.ctrlCExitArmed());
    try std.testing.expect(try Catalog.route_input(&app, .{ .action = .{ .action = .escape } }));
    try std.testing.expect(!app.surfaces.catalogs.active());
}

test "catalog closure restores local selection and adopts deferred drafts only without newer edits" {
    const TestApp = struct {
        alloc: Allocator,
        input_runtime: @import("../core/input/runtime.zig").Runtime = .{},
        surfaces: struct {
            catalogs: State = .{},
            composer: ?composer_stash.State = null,
            deferred_draft: ?std.json.Parsed(Value) = null,
        } = .{},
        shell: struct {
            render_requests: @import("render_request.zig").RenderRequestState = .{},
        } = .{},
        draft_dirty: bool = false,
        draft_inflight: ?u64 = null,
        submit_inflight: ?u64 = null,

        pub fn install_draft(self: *@This(), draft: Value) !void {
            try self.input_runtime.edit_state.setText(self.alloc, draft.object.get("text").?.string);
        }
    };
    for ([_]bool{ false, true }) |dirty| {
        var app: TestApp = .{ .alloc = std.testing.allocator, .draft_dirty = dirty };
        defer app.input_runtime.deinit(app.alloc);
        defer app.surfaces.catalogs.deinit(app.alloc);
        try app.input_runtime.edit_state.setText(app.alloc, "saved 日本 draft");
        _ = app.input_runtime.edit_state.beginSelection(6);
        _ = app.input_runtime.edit_state.extendSelection(12);
        app.surfaces.composer = composer_stash.State.capture(app.input_runtime.composerStashView());
        try app.input_runtime.edit_state.setText(app.alloc, "temporary search");
        app.surfaces.catalogs.help.open();
        app.surfaces.deferred_draft = try std.json.parseFromSlice(Value, app.alloc, "{\"text\":\"new shared draft\"}", .{ .allocate = .alloc_always });
        try Runtime(TestApp).close(&app);
        try std.testing.expect(app.surfaces.composer == null);
        try std.testing.expect(app.surfaces.deferred_draft == null);
        try std.testing.expect(!app.surfaces.catalogs.active());
        try std.testing.expectEqualStrings(if (dirty) "saved 日本 draft" else "new shared draft", app.input_runtime.edit_state.input.items);
        if (dirty) {
            const selection = app.input_runtime.edit_state.selectionRange().?;
            try std.testing.expectEqual(@as(usize, 6), selection.start);
            try std.testing.expectEqual(@as(usize, 12), selection.end);
        }
    }
}
