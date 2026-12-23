//! Daemon-client session catalogs: the resume picker (`/resume`, `-r`), the
//! conversation tree, fork and workspace-recovery browsers, and the `/retro`
//! scope question and session picker. Navigation is client-local; every
//! product change goes through the host (`_reirin/session/list|tree|
//! tree_action|fork|attach` and broker interactions). Rows are owned copies:
//! no wire `Value` outlives the response that carried it.
const std = @import("std");
const input_action = @import("../core/input/input_action.zig");
const question_prompt = @import("../core/agent/question_prompt.zig");
const types = @import("../core/shared/types.zig");
const io_mod = @import("../core/shared/io.zig");
const i18n = @import("../core/i18n/i18n.zig");
const telemetry = @import("../core/telemetry/telemetry.zig");
const session_messages = @import("../core/i18n/messages/app_sessions.zig");
const settings_messages = @import("../core/i18n/messages/app_settings.zig");
const command_messages = @import("../core/i18n/messages/app_commands.zig");
const app_locale = @import("../core/app/app_locale.zig");
const session_catalog = @import("../core/session/session_catalog.zig");
const session_store = @import("../core/session/session_store.zig");
const navigation = @import("../core/session/session_navigation.zig");
const list_window = @import("../core/shared/list_window.zig");
const render_input = @import("footer/render_input.zig");
const selection_motion = @import("footer/selection_motion.zig");
const resume_menu = @import("footer/resume_menu_presentation.zig");
const tree_presentation = @import("footer/session_tree_presentation.zig");
const picker_presentation = @import("footer/picker_presentation.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const SessionSummary = session_store.SessionSummary;
const ConversationLanguage = @FieldType(SessionSummary, "conversation_language");

const max_page_limit: usize = 100;
const decision_input_limit: usize = 4096;

pub const Mode = enum { none, sessions, tree };

/// Resume picker over host `SessionSummary` pages. The host filters by
/// workspace and query; the client owns selection and paging only.
const Picker = struct {
    scope: session_catalog.Scope = .current_workspace,
    load_state: session_catalog.LoadState = .loading,
    summaries: std.ArrayList(SessionSummary) = .empty,
    /// Opaque host continuation; non-null means a "Load more" row.
    cursor: ?[]u8 = null,
    loading_more: bool = false,
    selected: usize = 0,
    window_start: usize = 0,
    request: ?u64 = null,
    appending: bool = false,
    failure: ?session_catalog.ResumeFailure = null,
    /// Session id of the attach this picker started; the picker stays open
    /// until the attach settles.
    attaching: ?[]u8 = null,

    fn clear_rows(self: *Picker, alloc: Allocator) void {
        for (self.summaries.items) |*summary| summary.deinit(alloc);
        self.summaries.clearRetainingCapacity();
        if (self.cursor) |cursor| alloc.free(cursor);
        self.cursor = null;
        self.selected = 0;
        self.window_start = 0;
    }

    fn deinit(self: *Picker, alloc: Allocator) void {
        self.clear_rows(alloc);
        self.summaries.deinit(alloc);
        if (self.attaching) |id| alloc.free(id);
        self.* = .{};
    }

    fn has_more(self: *const Picker) bool {
        return self.cursor != null;
    }

    fn navigation_count(self: *const Picker) usize {
        return self.summaries.items.len + @intFromBool(self.has_more());
    }

    fn load_more_selected(self: *const Picker) bool {
        return self.has_more() and self.selected == self.summaries.items.len;
    }

    fn selected_summary(self: *const Picker) ?*const SessionSummary {
        if (self.selected >= self.summaries.items.len) return null;
        return &self.summaries.items[self.selected];
    }

    fn projection(self: *const Picker, query: []const u8) render_input.SessionMenuProjection {
        return .{
            .active = true,
            .load_state = self.load_state,
            .summaries = self.summaries.items,
            .has_more = self.has_more(),
            .loading_more = self.loading_more,
            .scope = self.scope,
            .selected_index = self.selected,
            .window_start = self.window_start,
            .query = query,
            .host_filtered = true,
            .now_ms = io_mod.milliTimestamp(),
            .selection_failure = self.failure,
        };
    }
};

const TreeAction = enum { none, select, restore, fork };

/// Tree, fork and recovery browsers. Restore and recovery prepare a host
/// confirmation; the typed RESTORE answers that broker interaction.
const Tree = struct {
    nav: navigation.State = .{},
    mode: navigation.Mode = .tree,
    request: ?u64 = null,
    /// `/tree N` or `/fork N` opens with this entry selected.
    entry: ?u64 = null,
    /// `/tree recover <backup-id>` lists only that backup.
    backup: ?[]u8 = null,
    action_request: ?u64 = null,
    action: TreeAction = .none,
    /// Host confirm interaction prepared for the current restore.
    interaction: ?[]u8 = null,
    respond_request: ?u64 = null,
    /// RESTORE was answered; the host publishes the outcome notice.
    restoring: bool = false,
    /// RESTORE was typed before the host's confirmation arrived.
    confirm_queued: bool = false,
    /// Forked session being attached, and its notice for after the switch.
    attaching: ?[]u8 = null,
    fork_notice: ?[]u8 = null,

    fn deinit(self: *Tree, alloc: Allocator) void {
        self.nav.deinit(alloc);
        if (self.backup) |value| alloc.free(value);
        if (self.interaction) |value| alloc.free(value);
        if (self.attaching) |value| alloc.free(value);
        if (self.fork_notice) |value| alloc.free(value);
        self.* = .{};
    }

    fn busy(self: *const Tree) bool {
        return self.action_request != null or self.respond_request != null or self.attaching != null or self.restoring;
    }
};

pub const State = struct {
    active: bool = false,
    mode: Mode = .none,
    /// Last composer text observed as the query box.
    query: std.ArrayList(u8) = .empty,
    picker: Picker = .{},
    tree: Tree = .{},

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.query.deinit(alloc);
        self.picker.deinit(alloc);
        self.tree.deinit(alloc);
        self.* = .{};
    }
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const Catalogs = @import("daemon_catalogs.zig").Runtime(App);

        fn state(app: *App) *State {
            return &app.surfaces.catalogs.sessions;
        }

        // -- central dispatch ----------------------------------------------

        pub fn open(app: *App, target: []const u8) !bool {
            return open_at(app, target, "");
        }

        /// `selector` is the raw argument of `/tree N`, `/fork N` or
        /// `/tree recover <backup-id>`. Invalid usage notices and leaves the
        /// helper inactive so the caller restores the composer.
        pub fn open_at(app: *App, target: []const u8, selector: []const u8) !bool {
            if (eql(target, "session_picker")) {
                try open_picker(app, .current_workspace);
            } else if (eql(target, "all_sessions")) {
                try open_picker(app, .all_workspaces);
            } else if (eql(target, "tree")) {
                try open_tree(app, .tree, selector);
            } else if (eql(target, "fork")) {
                try open_tree(app, .fork, selector);
            } else if (eql(target, "tree_recover")) {
                try open_tree(app, .recover, selector);
            } else return false;
            return true;
        }

        pub fn route_input(app: *App, event: input_action.TerminalInputEvent) !bool {
            return switch (state(app).mode) {
                .none => false,
                .sessions => route_sessions(app, event),
                .tree => route_tree(app, event),
            };
        }

        pub fn fill_footer(app: *App, ctx: *render_input.RenderContext) void {
            const s = state(app);
            switch (s.mode) {
                .none => {},
                .sessions => ctx.session_menu = s.picker.projection(s.query.items),
                .tree => if (s.tree.nav.active) {
                    ctx.session_navigation = &s.tree.nav;
                },
            }
        }

        /// Reconciles the query box after any composer edit, including the
        /// central paste path.
        pub fn query_changed(app: *App) !void {
            const s = state(app);
            if (!s.active) return;
            const text = app.input_runtime.edit_state.input.items;
            if (std.mem.eql(u8, text, s.query.items)) return;
            switch (s.mode) {
                .none => return,
                .sessions => {
                    try remember_query(app, text);
                    s.picker.failure = null;
                    s.picker.selected = 0;
                    s.picker.window_start = 0;
                    try request_page(app, false);
                },
                .tree => {
                    try remember_query(app, text);
                    if (s.tree.nav.active and s.tree.nav.phase == .browse) try s.tree.nav.set_query(app.alloc, text);
                },
            }
            Catalogs.changed(app);
        }

        pub fn apply_response(app: *App, id: u64, method: []const u8, result: Value) !bool {
            _ = method;
            const s = state(app);
            if (!s.active) return false;
            if (s.picker.request == id) {
                s.picker.request = null;
                try adopt_page(app, result);
                return true;
            }
            if (s.tree.request == id) {
                s.tree.request = null;
                try adopt_tree(app, result);
                return true;
            }
            if (s.tree.action_request == id) {
                s.tree.action_request = null;
                try tree_action_done(app, result);
                return true;
            }
            if (s.tree.respond_request == id) {
                s.tree.respond_request = null;
                if (s.tree.interaction) |interaction| {
                    try settle(app, interaction);
                    app.alloc.free(interaction);
                    s.tree.interaction = null;
                }
                s.tree.restoring = true;
                Catalogs.changed(app);
                return true;
            }
            return false;
        }

        pub fn apply_request_failed(app: *App, id: u64, message: ?[]const u8) !bool {
            const s = state(app);
            if (!s.active) return false;
            if (s.picker.request == id) {
                s.picker.request = null;
                s.picker.loading_more = false;
                if (s.picker.load_state != .ready) s.picker.load_state = .failed;
                try notice_format(app, "error", .list_failed, message);
                Catalogs.changed(app);
                return true;
            }
            if (s.tree.request == id) {
                s.tree.request = null;
                try notice_format(app, "warning", .navigation_failed, message);
                try Catalogs.close(app);
                return true;
            }
            if (s.tree.action_request == id) {
                s.tree.action_request = null;
                const action = s.tree.action;
                s.tree.action = .none;
                if (action == .restore) {
                    // A failed preview returns to the writer attestation.
                    const nav = &s.tree.nav;
                    nav.phase = .attest_writers;
                    nav.external_writers_stopped = false;
                    nav.restore_choice = false;
                }
                try tree_feedback(app, message);
                return true;
            }
            if (s.tree.respond_request == id) {
                s.tree.respond_request = null;
                try tree_feedback(app, message);
                return true;
            }
            return false;
        }

        // -- peer hooks ----------------------------------------------------

        /// Surfaces offers each pending interaction before its generic
        /// prompt. True keeps it out of the generic prompt: the tree's own
        /// RESTORE confirmation and the retro session picker.
        pub fn adopt_interaction(app: *App, item: Value) !bool {
            const s = state(app);
            const id = string(field(item, "interaction_id")) orelse return false;
            const kind = string(field(item, "kind")) orelse return false;
            if (s.active and s.mode == .tree) {
                if (s.tree.interaction) |current| {
                    if (eql(current, id)) return true;
                }
                if (s.tree.action == .restore and s.tree.interaction == null and eql(kind, "confirm") and
                    eql(string(field(item, "typed_confirmation")) orelse "", "RESTORE"))
                {
                    s.tree.interaction = try app.alloc.dupe(u8, id);
                    Catalogs.changed(app);
                    return true;
                }
            }
            return false;
        }

        /// Closes adopted surfaces whose interaction the host resolved,
        /// cancelled or expired elsewhere.
        pub fn sync_interactions(app: *App, items: []const Value) void {
            const s = state(app);
            if (!s.active) return;
            switch (s.mode) {
                .tree => {
                    const id = s.tree.interaction orelse return;
                    if (s.tree.respond_request != null or contains_interaction(items, id)) return;
                    app.alloc.free(id);
                    s.tree.interaction = null;
                    s.tree.action = .none;
                    Catalogs.changed(app);
                },
                else => {},
            }
        }

        /// Consumes the host's text-less `SessionTree` command snapshots
        /// (`/tree label|unlabel`, and any host-applied `/tree` action). An
        /// open browser adopts the refreshed tree; label edits repeat main's
        /// localized confirmation.
        pub fn apply_command_result(app: *App, line: []const u8, result: Value) !bool {
            if (!eql(string(field(result, "kind")) orelse "", "snapshot")) return false;
            if (!eql(string(field(result, "snapshot_type")) orelse "", "tree")) return false;
            var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
            const command = words.next() orelse "";
            if (!eql(command, "/tree") and !eql(command, "/fork")) return false;
            const verb = words.next() orelse "";
            const message: ?[]const u8 = if (eql(verb, "label"))
                session_messages.text(app.locale, .label_saved)
            else if (eql(verb, "unlabel"))
                session_messages.text(app.locale, .label_removed)
            else
                null;
            const s = state(app);
            if (s.active and s.mode == .tree and s.tree.request == null and s.tree.nav.phase == .browse) {
                if (field(result, "snapshot")) |tree| {
                    const selected = if (s.tree.nav.selected_entry()) |entry| entry.id else null;
                    s.tree.entry = selected;
                    try adopt_tree(app, tree);
                }
            }
            if (message) |text| try app.notice("info", text);
            return true;
        }

        /// Called after a successful attach result is applied and before the
        /// shared draft is installed.
        pub fn attach_succeeded(app: *App) !void {
            const s = state(app);
            if (!s.active) return;
            if (s.mode == .sessions and s.picker.attaching != null) return Catalogs.close(app);
            if (s.mode == .tree and s.tree.attaching != null) {
                const text = s.tree.fork_notice;
                s.tree.fork_notice = null;
                defer if (text) |value| app.alloc.free(value);
                try Catalogs.close(app);
                if (text) |value| try app.notice("info", value);
            }
        }

        /// True when this helper started the failed attach. The picker keeps
        /// its selected row and shows the localized retry marker.
        pub fn attach_failed(app: *App, code: []const u8, message: ?[]const u8) !bool {
            const s = state(app);
            if (!s.active) return false;
            if (s.mode == .sessions) {
                const id = s.picker.attaching orelse return false;
                app.alloc.free(id);
                s.picker.attaching = null;
                s.picker.failure = resume_failure(code);
                Catalogs.changed(app);
                return true;
            }
            if (s.mode == .tree) {
                const id = s.tree.attaching orelse return false;
                app.alloc.free(id);
                s.tree.attaching = null;
                if (s.tree.fork_notice) |text| app.alloc.free(text);
                s.tree.fork_notice = null;
                try tree_feedback(app, message);
                return true;
            }
            return false;
        }

        /// App restore feedback closes the browser on success or returns it to
        /// the writer attestation on failure. It is not a transcript block.
        /// The host applies the restore while handling the RESTORE answer, so
        /// its outcome can arrive before that answer's response.
        pub fn session_event(app: *App, params: Value) !void {
            const s = state(app);
            if (!s.active or s.mode != .tree) return;
            if (!s.tree.restoring and s.tree.respond_request == null) return;
            if (!eql(string(field(params, "type")) orelse "", "notice")) return;
            const code = restore_outcome(string(field(params, "code")) orelse return) orelse return;
            if (s.tree.interaction) |interaction| try settle(app, interaction);
            if (code == .restored) return Catalogs.close(app);
            s.tree.restoring = false;
            // The answered preview is spent; a retry prepares a fresh one.
            s.tree.respond_request = null;
            if (s.tree.interaction) |interaction| app.alloc.free(interaction);
            s.tree.interaction = null;
            s.tree.action = .none;
            const nav = &s.tree.nav;
            nav.phase = .attest_writers;
            nav.external_writers_stopped = false;
            nav.restore_choice = false;
            try nav.set_feedback(app.alloc, string(field(params, "text")) orelse session_messages.text(app.locale, .navigation_not_applied));
            Catalogs.changed(app);
        }

        // -- resume picker -------------------------------------------------

        fn open_picker(app: *App, scope: session_catalog.Scope) !void {
            if (app.running()) return app.notice("warning", session_messages.text(app.locale, .resume_busy));
            // Sync state is not content: App.attach already waits for an
            // in-flight draft update before switching.
            if (stashed_draft(app)) {
                return app.notice("warning", settings_messages.text(app.locale, .clear_draft_before_switch));
            }
            const s = state(app);
            s.active = true;
            s.mode = .sessions;
            s.picker.scope = scope;
            s.picker.load_state = .loading;
            try request_page(app, false);
        }

        fn request_page(app: *App, append: bool) !void {
            const s = state(app);
            const picker = &s.picker;
            const query = s.query.items;
            picker.request = try app.send("_reirin/session/list", .{
                .actionable_for = app.session_id(),
                .workspace_root = if (picker.scope == .current_workspace) @as(?[]const u8, app.workspace_root) else null,
                .query = if (query.len == 0) null else @as(?[]const u8, query),
                .limit = page_limit(app),
                .cursor = if (append) @as(?[]const u8, picker.cursor) else null,
            });
            picker.appending = append;
            if (append) picker.loading_more = true else picker.loading_more = false;
        }

        fn adopt_page(app: *App, result: Value) !void {
            const picker = &state(app).picker;
            const sessions = array(field(result, "sessions")) orelse return error.InvalidRpcResponse;
            if (!picker.appending) picker.clear_rows(app.alloc);
            if (picker.cursor) |cursor| app.alloc.free(cursor);
            picker.cursor = null;
            for (sessions) |item| try append_summary(app.alloc, &picker.summaries, item);
            if (string(field(result, "next_cursor"))) |cursor| picker.cursor = try app.alloc.dupe(u8, cursor);
            picker.load_state = .ready;
            picker.loading_more = false;
            picker.appending = false;
            picker.selected = @min(picker.selected, picker.navigation_count() -| 1);
            Catalogs.changed(app);
        }

        fn route_sessions(app: *App, event: input_action.TerminalInputEvent) !bool {
            const picker = &state(app).picker;
            // An attach is in flight: the next key must not start another, but
            // text typed ahead belongs to the composer the picker restores.
            if (picker.attaching != null) {
                if (event == .raw and event.raw.byte >= 0x20 and event.raw.byte < 0x7f) try type_ahead(app, &.{event.raw.byte});
                return true;
            }
            switch (event) {
                .paste_byte => return true,
                .raw => |raw| switch (raw.byte) {
                    3 => return dismiss_sessions(app),
                    '\r', '\n' => return submit_sessions(app),
                    '\t' => return toggle_scope(app),
                    // Ctrl+N starts a new session instead of resuming one.
                    14 => {
                        try Catalogs.close(app);
                        try app.new_session_or_notice();
                        return true;
                    },
                    else => {},
                },
                .action => |decoded| switch (decoded.action) {
                    .escape => return dismiss_sessions(app),
                    .toggle_permission_mode => return toggle_scope(app),
                    .open_all_sessions => {
                        if (picker.scope != .all_workspaces) return toggle_scope(app);
                        return true;
                    },
                    .cursor_up, .history_up => return move_picker(app, -1),
                    .cursor_down, .history_down => return move_picker(app, 1),
                    .page_up => return move_picker(app, -@as(i64, picker_visible(app))),
                    .page_down => return move_picker(app, picker_visible(app)),
                    .mouse_wheel => |scroll| return move_picker(app, if (scroll.direction == .up) -1 else 1),
                    .toggle_full_transcript => return false,
                    else => {},
                },
            }
            _ = try Catalogs.edit_query(app, event);
            try query_changed(app);
            Catalogs.changed(app);
            return true;
        }

        fn move_picker(app: *App, delta: i64) !bool {
            const picker = &state(app).picker;
            const total = picker.navigation_count();
            if (total == 0) return true;
            const next = std.math.clamp(@as(i64, @intCast(picker.selected)) + delta, 0, @as(i64, @intCast(total - 1)));
            picker.selected = @intCast(next);
            picker.failure = null;
            picker.window_start = list_window.updateEdgeStart(picker.window_start, picker.summaries.items.len, @min(picker.selected, picker.summaries.items.len -| 1), picker_visible(app));
            // Reaching the last loaded row fetches the next page.
            if (picker.has_more() and !picker.loading_more and picker.request == null and picker.selected + 1 >= picker.summaries.items.len) {
                try request_page(app, true);
            }
            Catalogs.changed(app);
            return true;
        }

        /// True while a picker attach is in flight; its typed text goes to the
        /// saved composer instead of the query.
        pub fn attaching(app: *App) bool {
            const s = state(app);
            return s.active and s.mode == .sessions and s.picker.attaching != null;
        }

        /// Appends text typed while attaching to the saved composer, as main's
        /// session switch keeps type-ahead.
        pub fn type_ahead(app: *App, bytes: []const u8) !void {
            const saved = if (app.surfaces.composer) |*value| value else return;
            _ = saved.edit.setCursor(saved.edit.input.items.len);
            try saved.edit.insertSlice(app.alloc, bytes);
            app.draft_edited();
        }

        fn toggle_scope(app: *App) !bool {
            const picker = &state(app).picker;
            picker.scope = switch (picker.scope) {
                .current_workspace => .all_workspaces,
                .all_workspaces => .current_workspace,
            };
            picker.clear_rows(app.alloc);
            picker.failure = null;
            picker.load_state = .loading;
            try request_page(app, false);
            Catalogs.changed(app);
            return true;
        }

        fn submit_sessions(app: *App) !bool {
            const picker = &state(app).picker;
            if (picker.load_state != .ready) return true;
            if (picker.load_more_selected()) {
                if (!picker.loading_more and picker.request == null) try request_page(app, true);
                Catalogs.changed(app);
                return true;
            }
            const summary = picker.selected_summary() orelse return true;
            if (app.session_id()) |current| {
                if (eql(current, summary.id)) {
                    try Catalogs.close(app);
                    return true;
                }
            }
            const id = try app.alloc.dupe(u8, summary.id);
            picker.failure = null;
            picker.attaching = id;
            app.attach(id) catch |err| {
                // The App already reported a busy refusal.
                if (state(app).picker.attaching) |owned| app.alloc.free(owned);
                state(app).picker.attaching = null;
                if (err != error.SessionNavigationBusy) return err;
            };
            Catalogs.changed(app);
            return true;
        }

        /// Esc before any session was attached starts a fresh one, as main
        /// does when `-r` is cancelled.
        fn dismiss_sessions(app: *App) !bool {
            const startup = app.session_id() == null;
            try Catalogs.close(app);
            if (startup) try app.new_session_or_notice();
            return true;
        }

        fn page_limit(app: *App) usize {
            return resume_page_limit(app.shell.layout.rows);
        }

        /// Session rows the footer paints for this menu, so the selection
        /// window scrolls in step with them. The paged layout spends one of
        /// its navigation rows on "Load more", which is not a session row.
        fn picker_visible(app: *App) u16 {
            const picker = &state(app).picker;
            const budget = picker_presentation.inlinePickerRowBudgetCapped(app.shell.layout.rows, 0, 0, resume_menu.max_inline_rows);
            const rows = resume_menu.visibleNavigationItemsForBudget(picker.projection(state(app).query.items), budget);
            return @max(rows -| @intFromBool(picker.has_more() and rows > 1), 1);
        }

        // -- tree, fork and recovery -----------------------------------------

        fn open_tree(app: *App, mode: navigation.Mode, selector: []const u8) !void {
            const usage = if (mode == .fork) session_messages.text(app.locale, .fork_usage) else session_messages.text(app.locale, .tree_usage);
            var entry: ?u64 = null;
            if (selector.len != 0) {
                if (mode == .recover) {
                    if (!valid_backup_id(selector)) return app.notice("warning", usage);
                } else {
                    const command = navigation.parse_command(mode, selector) catch return app.notice("warning", usage);
                    if (command != .select) return app.notice("warning", usage);
                    entry = command.select;
                }
            }
            const session = app.session_id() orelse return app.notice("warning", session_messages.text(app.locale, .navigation_unavailable));
            if (app.running()) return app.notice("warning", session_messages.text(app.locale, .navigation_busy));
            if (stashed_draft(app)) return app.notice("warning", session_messages.text(app.locale, .navigation_draft));
            const s = state(app);
            s.tree.deinit(app.alloc);
            s.tree.mode = mode;
            s.tree.entry = entry;
            if (mode == .recover and selector.len != 0) s.tree.backup = try app.alloc.dupe(u8, selector);
            s.tree.request = try app.send("_reirin/session/tree", .{ .session_id = session });
            s.active = true;
            s.mode = .tree;
        }

        fn adopt_tree(app: *App, result: Value) !void {
            const s = state(app);
            var next: navigation.State = .{ .active = true, .mode = s.tree.mode };
            errdefer next.deinit(app.alloc);
            const loaded = if (s.tree.mode == .recover)
                load_recovery(app.alloc, &next, result, s.tree.backup, app.locale)
            else
                load_tree(app.alloc, &next, result);
            loaded catch |err| {
                next.deinit(app.alloc);
                try notice_format(app, "warning", .navigation_failed, @errorName(err));
                return Catalogs.close(app);
            };
            if (s.tree.entry) |id| {
                if (!next.select_id(id)) {
                    next.deinit(app.alloc);
                    try app.notice("warning", session_messages.text(app.locale, .navigation_entry_missing));
                    return Catalogs.close(app);
                }
            }
            s.tree.nav.deinit(app.alloc);
            s.tree.nav = next;
            Catalogs.changed(app);
        }

        fn route_tree(app: *App, event: input_action.TerminalInputEvent) !bool {
            const tree = &state(app).tree;
            const nav = &tree.nav;
            const escape = switch (event) {
                .raw => |raw| raw.byte == 3,
                .action => |decoded| decoded.action == .escape,
                .paste_byte => false,
            };
            if (!nav.active) {
                if (escape) try close_tree(app);
                return true;
            }
            // Typing stays live while the host prepares a preview: RESTORE may
            // be typed before its confirmation arrives. Other keys wait.
            const busy = tree.busy();
            const confirming = nav.phase == .confirm_restore and tree.respond_request == null and !tree.restoring and tree.attaching == null;
            if (busy and !escape and !confirming) return true;
            switch (event) {
                .paste_byte => return true,
                .raw => |raw| switch (raw.byte) {
                    3 => {
                        try close_tree(app);
                        return true;
                    },
                    '\r', '\n' => {
                        if (!busy or confirming) try submit_tree(app);
                        return true;
                    },
                    '\t' => {
                        nav.cycle_filter();
                        Catalogs.changed(app);
                        return true;
                    },
                    else => {},
                },
                .action => |decoded| switch (decoded.action) {
                    .escape => {
                        try cancel_tree(app);
                        return true;
                    },
                    .ignore, .composer_shortcut, .delete_next, .delete_word_left, .delete_word_right, .clear_line, .home, .end => {},
                    else => if (busy) return true,
                },
            }
            if (!busy) switch (event) {
                .action => |decoded| switch (decoded.action) {
                    .cursor_up, .history_up => return move_tree(app, -1),
                    .cursor_down, .history_down => return move_tree(app, 1),
                    .page_up => return move_tree(app, -@as(i32, tree_visible(app))),
                    .page_down => return move_tree(app, tree_visible(app)),
                    .mouse_wheel => |scroll| return move_tree(app, if (scroll.direction == .up) -1 else 1),
                    .cursor_left, .cursor_right => if (nav.phase == .browse) {
                        const before = nav.selected;
                        nav.fold(decoded.action == .cursor_left);
                        if (nav.selected != before) selection_motion.queueMove(&app.shell.render_requests, .session_tree);
                        Catalogs.changed(app);
                        return true;
                    },
                    .toggle_full_transcript, .open_all_sessions, .open_model_catalog, .toggle_permission_mode => return true,
                    else => {},
                },
                .raw, .paste_byte => {},
            };
            _ = try Catalogs.edit_query(app, event);
            try query_changed(app);
            Catalogs.changed(app);
            return true;
        }

        fn move_tree(app: *App, delta: i32) !bool {
            const nav = &state(app).tree.nav;
            const before = nav.selected;
            nav.move(delta, tree_visible(app));
            if (nav.phase == .browse and nav.selected != before) selection_motion.queueMove(&app.shell.render_requests, .session_tree);
            Catalogs.changed(app);
            return true;
        }

        fn tree_visible(app: *App) u16 {
            return tree_presentation.visible_items(picker_presentation.inlinePickerRowBudgetCapped(app.shell.layout.rows, 0, 0, tree_presentation.max_inline_rows));
        }

        fn submit_tree(app: *App) !void {
            const s = state(app);
            const tree = &s.tree;
            const nav = &tree.nav;
            const phase = nav.phase;
            const selection = nav.submit(app.input_runtime.edit_state.input.items);
            if (nav.phase != phase) {
                Catalogs.clear_query(app);
                s.query.clearRetainingCapacity();
                if (nav.phase == .confirm_restore) try prepare_restore(app);
            }
            Catalogs.changed(app);
            const chosen = selection orelse return;
            const session = app.session_id() orelse return;
            switch (chosen.mode) {
                .fork => {
                    tree.action_request = try app.send("_reirin/session/fork", .{ .session_id = session, .entry_id = chosen.id });
                    tree.action = .fork;
                },
                .tree, .recover => if (chosen.restore_files) {
                    try respond_restore(app);
                } else {
                    tree.action_request = try app.send("_reirin/session/tree_action", .{ .session_id = session, .action = "select", .entry_id = chosen.id });
                    tree.action = .select;
                },
            }
        }

        /// Writers are attested; the host now prepares the exact preview and
        /// its typed-RESTORE confirmation.
        fn prepare_restore(app: *App) !void {
            const tree = &state(app).tree;
            const target = tree.nav.target() orelse return;
            const session = app.session_id() orelse return;
            tree.action_request = if (tree.mode == .recover)
                try app.send("_reirin/session/tree_action", .{ .session_id = session, .action = "recover", .backup_id = target.backup_id orelse return })
            else
                try app.send("_reirin/session/tree_action", .{ .session_id = session, .action = "restore", .entry_id = target.id });
            tree.action = .restore;
        }

        fn respond_restore(app: *App) !void {
            const tree = &state(app).tree;
            const session = app.session_id() orelse return;
            const interaction = tree.interaction orelse {
                // The preview is still being prepared: answer it on arrival.
                // An expired or cancelled preview is prepared again.
                if (tree.action_request != null) tree.confirm_queued = true else try prepare_restore(app);
                Catalogs.changed(app);
                return;
            };
            tree.confirm_queued = false;
            tree.respond_request = try app.send("_reirin/interaction/respond", .{
                .session_id = session,
                .interaction_id = interaction,
                .value = .{ .confirmed = true, .typed = "RESTORE" },
            });
        }

        fn tree_action_done(app: *App, result: Value) !void {
            const tree = &state(app).tree;
            const action = tree.action;
            switch (action) {
                .none => {},
                // The host installed the branch and the restored draft.
                .select => return Catalogs.close(app),
                .restore => {
                    tree.action = .none;
                    if (tree.interaction == null) {
                        const id = string(field(result, "interaction_id")) orelse return error.InvalidRpcResponse;
                        tree.interaction = try app.alloc.dupe(u8, id);
                    }
                    // Backed out while the preview was prepared.
                    if (tree.nav.phase != .confirm_restore) {
                        tree.confirm_queued = false;
                        try cancel_tree_interaction(app);
                    } else if (tree.confirm_queued) try respond_restore(app);
                },
                .fork => {
                    tree.action = .none;
                    const session = field(result, "session") orelse return error.InvalidRpcResponse;
                    const id = string(field(session, "session_id")) orelse return error.InvalidRpcResponse;
                    const text = try app_locale.alloc_format(app.alloc, app.locale, session_messages.Messages, .forked, .{id});
                    errdefer app.alloc.free(text);
                    const owned = try app.alloc.dupe(u8, id);
                    tree.attaching = owned;
                    tree.fork_notice = text;
                    app.attach(owned) catch |err| {
                        const current = &state(app).tree;
                        if (current.attaching) |value| app.alloc.free(value);
                        if (current.fork_notice) |value| app.alloc.free(value);
                        current.attaching = null;
                        current.fork_notice = null;
                        if (err != error.SessionNavigationBusy) return err;
                    };
                },
            }
            Catalogs.changed(app);
        }

        fn tree_feedback(app: *App, message: ?[]const u8) !void {
            const body = try app_locale.alloc_format(app.alloc, app.locale, session_messages.Messages, .navigation_failed, .{message orelse session_messages.text(app.locale, .navigation_not_applied)});
            defer app.alloc.free(body);
            try state(app).tree.nav.set_feedback(app.alloc, body);
            Catalogs.changed(app);
        }

        /// Esc backs out of restore intent before closing the browser.
        fn cancel_tree(app: *App) !void {
            const s = state(app);
            const nav = &s.tree.nav;
            if (nav.phase == .browse) return close_tree(app);
            try cancel_tree_interaction(app);
            // A preview still being prepared stays owned so its confirmation
            // is cancelled on arrival.
            if (s.tree.action_request == null) s.tree.action = .none;
            s.tree.confirm_queued = false;
            s.tree.restoring = false;
            nav.cancel();
            nav.query.clearRetainingCapacity();
            Catalogs.clear_query(app);
            s.query.clearRetainingCapacity();
            Catalogs.changed(app);
        }

        fn close_tree(app: *App) !void {
            try cancel_tree_interaction(app);
            try Catalogs.close(app);
        }

        fn cancel_tree_interaction(app: *App) !void {
            const tree = &state(app).tree;
            const id = tree.interaction orelse return;
            tree.interaction = null;
            defer app.alloc.free(id);
            try cancel_interaction(app, id);
        }

        // -- shared ------------------------------------------------------------

        fn remember_query(app: *App, text: []const u8) !void {
            const query = &state(app).query;
            query.clearRetainingCapacity();
            try query.appendSlice(app.alloc, text);
        }

        /// Draft text or attachments stashed when the catalog borrowed the
        /// composer. Session switches never discard an unsent draft.
        fn stashed_draft(app: *App) bool {
            const saved = app.surfaces.composer orelse return false;
            return draft_has_content(saved.edit.input.items, saved.entities.pasted_blocks.items.len, if (comptime @hasField(App, "pending_images")) app.pending_images.items.len else 0);
        }

        fn cancel_interaction(app: *App, id: []const u8) !void {
            const session = app.session_id() orelse return;
            _ = try app.send("_reirin/interaction/cancel", .{ .session_id = session, .interaction_id = id });
            try settle(app, id);
        }

        /// Shares the surfaces lifecycle: a settled id is never reopened and
        /// is pruned when the host stops listing it.
        fn settle(app: *App, id: []const u8) !void {
            for (app.surfaces.settled.items) |item| if (eql(item, id)) return;
            const owned = try app.alloc.dupe(u8, id);
            errdefer app.alloc.free(owned);
            try app.surfaces.settled.append(app.alloc, owned);
        }

        fn notice_format(app: *App, level: []const u8, comptime msg: session_messages.Msg, detail: ?[]const u8) !void {
            const body = try app_locale.alloc_format(app.alloc, app.locale, session_messages.Messages, msg, .{detail orelse session_messages.text(app.locale, .navigation_not_applied)});
            defer app.alloc.free(body);
            try app.notice(level, body);
        }
    };
}

// ---------------------------------------------------------------------------
// Wire adapters (pure, owned results)

const RestoreOutcome = enum { restored, failed };

/// Notice codes the host publishes after a confirmed workspace restore.
fn restore_outcome(code: []const u8) ?RestoreOutcome {
    if (eql(code, "workspace_restored")) return .restored;
    if (eql(code, "workspace_restore_failed")) return .failed;
    return null;
}

/// Main's resume page size: fill the screen minus composer/divider/hint
/// chrome (4), header (1), gap (1) and the trailing Load more row (1),
/// floored so short terminals still page usefully.
fn resume_page_limit(rows: u16) usize {
    return @min(max_page_limit, @max(@as(usize, rows -| 7), session_store.default_resume_page_limit));
}

fn resume_failure(code: []const u8) session_catalog.ResumeFailure {
    if (eql(code, "session_busy")) return .open_elsewhere;
    if (eql(code, "session_updating")) return .being_updated;
    return .unavailable;
}

/// Whitespace alone is not a draft worth protecting; pasted blocks and
/// images are, even with no visible text.
fn draft_has_content(text: []const u8, pasted_blocks: usize, images: usize) bool {
    return std.mem.trim(u8, text, " \t\r\n").len != 0 or pasted_blocks != 0 or images != 0;
}

fn valid_backup_id(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return false;
    return true;
}

fn contains_interaction(items: []const Value, id: []const u8) bool {
    for (items) |item| if (eql(string(field(item, "interaction_id")) orelse "", id)) return true;
    return false;
}

fn append_summary(alloc: Allocator, list: *std.ArrayList(SessionSummary), item: Value) !void {
    const id = string(field(item, "session_id")) orelse return error.InvalidRpcResponse;
    try list.ensureUnusedCapacity(alloc, 1);
    var summary: SessionSummary = .{
        .id = try alloc.dupe(u8, id),
        .created_at_ms = integer(field(item, "created_at_ms")) orelse 0,
        .updated_at_ms = integer(field(item, "updated_at_ms")) orelse 0,
        .conversation_language = ConversationLanguage.default(),
        .history_len = unsigned(field(item, "history_len")) orelse 0,
    };
    errdefer summary.deinit(alloc);
    if (string(field(item, "workspace_root"))) |root| summary.workspace_root = try alloc.dupe(u8, root);
    if (string(field(item, "title"))) |title| summary.title = try alloc.dupe(u8, title);
    list.appendAssumeCapacity(summary);
}

fn entry_kind(name: []const u8) navigation.EntryKind {
    if (eql(name, "user")) return .user;
    if (eql(name, "assistant") or eql(name, "interrupted")) return .assistant;
    if (eql(name, "tool_call") or eql(name, "tool_result")) return .tool;
    if (eql(name, "context_checkpoint")) return .checkpoint;
    if (eql(name, "turn_completed")) return .completed;
    return .summary;
}

/// Builds the browser from a host `SessionTree`. The durable leaf is often a
/// hidden completion frame, so focus its nearest visible ancestor.
fn load_tree(alloc: Allocator, nav: *navigation.State, tree: Value) !void {
    const entries = array(field(tree, "entries")) orelse return error.InvalidSessionTree;
    const selected = unsigned(field(tree, "selected")) orelse 0;
    if (selected > entries.len) return error.InvalidSessionTree;
    nav.head_id = selected;
    const parents = try alloc.alloc(usize, entries.len);
    defer alloc.free(parents);
    const depths = try alloc.alloc(usize, entries.len + 1);
    defer alloc.free(depths);
    for (entries, 0..) |item, index| {
        if (unsigned(field(item, "id")) != index + 1) return error.InvalidSessionTree;
        const parent = unsigned(field(item, "parent_id")) orelse 0;
        if (parent > index) return error.InvalidSessionTree;
        parents[index] = parent;
    }
    var visible_head = selected;
    while (visible_head != 0) {
        const kind = entry_kind(string(field(entries[visible_head - 1], "kind")) orelse "");
        const visible = if (nav.mode == .fork) kind == .user else kind != .tool and kind != .checkpoint;
        if (visible) break;
        visible_head = parents[visible_head - 1];
    }
    depths[0] = 0;
    for (entries, 0..) |item, index| {
        const id = index + 1;
        depths[id] = depths[parents[index]] + 1;
        const kind_name = string(field(item, "kind")) orelse "";
        // A user's restorable bytes are its own before bytes, never its
        // parent's after bytes.
        const checkpoint = if (eql(kind_name, "user")) string(field(item, "before_checkpoint")) else string(field(item, "checkpoint"));
        try nav.append(alloc, .{
            .id = id,
            .parent_id = if (parents[index] == 0) null else parents[index],
            .depth = depths[id] - 1,
            .kind = entry_kind(kind_name),
            .text = string(field(item, "text")) orelse "",
            .label = string(field(item, "label")),
            .active = id == visible_head,
            .checkpoint_available = checkpoint != null,
        });
    }
    try nav.order_preorder(alloc);
    nav.selected = nav.count() -| 1;
    for (0..nav.count()) |index| {
        if (nav.entry_at(index).?.active) {
            nav.selected = index;
            break;
        }
    }
}

/// Lists durable backups, incomplete journals first.
fn load_recovery(alloc: Allocator, nav: *navigation.State, tree: Value, requested: ?[]const u8, locale: i18n.Locale) !void {
    const backups = array(field(tree, "backups")) orelse return error.InvalidSessionTree;
    for ([_]bool{ true, false }) |pending_first| {
        for (backups) |backup| {
            const journal_state = string(field(backup, "state")) orelse continue;
            if (eql(journal_state, "incomplete") != pending_first) continue;
            const backup_id = string(field(backup, "backup_id")) orelse continue;
            if (requested) |id| if (!eql(id, backup_id)) continue;
            const label = if (eql(journal_state, "incomplete"))
                session_messages.text(locale, .journal_incomplete)
            else if (eql(journal_state, "recovered"))
                session_messages.text(locale, .journal_recovered)
            else
                session_messages.text(locale, .journal_completed);
            const text = try app_locale.alloc_format(alloc, locale, session_messages.Messages, .backup_entry, .{ label, backup_id });
            defer alloc.free(text);
            try nav.append(alloc, .{
                .id = nav.entries.items.len + 1,
                .kind = .backup,
                .text = text,
                .checkpoint_available = true,
                .backup_id = backup_id,
                .journal_name = string(field(backup, "journal_name")),
            });
        }
    }
    if (requested != null and nav.entries.items.len == 0) return error.WorkspaceBackupNotFound;
}

fn eql(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

fn field(value: Value, key: []const u8) ?Value {
    if (value != .object) return null;
    return value.object.get(key);
}

fn string(value: ?Value) ?[]const u8 {
    const present = value orelse return null;
    return if (present == .string) present.string else null;
}

fn array(value: ?Value) ?[]const Value {
    const present = value orelse return null;
    return if (present == .array) present.array.items else null;
}

fn integer(value: ?Value) ?i64 {
    const present = value orelse return null;
    return if (present == .integer) present.integer else null;
}

fn unsigned(value: ?Value) ?usize {
    const number = integer(value) orelse return null;
    return if (number < 0) null else @intCast(number);
}

// ---------------------------------------------------------------------------
// Tests

fn parse(json: []const u8) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, std.testing.allocator, json, .{});
}

test "session tree focuses the visible ancestor and keeps sibling preorder" {
    const alloc = std.testing.allocator;
    var parsed = try parse(
        \\{"revision":3,"selected":5,"root_checkpoint":null,"entries":[
        \\{"id":1,"parent_id":0,"kind":"user","timestamp_ms":1,"text":"base","label":null,"checkpoint":"after","before_checkpoint":"before-1","selected":false},
        \\{"id":2,"parent_id":1,"kind":"assistant","timestamp_ms":2,"text":"left","label":"kept","checkpoint":null,"before_checkpoint":null,"selected":false},
        \\{"id":3,"parent_id":1,"kind":"assistant","timestamp_ms":3,"text":"right","label":null,"checkpoint":"after-3","before_checkpoint":null,"selected":false},
        \\{"id":4,"parent_id":3,"kind":"tool_call","timestamp_ms":4,"text":"tool","label":null,"checkpoint":null,"before_checkpoint":null,"selected":false},
        \\{"id":5,"parent_id":4,"kind":"turn_completed","timestamp_ms":5,"text":"done","label":null,"checkpoint":null,"before_checkpoint":null,"selected":true}],"backups":[]}
    );
    defer parsed.deinit();
    var nav: navigation.State = .{ .active = true, .mode = .tree };
    defer nav.deinit(alloc);
    try load_tree(alloc, &nav, parsed.value);
    for ([_]u64{ 1, 2, 3, 4, 5 }, nav.entries.items) |id, entry| try std.testing.expectEqual(id, entry.id);
    // A user entry restores its own before bytes, not the after bytes.
    try std.testing.expect(nav.entries.items[0].checkpoint_available);
    try std.testing.expect(!nav.entries.items[1].checkpoint_available);
    try std.testing.expectEqualStrings("kept", nav.entries.items[1].label.?);
    try std.testing.expectEqual(@as(u64, 5), nav.selected_entry().?.id);
    try std.testing.expectEqual(@as(u64, 5), nav.head_id);
}

test "fork browser focuses the nearest user entry and selects explicit ids" {
    const alloc = std.testing.allocator;
    var parsed = try parse(
        \\{"selected":2,"entries":[
        \\{"id":1,"parent_id":0,"kind":"user","text":"first"},
        \\{"id":2,"parent_id":1,"kind":"assistant","text":"reply"},
        \\{"id":3,"parent_id":0,"kind":"user","text":"other"}]}
    );
    defer parsed.deinit();
    var nav: navigation.State = .{ .active = true, .mode = .fork };
    defer nav.deinit(alloc);
    try load_tree(alloc, &nav, parsed.value);
    try std.testing.expectEqual(@as(u64, 1), nav.selected_entry().?.id);
    try std.testing.expect(nav.select_id(3));
    try std.testing.expectEqual(@as(u64, 3), nav.submit("").?.id);
    try std.testing.expect(!nav.select_id(2));
}

test "bare /fork opens the fork browser and Enter forks rather than navigating in place" {
    const Catalogs = @import("daemon_catalogs.zig").Runtime(TransitionApp);
    var app: TransitionApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.surfaces.composer = @import("../core/input/composer_stash.zig").State.capture(app.input_runtime.composerStashView());
    try std.testing.expect(try Catalogs.execute_local_command(&app, " /fork "));
    try std.testing.expect(app.sessions().active);
    try std.testing.expectEqual(navigation.Mode.fork, app.sessions().tree.mode);
    try std.testing.expect(try app.respond(
        \\{"selected":2,"entries":[{"id":1,"parent_id":0,"kind":"user","text":"base"},{"id":2,"parent_id":1,"kind":"assistant","text":"reply"}],"backups":[]}
    ));
    try app.key('\r');
    try std.testing.expect(std.mem.find(u8, app.last_method(), "_reirin/session/fork") != null);
    try std.testing.expect(std.mem.find(u8, app.last_method(), "\"entry_id\":1") != null);
    // Bare `/tree` stays the host's tree outcome.
    try std.testing.expect(!try Catalogs.execute_local_command(&app, "/tree"));
}

test "session tree rejects forward parents and noncontiguous ids" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        \\{"selected":0,"entries":[{"id":2,"parent_id":0,"kind":"user","text":"x"}]}
        ,
        \\{"selected":0,"entries":[{"id":1,"parent_id":1,"kind":"user","text":"x"}]}
        ,
        \\{"selected":4,"entries":[{"id":1,"parent_id":0,"kind":"user","text":"x"}]}
        ,
    }) |json| {
        var parsed = try parse(json);
        defer parsed.deinit();
        var nav: navigation.State = .{ .active = true };
        defer nav.deinit(alloc);
        try std.testing.expectError(error.InvalidSessionTree, load_tree(alloc, &nav, parsed.value));
    }
}

test "restore transitions require choice, STOPPED, then the typed RESTORE" {
    const alloc = std.testing.allocator;
    var parsed = try parse(
        \\{"selected":1,"entries":[{"id":1,"parent_id":0,"kind":"user","text":"x","before_checkpoint":"b"}]}
    );
    defer parsed.deinit();
    var nav: navigation.State = .{ .active = true, .mode = .tree };
    defer nav.deinit(alloc);
    try load_tree(alloc, &nav, parsed.value);
    try std.testing.expect(nav.submit("") == null);
    try std.testing.expectEqual(navigation.Phase.choose_restore, nav.phase);
    nav.move(1, 10);
    try std.testing.expect(nav.submit("") == null);
    try std.testing.expectEqual(navigation.Phase.attest_writers, nav.phase);
    try std.testing.expect(nav.submit("STOPPED") == null);
    try std.testing.expectEqual(navigation.Phase.confirm_restore, nav.phase);
    try std.testing.expect(nav.submit("restore") == null);
    const selection = nav.submit("RESTORE").?;
    try std.testing.expect(selection.restore_files);
    nav.cancel();
    try std.testing.expectEqual(navigation.Phase.browse, nav.phase);
}

test "recovery lists incomplete backups first and filters a requested backup" {
    const alloc = std.testing.allocator;
    const done = "a" ** 64;
    const pending = "b" ** 64;
    var parsed = try parse(
        \\{"entries":[],"backups":[
        \\{"journal_name":"one","target_id":"t","backup_id":"
    ++ done ++
        \\","state":"completed","recovered_by":null},
        \\{"journal_name":"two","target_id":"t","backup_id":"
    ++ pending ++
        \\","state":"incomplete","recovered_by":null}]}
    );
    defer parsed.deinit();
    var nav: navigation.State = .{ .active = true, .mode = .recover };
    defer nav.deinit(alloc);
    try load_recovery(alloc, &nav, parsed.value, null, .en);
    try std.testing.expectEqualStrings(pending, nav.entries.items[0].backup_id.?);
    try std.testing.expectEqualStrings("two", nav.entries.items[0].journal_name.?);
    try std.testing.expectEqualStrings(done, nav.entries.items[1].backup_id.?);
    var filtered: navigation.State = .{ .active = true, .mode = .recover };
    defer filtered.deinit(alloc);
    try load_recovery(alloc, &filtered, parsed.value, done, .en);
    try std.testing.expectEqual(@as(usize, 1), filtered.entries.items.len);
    var missing: navigation.State = .{ .active = true, .mode = .recover };
    defer missing.deinit(alloc);
    try std.testing.expectError(error.WorkspaceBackupNotFound, load_recovery(alloc, &missing, parsed.value, "c" ** 64, .en));
    try std.testing.expect(valid_backup_id(done));
    try std.testing.expect(!valid_backup_id("../backup"));
}

test "session summaries are owned independently of the response" {
    const alloc = std.testing.allocator;
    var list: std.ArrayList(SessionSummary) = .empty;
    defer {
        for (list.items) |*summary| summary.deinit(alloc);
        list.deinit(alloc);
    }
    {
        var parsed = try parse(
            \\{"session_id":"s-1","title":"Protocol","workspace_root":"/w","created_at_ms":1,"updated_at_ms":9,"running":false,"history_len":4}
        );
        defer parsed.deinit();
        try append_summary(alloc, &list, parsed.value);
        var missing = try parse("{\"title\":\"no id\"}");
        defer missing.deinit();
        try std.testing.expectError(error.InvalidRpcResponse, append_summary(alloc, &list, missing.value));
    }
    try std.testing.expectEqualStrings("s-1", list.items[0].id);
    try std.testing.expectEqualStrings("Protocol", list.items[0].title.?);
    try std.testing.expectEqualStrings("/w", list.items[0].workspace_root.?);
    try std.testing.expectEqual(@as(i64, 9), list.items[0].updated_at_ms);
    try std.testing.expectEqual(@as(usize, 4), list.items[0].history_len);
}

test "picker paging selects load more and attach failures map to retry markers" {
    var picker: Picker = .{ .load_state = .ready };
    const alloc = std.testing.allocator;
    defer picker.deinit(alloc);
    var parsed = try parse("{\"session_id\":\"only\",\"updated_at_ms\":1}");
    defer parsed.deinit();
    try append_summary(alloc, &picker.summaries, parsed.value);
    try std.testing.expectEqual(@as(usize, 1), picker.navigation_count());
    picker.cursor = try alloc.dupe(u8, "only");
    try std.testing.expectEqual(@as(usize, 2), picker.navigation_count());
    picker.selected = 1;
    try std.testing.expect(picker.load_more_selected());
    try std.testing.expect(picker.selected_summary() == null);
    const filtered = picker.projection("server-filtered query");
    try std.testing.expect(filtered.itemAt(0) != null);
    try std.testing.expect(filtered.isLoadMoreIndex(1));
    try std.testing.expectEqual(session_catalog.ResumeFailure.open_elsewhere, resume_failure("session_busy"));
    try std.testing.expectEqual(session_catalog.ResumeFailure.being_updated, resume_failure("session_updating"));
    try std.testing.expectEqual(session_catalog.ResumeFailure.unavailable, resume_failure(""));
    // A 15-row terminal pages ten sessions so an eleventh shows Load more.
    try std.testing.expectEqual(@as(usize, 10), resume_page_limit(15));
    try std.testing.expectEqual(@as(usize, 33), resume_page_limit(40));
    try std.testing.expectEqual(max_page_limit, resume_page_limit(500));
}

/// Minimal daemon App: records requests and attaches, answers nothing.
const TransitionApp = struct {
    const surfaces_mod = @import("daemon_surfaces.zig");
    alloc: Allocator,
    locale: i18n.Locale = .en,
    workspace_root: []const u8 = "/workspace",
    current_session: ?[]const u8 = "current",
    is_running: bool = false,
    draft_dirty: bool = false,
    draft_inflight: ?u64 = null,
    submit_inflight: ?u64 = null,
    shell: struct {
        layout: types.Layout = .{ .rows = 40, .cols = 120, .content_bottom = 0, .divider_top_row = 0, .input_row = 0, .divider_bottom_row = 0, .hint_row = 0 },
        render_requests: @import("render_request.zig").RenderRequestState = .{},
    } = .{},
    input_runtime: @import("../core/input/runtime.zig").Runtime = .{},
    surfaces: surfaces_mod.State = .{},
    next_id: u64 = 0,
    methods: std.ArrayList([]u8) = .empty,
    attached: std.ArrayList([]u8) = .empty,
    notices: std.ArrayList([]u8) = .empty,
    commands: std.ArrayList([]u8) = .empty,
    new_sessions: usize = 0,

    fn deinit(self: *TransitionApp) void {
        self.surfaces.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        for ([_]*std.ArrayList([]u8){ &self.methods, &self.attached, &self.notices, &self.commands }) |list| {
            for (list.items) |item| self.alloc.free(item);
            list.deinit(self.alloc);
        }
    }

    pub fn send(self: *TransitionApp, method: []const u8, params: anytype) !u64 {
        const line = try std.json.Stringify.valueAlloc(self.alloc, .{ .method = method, .params = params }, .{});
        errdefer self.alloc.free(line);
        try self.methods.append(self.alloc, line);
        self.next_id += 1;
        return self.next_id;
    }
    pub fn attach(self: *TransitionApp, id: []const u8) !void {
        try self.attached.append(self.alloc, try self.alloc.dupe(u8, id));
    }
    pub fn new_session_or_notice(self: *TransitionApp) !void {
        self.new_sessions += 1;
    }
    pub fn draft_edited(self: *TransitionApp) void {
        self.draft_dirty = true;
    }
    pub fn execute_command(self: *TransitionApp, line: []const u8) !void {
        try self.commands.append(self.alloc, try self.alloc.dupe(u8, line));
    }
    pub fn notice(self: *TransitionApp, _: []const u8, text: []const u8) !void {
        try self.notices.append(self.alloc, try self.alloc.dupe(u8, text));
    }
    pub fn session_id(self: *const TransitionApp) ?[]const u8 {
        return self.current_session;
    }
    pub fn running(self: *const TransitionApp) bool {
        return self.is_running;
    }
    pub fn install_draft(_: *TransitionApp, _: Value) !void {}
    pub fn command_result(_: *TransitionApp, _: []const u8, _: Value) !void {}

    fn last_method(self: *const TransitionApp) []const u8 {
        return self.methods.items[self.methods.items.len - 1];
    }

    fn respond(self: *TransitionApp, json: []const u8) !bool {
        var parsed = try parse(json);
        defer parsed.deinit();
        return Runtime(TransitionApp).apply_response(self, self.next_id, "", parsed.value);
    }

    fn key(self: *TransitionApp, byte: u8) !void {
        _ = try Runtime(TransitionApp).route_input(self, .{ .raw = .{ .byte = byte } });
    }

    fn action(self: *TransitionApp, value: input_action.Action) !void {
        _ = try Runtime(TransitionApp).route_input(self, .{ .action = .{ .action = value } });
    }

    fn sessions(self: *TransitionApp) *State {
        return &self.surfaces.catalogs.sessions;
    }
};

fn open_catalog(app: *TransitionApp, target: []const u8, selector: []const u8) !void {
    const Catalogs = @import("daemon_catalogs.zig").Runtime(TransitionApp);
    if (app.surfaces.composer == null) app.surfaces.composer = @import("../core/input/composer_stash.zig").State.capture(app.input_runtime.composerStashView());
    _ = try Runtime(TransitionApp).open_at(app, target, selector);
    if (!app.sessions().active) try Catalogs.close(app);
}

test "resume picker pages, retries a busy attach on the same row, and closes on success" {
    var app: TransitionApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try open_catalog(&app, "session_picker", "");
    try std.testing.expect(app.sessions().active);
    try std.testing.expect(std.mem.find(u8, app.last_method(), "\"workspace_root\":\"/workspace\"") != null);
    try std.testing.expect(try app.respond(
        \\{"sessions":[{"session_id":"a","title":"A","updated_at_ms":2},{"session_id":"b","title":"B","updated_at_ms":1}],"next_cursor":"b"}
    ));
    try app.action(.cursor_down);
    try app.action(.cursor_down);
    // Reaching the load-more row fetched the next page from the cursor.
    try std.testing.expect(std.mem.find(u8, app.last_method(), "\"cursor\":\"b\"") != null);
    try std.testing.expect(try app.respond(
        \\{"sessions":[{"session_id":"c","title":"C","updated_at_ms":0}]}
    ));
    try std.testing.expectEqual(@as(usize, 3), app.sessions().picker.summaries.items.len);
    try std.testing.expect(!app.sessions().picker.has_more());
    try app.action(.cursor_up);
    try app.key('\r');
    try std.testing.expectEqualStrings("b", app.attached.items[0]);
    // Keys never start a second attach while one is pending.
    try app.key('\r');
    try std.testing.expectEqual(@as(usize, 1), app.attached.items.len);
    try std.testing.expect(try Runtime(TransitionApp).attach_failed(&app, "session_busy", null));
    try std.testing.expect(app.sessions().active);
    try std.testing.expectEqual(session_catalog.ResumeFailure.open_elsewhere, app.sessions().picker.failure.?);
    try std.testing.expectEqualStrings("b", app.sessions().picker.selected_summary().?.id);
    try app.key('\r');
    try std.testing.expectEqualStrings("b", app.attached.items[1]);
    try Runtime(TransitionApp).attach_succeeded(&app);
    try std.testing.expect(!app.sessions().active);
    try std.testing.expect(app.surfaces.composer == null);
}

test "resume picker keeps text typed while its attach is in flight" {
    var app: TransitionApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try open_catalog(&app, "session_picker", "");
    try std.testing.expect(try app.respond(
        \\{"sessions":[{"session_id":"a","title":"A","updated_at_ms":2}]}
    ));
    try app.key('\r');
    try std.testing.expectEqualStrings("a", app.attached.items[0]);
    for ("lost0.05") |byte| try app.key(byte);
    try std.testing.expect(app.draft_dirty);
    try Runtime(TransitionApp).attach_succeeded(&app);
    try std.testing.expectEqualStrings("lost0.05", app.input_runtime.edit_state.input.items);
}

test "resume picker Tab switches scope, refuses a stashed draft, and Ctrl+N starts a session" {
    var app: TransitionApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try app.input_runtime.edit_state.setText(app.alloc, "unsent");
    try open_catalog(&app, "session_picker", "");
    try std.testing.expect(!app.sessions().active);
    try std.testing.expectEqualStrings("unsent", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings(settings_messages.text(.en, .clear_draft_before_switch), app.notices.items[0]);
    // Leftover whitespace (a pasted blank line) is not a draft to protect.
    try app.input_runtime.edit_state.setText(app.alloc, "\n   ");
    try open_catalog(&app, "session_picker", "");
    try std.testing.expect(app.sessions().active);
    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    const Catalogs = @import("daemon_catalogs.zig").Runtime(TransitionApp);
    try Catalogs.close(&app);
    try std.testing.expectEqualStrings("\n   ", app.input_runtime.edit_state.input.items);
    app.input_runtime.edit_state.clearRetainingCapacity();
    try open_catalog(&app, "session_picker", "");
    try app.key('\t');
    try std.testing.expectEqual(session_catalog.Scope.all_workspaces, app.sessions().picker.scope);
    try std.testing.expect(std.mem.find(u8, app.last_method(), "\"workspace_root\":null") != null);
    try app.key(14);
    try std.testing.expect(!app.sessions().active);
    try std.testing.expectEqual(@as(usize, 1), app.new_sessions);
}

test "tree opens at an explicit entry and Enter chooses before selecting the branch" {
    var app: TransitionApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try open_catalog(&app, "tree", "nope");
    try std.testing.expect(!app.sessions().active);
    try std.testing.expectEqualStrings(session_messages.text(.en, .tree_usage), app.notices.items[0]);
    try open_catalog(&app, "tree", "1");
    try std.testing.expect(std.mem.find(u8, app.last_method(), "_reirin/session/tree") != null);
    try std.testing.expect(try app.respond(
        \\{"selected":2,"entries":[{"id":1,"parent_id":0,"kind":"user","text":"base"},{"id":2,"parent_id":1,"kind":"assistant","text":"reply"}],"backups":[]}
    ));
    const nav = &app.sessions().tree.nav;
    try std.testing.expectEqual(@as(u64, 1), nav.selected_entry().?.id);
    try app.key('\r');
    try std.testing.expectEqual(navigation.Phase.choose_restore, nav.phase);
    try app.key('\r');
    try std.testing.expect(std.mem.find(u8, app.last_method(), "\"action\":\"select\",\"entry_id\":1") != null);
    try std.testing.expect(try app.respond("{}"));
    try std.testing.expect(!app.sessions().active);
}

test "typed RESTORE waits for the prepared preview then answers it once" {
    var app: TransitionApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try open_catalog(&app, "tree", "");
    try std.testing.expect(try app.respond(
        \\{"selected":1,"entries":[{"id":1,"parent_id":0,"kind":"user","text":"base","before_checkpoint":"b"}],"backups":[]}
    ));
    try app.key('\r');
    try app.action(.cursor_down);
    try app.key('\r');
    for ("STOPPED") |byte| try app.key(byte);
    try app.key('\r');
    const tree = &app.sessions().tree;
    try std.testing.expectEqual(navigation.Phase.confirm_restore, tree.nav.phase);
    try std.testing.expect(std.mem.find(u8, app.last_method(), "\"action\":\"restore\",\"entry_id\":1") != null);
    const preview = app.next_id;
    for ("RESTORE") |byte| try app.key(byte);
    try app.key('\r');
    try std.testing.expect(tree.confirm_queued);
    var parsed = try parse("{\"interaction_id\":\"confirm-1\"}");
    defer parsed.deinit();
    try std.testing.expect(try Runtime(TransitionApp).apply_response(&app, preview, "", parsed.value));
    try std.testing.expect(std.mem.find(u8, app.last_method(), "\"typed\":\"RESTORE\"") != null);
    try std.testing.expect(std.mem.find(u8, app.last_method(), "confirm-1") != null);
    // The generic prompt never reopens the tree's own confirmation.
    var item = try parse("{\"interaction_id\":\"confirm-1\",\"kind\":\"confirm\",\"typed_confirmation\":\"RESTORE\"}");
    defer item.deinit();
    try std.testing.expect(try Runtime(TransitionApp).adopt_interaction(&app, item.value));
    // The host applies the restore inside the respond handler: its success
    // notice precedes the respond response, and closes the browser alone.
    var restored = try parse("{\"type\":\"notice\",\"code\":\"workspace_restored\",\"text\":\"Workspace restored.\"}");
    defer restored.deinit();
    try Runtime(TransitionApp).session_event(&app, restored.value);
    try std.testing.expect(!app.sessions().active);
    // The late response no longer belongs to any open surface.
    try std.testing.expect(!(try app.respond("{}")));
}
