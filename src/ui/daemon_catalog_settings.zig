//! Daemon-backed `/settings` and `/model` catalogs. The host owns every value,
//! gate, option list, and write (`_reirin/settings/get|set`,
//! `_reirin/models/list`); this surface rebuilds the shared catalog snapshot
//! from those rows so search ranking, gating, previews, and presentation stay
//! byte-identical to the terminal catalog, and only navigation is local.
const std = @import("std");
const input_action = @import("../core/input/input_action.zig");
const settings_catalog = @import("../core/config/settings_catalog.zig");
const project_settings = @import("../core/config/project_settings.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const menu_models = @import("../core/output/menu_models.zig");
const picker_state = @import("../core/input/picker_state.zig");
const question_prompt = @import("../core/agent/question_prompt.zig");
const list_window = @import("../core/shared/list_window.zig");
const io_mod = @import("../core/shared/io.zig");
const configured_provider = @import("../core/config/configured_provider.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const types = @import("../core/shared/types.zig");
const i18n = @import("../core/i18n/i18n.zig");
const app_input_messages = @import("../core/i18n/messages/app_input.zig");
const command_messages = @import("../core/i18n/messages/app_commands.zig");
const render_input = @import("footer/render_input.zig");
const picker_presentation = @import("footer/picker_presentation.zig");
const settings_menu_presentation = @import("footer/settings_menu_presentation.zig");
const model_menu_presentation = @import("footer/model_menu_presentation.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Owned = std.json.Parsed(Value);
const SettingId = settings_catalog.SettingId;
const Snapshot = settings_catalog.Snapshot;
const config_messages = i18n.config;

/// Numeric editor bound; the trigger accepts at most five digits.
const trigger_input_limit: usize = 16;
const max_stage_options = types.ReasoningEffort.max_options + 1;

const Mode = enum { settings, models };

/// Effort and Fast steps after a `/model` catalog row is chosen.
const Stage = struct {
    kind: picker_state.ModelPickerStage,
    model: std.ArrayList(u8) = .empty,
    capabilities: model_capabilities.Capabilities = .{},
    /// Effort chosen in the effort step; reused by the fast step.
    effort_index: usize = 0,
    index: usize = 0,
    window_start: usize = 0,
    /// Composer bytes before the stage's filter text.
    prefix_len: usize = 0,
    /// Filtered option labels painted this frame; borrow `capabilities`.
    visible: [max_stage_options][]const u8 = undefined,
    visible_options: [max_stage_options]usize = undefined,
};

pub const State = struct {
    active: bool = false,
    mode: Mode = .settings,
    menu: settings_catalog.Menu = .{},
    /// Rebuilt from the owned rows; borrows `profile` and `menu.project`.
    snapshot: Snapshot = .{},
    profile: ?Owned = null,
    project: ?Owned = null,
    profile_request: ?u64 = null,
    /// Opened by Ctrl+P: Enter applies the row as-is (no effort/Fast steps)
    /// and the borrowed draft returns when the picker closes.
    shortcut: bool = false,
    /// Model write whose reply announces the switch; survives the close.
    model_request: ?u64 = null,
    project_request: ?u64 = null,
    /// Review model write whose reply posts main's `Review model: <choice>` notice.
    review_model_request: ?u64 = null,
    set_requests: std.ArrayList(u64) = .empty,
    models: menu_models.ModelMenu = .{},
    models_owned: ?Owned = null,
    models_request: ?u64 = null,
    models_refresh_after_ms: ?i64 = null,
    /// Setting an inline settings picker edits; null for the `/model` menu.
    inline_setting: ?SettingId = null,
    /// Settings query kept while an inline model picker borrows the composer.
    settings_query: std.ArrayList(u8) = .empty,
    /// Query last applied to the visible list.
    last_query: std.ArrayList(u8) = .empty,
    stage: ?Stage = null,
    /// Owned model chosen from the inline `/model` list; its effort and Fast
    /// steps open once the catalog supplies its capabilities.
    pending_model: ?[]u8 = null,
    editor: ?enum { compaction_trigger } = null,
    editor_prompt: question_prompt.QuestionPrompt = .{},

    pub fn deinit(self: *State, alloc: Allocator) void {
        if (self.profile) |*owned| owned.deinit();
        if (self.project) |*owned| owned.deinit();
        if (self.models_owned) |*owned| owned.deinit();
        self.models.deinit(alloc);
        self.set_requests.deinit(alloc);
        self.settings_query.deinit(alloc);
        self.last_query.deinit(alloc);
        if (self.stage) |*stage| stage.model.deinit(alloc);
        if (self.pending_model) |model| alloc.free(model);
        self.editor_prompt.deinit(alloc);
        // A model write outlives the surface so its reply still announces.
        const model_request = self.model_request;
        self.* = .{ .model_request = model_request };
    }
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const Catalogs = @import("daemon_catalogs.zig").Runtime(App);
        const Renderer = @import("daemon_render.zig").Runtime(App);

        fn state(app: *App) *State {
            return &app.surfaces.catalogs.settings;
        }

        pub fn open(app: *App, target: []const u8) !bool {
            const is_settings = std.mem.eql(u8, target, "settings");
            if (!is_settings and !std.mem.eql(u8, target, "model_picker")) return false;
            const s = state(app);
            s.deinit(app.alloc);
            s.active = true;
            if (is_settings) {
                s.mode = .settings;
                s.menu.open();
                s.profile_request = try request_settings(app, "profile");
                s.project_request = try request_settings(app, "project");
            } else {
                s.mode = .models;
                try open_models(app, null);
            }
            return true;
        }

        /// Ctrl+P: the `/model` catalog over a stashed draft. Central restores
        /// the draft on close; a second Ctrl+P closes it (see `route_input`).
        pub fn open_shortcut(app: *App) !bool {
            if (!try Catalogs.open(app, "model_picker")) return false;
            state(app).shortcut = true;
            return true;
        }

        /// Main's `beginModelPickerOptions` for a row chosen from the inline
        /// `/model` list: the effort and Fast steps, or a direct commit.
        pub fn open_model_options(app: *App, model: []const u8) !void {
            const owned = try app.alloc.dupe(u8, model);
            errdefer app.alloc.free(owned);
            if (!try Catalogs.open(app, "model_picker")) return error.ModelPickerUnavailable;
            state(app).pending_model = owned;
        }

        pub fn apply_response(app: *App, id: u64, method: []const u8, result: Value) !bool {
            _ = method;
            const s = state(app);
            if (s.model_request == id) {
                s.model_request = null;
                try announce_model(app, result);
                return true;
            }
            if (!s.active) return false;
            if (s.profile_request == id) {
                s.profile_request = null;
                try adopt(app, result);
            } else if (s.project_request == id) {
                s.project_request = null;
                try adopt(app, result);
            } else if (take_request(&s.set_requests, id)) {
                try adopt(app, result);
                if (s.review_model_request == id) {
                    s.review_model_request = null;
                    try announce_review_model(app);
                }
            } else if (s.models_request == id) {
                s.models_request = null;
                try install_models(app, result);
                if (s.pending_model) |model| {
                    s.pending_model = null;
                    defer app.alloc.free(model);
                    // A model the catalog doesn't list has no steps to offer.
                    if (select_model(s, model)) try submit_model_menu(app) else try commit_model(app, model, null, null);
                    // Submitting may have committed and closed the catalog.
                    if (!s.active) return true;
                }
            } else return false;
            Catalogs.changed(app);
            return true;
        }

        pub fn apply_request_failed(app: *App, id: u64, message: ?[]const u8) !bool {
            const s = state(app);
            if (s.model_request == id) {
                s.model_request = null;
                try Renderer.domain_notice(app, "model", .@"error", message orelse app_input_messages.text(app.locale, .request_failed));
                return true;
            }
            if (!s.active) return false;
            if (s.models_request == id) {
                s.models_request = null;
                s.models_refresh_after_ms = null;
                s.models.loading = false;
                if (s.models.items.items.len == 0) s.models.load_state = .failed;
            } else if (s.profile_request == id or s.project_request == id or take_request(&s.set_requests, id)) {
                if (s.profile_request == id) s.profile_request = null;
                if (s.project_request == id) s.project_request = null;
                try Renderer.domain_notice(app, "settings", .@"error", message orelse app_input_messages.text(app.locale, .request_failed));
            } else return false;
            Catalogs.changed(app);
            return true;
        }

        pub fn route_input(app: *App, event: input_action.TerminalInputEvent) !bool {
            const s = state(app);
            if (!s.active) return false;
            if (event == .paste_byte) return true;
            if (s.editor) |editor| {
                switch (editor) {
                    .compaction_trigger => try route_trigger(app, event),
                }
                Catalogs.changed(app);
                return true;
            }
            const byte = raw_byte(event);
            if (byte == 3 or is_escape(event) or (s.mode == .models and is_action(event, .open_model_catalog))) {
                try Catalogs.close(app);
                return true;
            }
            if (s.stage != null) {
                try route_stage(app, event);
            } else switch (s.mode) {
                .models => try route_models(app, event),
                .settings => try route_settings(app, event),
            }
            // Submitting a selection may have closed every catalog.
            if (!s.active) return true;
            try sync_query(app);
            Catalogs.changed(app);
            return true;
        }

        pub fn fill_footer(app: *App, ctx: *render_input.RenderContext) void {
            const s = state(app);
            if (!s.active) return;
            if (s.editor != null) ctx.question = s.editor_prompt.projection();
            if (s.stage) |*stage| {
                const filter = stage_filter(app, stage);
                const count = stage_options(stage, filter);
                ctx.model_query_active = true;
                ctx.model_picker_stage = stage.kind;
                ctx.model_completions = stage.visible[0..count];
                ctx.model_completion_index = if (count == 0) 0 else stage.index % count;
                ctx.model_completion_window_start = stage.window_start;
                ctx.model_completion_anchor = stage.prefix_len;
                return;
            }
            switch (s.mode) {
                .models => ctx.model_menu = render_input.modelMenuProjection(&s.models, app.locale),
                .settings => {
                    if (s.profile == null) return;
                    ctx.settings_menu = render_input.settingsMenuProjection(&s.menu, s.snapshot, settings_query(app));
                    if (s.models.active) ctx.settings_menu.models = render_input.modelMenuProjection(&s.models, app.locale);
                },
            }
        }

        // -- requests ------------------------------------------------------

        fn request_settings(app: *App, scope: []const u8) !u64 {
            return app.send("_reirin/settings/get", .{
                .session_id = app.session_id(),
                .scope = scope,
                .workspace_root = app.workspace_root,
            });
        }

        /// Null selects the setting's default (review/correction model,
        /// compaction trigger) or unsets a project default.
        fn send_set(app: *App, id: SettingId, value: ?[]const u8) !u64 {
            return app.send("_reirin/settings/set", .{
                .session_id = app.session_id(),
                .scope = if (is_project(id)) "project" else "profile",
                .workspace_root = app.workspace_root,
                .id = @tagName(id),
                .value = value,
            });
        }

        fn send_change(app: *App, id: SettingId, value: ?[]const u8) !void {
            const s = state(app);
            try s.set_requests.ensureUnusedCapacity(app.alloc, 1);
            const request = try send_set(app, id, value);
            s.set_requests.appendAssumeCapacity(request);
            if (id == .review_model) s.review_model_request = request;
        }

        /// Main's `Review model: <id>` or `Review model: Default` after a picker choice.
        fn announce_review_model(app: *App) !void {
            const s = state(app);
            try Renderer.domain_notice(app, "Review model", .neutral, s.snapshot.review_model orelse menu_models.defaultRowLabel(app.locale));
        }

        fn adopt(app: *App, result: Value) !void {
            const s = state(app);
            var owned = try own(app.alloc, result);
            errdefer owned.deinit();
            const project_scope = std.mem.eql(u8, string(field(owned.value, "scope")) orelse "", "project");
            const slot = if (project_scope) &s.project else &s.profile;
            const animations = s.snapshot.animations;
            // The current snapshot borrows these rows until rebuild restores focus.
            var previous = slot.*;
            defer if (previous) |*rows| rows.deinit();
            slot.* = owned;
            rebuild(app);
            // Text motion presentation changed: repaint already-committed rows.
            if (s.profile != null and animations != s.snapshot.animations) {
                app.shell.render_requests.request(.transcript);
            }
        }

        pub fn profile_changed(app: *App) !void {
            const s = state(app);
            if (!s.active or s.mode != .settings) return;
            // A resolved locale is not the selected Language (e.g. auto),
            // and a profile write can change values without changing locale.
            s.profile_request = try request_settings(app, "profile");
        }

        pub fn locale_changed(app: *App) void {
            if (!state(app).active) return;
            rebuild(app);
            Catalogs.changed(app);
        }

        fn rebuild(app: *App) void {
            const s = state(app);
            const query = settings_query(app);
            const focused = if (s.mode == .settings and s.profile != null) s.menu.selectedItem(&s.snapshot, query) else null;
            const no_rows: []const Value = &.{};
            const profile_rows = if (s.profile) |owned| array(field(owned.value, "rows")) orelse no_rows else no_rows;
            s.snapshot = snapshotFromRows(app.locale, profile_rows);
            if (s.project) |owned| {
                buildProjectView(&s.menu.project, app.locale, array(field(owned.value, "rows")) orelse no_rows);
                s.menu.project_loaded = true;
                s.snapshot.project = &s.menu.project;
            }
            if (focused) |item| s.menu.keepFocus(&s.snapshot, query, item.id);
        }

        // -- settings menu -------------------------------------------------

        fn route_settings(app: *App, event: input_action.TerminalInputEvent) !void {
            const s = state(app);
            if (raw_byte(event)) |byte| switch (byte) {
                '\r', '\n' => return submit_settings(app),
                '\t' => return cycle_category(app, 1),
                else => {},
            };
            if (action_of(event)) |action| switch (action) {
                .toggle_permission_mode => return cycle_category(app, -1),
                .cursor_up, .history_up => return move_settings(app, -1),
                .cursor_down, .history_down => return move_settings(app, 1),
                .mouse_wheel => |scroll| return move_settings(app, if (scroll.direction == .up) -1 else 1),
                .cursor_left => return change_selection(app, -1),
                .cursor_right => return change_selection(app, 1),
                else => {},
            };
            if (s.profile == null and !s.models.active) return;
            _ = try Catalogs.edit_query(app, event);
        }

        fn cycle_category(app: *App, delta: i32) !void {
            const s = state(app);
            if (!s.menu.cycleCategory(delta)) return;
            if (s.models.active) try close_inline_models(app);
        }

        fn row_budget(app: *App, max_rows: u16) u16 {
            return picker_presentation.inlinePickerRowBudgetCapped(app.shell.layout.rows, 0, 0, max_rows);
        }

        fn move_settings(app: *App, delta: i32) !void {
            const s = state(app);
            var projection = render_input.settingsMenuProjection(&s.menu, s.snapshot, settings_query(app));
            const budget = row_budget(app, settings_menu_presentation.max_inline_rows);
            if (s.models.active) {
                projection.models = render_input.modelMenuProjection(&s.models, app.locale);
                _ = s.models.moveVisibleItems(delta, @max(settings_menu_presentation.visibleModelItemsForBudget(projection, app.shell.layout.cols, budget), 1));
                return;
            }
            const visible = settings_menu_presentation.visibleNavigationItemsForBudget(projection, app.shell.layout.cols, budget);
            _ = s.menu.move(&s.snapshot, settings_query(app), delta, visible);
        }

        /// Left/Right: cycle an immediate row, preview a described row, open
        /// a model row's picker, or apply the inline picker's highlight.
        fn change_selection(app: *App, delta: i32) !void {
            const s = state(app);
            if (s.models.active) {
                if (delta < 0) try apply_inline_model(app);
                return;
            }
            const query = settings_query(app);
            const item = s.menu.selectedItem(&s.snapshot, query) orelse return;
            if (item.unavailable != null) {
                // A blocked row that is still on can be switched off.
                if (s.menu.changeSelectedOption(&s.snapshot, query, delta)) |change| return send_change(app, change.setting, change.value);
                return report_unavailable(app, item.id);
            }
            if (is_model_row(item.id)) {
                if (delta > 0) try open_inline(app, item.id);
                return;
            }
            if (s.menu.previewSelectedOption(&s.snapshot, query, delta)) return;
            const change = s.menu.changeSelectedOption(&s.snapshot, query, delta) orelse return;
            try send_change(app, change.setting, change.value);
        }

        fn submit_settings(app: *App) !void {
            const s = state(app);
            if (s.models.active) return apply_inline_model(app);
            const query = settings_query(app);
            if (s.menu.takePreviewChange(&s.snapshot, query)) |change| return send_change(app, change.setting, change.value);
            const selected = s.menu.selectedItem(&s.snapshot, query) orelse return;
            if (selected.unavailable != null) return report_unavailable(app, selected.id);
            if (is_model_row(selected.id)) return open_inline(app, selected.id);
            if (selected.id == .compaction_trigger_k) try start_trigger(app);
        }

        /// Greyed rows consume Left/Right/Enter; the notice explains why.
        fn report_unavailable(app: *App, id: SettingId) !void {
            const s = state(app);
            const reason = settings_catalog.blockedReason(s.snapshot, id) orelse
                settings_catalog.unavailableReason(s.snapshot, id) orelse return;
            try Renderer.domain_notice(app, "settings", .warning, reason);
        }

        fn open_inline(app: *App, id: SettingId) !void {
            const s = state(app);
            s.settings_query.clearRetainingCapacity();
            try s.settings_query.appendSlice(app.alloc, app.input_runtime.edit_state.input.items);
            Catalogs.clear_query(app);
            try open_models(app, id);
        }

        fn close_inline_models(app: *App) !void {
            const s = state(app);
            s.models.active = false;
            s.models.loading = false;
            s.models.default_row = null;
            s.models_request = null;
            s.models_refresh_after_ms = null;
            s.inline_setting = null;
            try Catalogs.replace_query(app, s.settings_query.items);
            s.settings_query.clearRetainingCapacity();
            // A restored query keeps the settings selection where it was.
            try remember_query(app);
        }

        /// Saves a provider-qualified override, or Default, without touching
        /// the conversation model; the Model row switches that model.
        fn apply_inline_model(app: *App) !void {
            const s = state(app);
            const setting = s.inline_setting orelse .model;
            if (s.models.default_row != null and s.models.defaultRowSelected()) {
                try close_inline_models(app);
                return send_change(app, setting, null);
            }
            // Overrides always name their provider; the Model row names one only off the active provider.
            const route = (if (setting == .model) try s.models.selectedModelAlloc(app.alloc) else try s.models.selectedRouteAlloc(app.alloc, current_provider(app) orelse "")) orelse return;
            defer app.alloc.free(route);
            try close_inline_models(app);
            try send_change(app, setting, route);
        }

        // -- compaction trigger editor -------------------------------------

        fn start_trigger(app: *App) !void {
            const s = state(app);
            // Never compete with a host question for the prompt surface.
            if (app.surfaces.interaction != null) return;
            var text: std.Io.Writer.Allocating = .init(app.alloc);
            defer text.deinit();
            try config_messages.format(&text.writer, app.locale, .compaction_trigger_k_prompt, .{s.snapshot.displayValue(.compaction_trigger_k)});
            try s.editor_prompt.syncChoicesFrom(app.alloc, &.{.{ .question = text.written(), .options = &.{}, .submission = .input }});
            s.editor = .compaction_trigger;
        }

        fn close_editor(app: *App) void {
            const s = state(app);
            s.editor = null;
            s.editor_prompt.discard(app.alloc, "settings_editor_closed");
        }

        fn route_trigger(app: *App, event: input_action.TerminalInputEvent) !void {
            const s = state(app);
            const prompt = &s.editor_prompt;
            if (raw_byte(event)) |byte| switch (byte) {
                3 => return close_editor(app),
                '\r', '\n' => return submit_trigger(app),
                127, 8 => {
                    _ = try prompt.apply(app.alloc, .backspace);
                    return;
                },
                32...126 => {
                    _ = try prompt.insertFreeformSlice(app.alloc, &.{byte}, trigger_input_limit);
                    return;
                },
                else => return,
            };
            const action = action_of(event) orelse return;
            const edit: question_prompt.FreeformAction = switch (action) {
                .escape => return close_editor(app),
                .cursor_left => .cursor_left,
                .cursor_right => .cursor_right,
                .home => .cursor_home,
                .end => .cursor_end,
                .delete_next => .delete_next,
                .delete_word_left => .delete_word_left,
                .composer_shortcut => |shortcut| switch (shortcut) {
                    .delete_backward => {
                        _ = try prompt.apply(app.alloc, .backspace);
                        return;
                    },
                    else => return,
                },
                else => return,
            };
            _ = try prompt.apply(app.alloc, .{ .edit_freeform = edit });
        }

        /// Invalid input keeps the draft for correction; empty restores the
        /// default trigger.
        fn submit_trigger(app: *App) !void {
            const s = state(app);
            const entries = s.editor_prompt.entries.items;
            const typed = if (entries.len > 0) entries[0].freeform_buffer.items else "";
            const value = settings_catalog.parseCompactionTriggerK(typed) catch {
                return Renderer.domain_notice(app, "settings", .@"error", config_messages.text(app.locale, .compaction_trigger_k_invalid));
            };
            var buf: [10]u8 = undefined;
            const canonical: ?[]const u8 = if (value) |k| std.fmt.bufPrint(&buf, "{d}", .{k}) catch unreachable else null;
            close_editor(app);
            try send_change(app, .compaction_trigger_k, canonical);
        }

        // -- model catalog -------------------------------------------------

        fn open_models(app: *App, setting: ?SettingId) !void {
            const s = state(app);
            s.models.clearSnapshot(app.alloc);
            if (s.models_owned) |*owned| owned.deinit();
            s.models_owned = null;
            s.models_refresh_after_ms = null;
            s.models.active = true;
            s.models.load_state = .loading;
            s.models.loading = true;
            s.models.catalog_state = .{};
            s.models.locale = app.locale;
            s.models.default_row = if (setting) |id| switch (id) {
                .review_model => .review_model,
                else => null,
            } else null;
            s.models.setQuery("");
            s.inline_setting = setting;
            try remember_query(app);
            s.models_request = try app.send("_reirin/models/list", .{ .session_id = app.session_id() });
        }

        pub fn tick(app: *App, now_ms: i64) !void {
            const s = state(app);
            if (!s.active or !s.models.active or s.stage != null or s.models_request != null) return;
            const deadline = s.models_refresh_after_ms orelse return;
            if (now_ms < deadline) return;
            s.models_refresh_after_ms = null;
            if (app.connection_state != .connected or app.session_id() == null) return;
            s.models_request = try app.send("_reirin/models/list", .{ .session_id = app.session_id() });
        }

        pub fn next_wake_ms(app: *const App) ?i64 {
            const s = &app.surfaces.catalogs.settings;
            if (!s.active or !s.models.active or s.stage != null or s.models_request != null) return null;
            if (app.connection_state != .connected) return null;
            return s.models_refresh_after_ms;
        }

        fn install_models(app: *App, result: Value) !void {
            const s = state(app);
            const is_refresh = s.models.items.items.len > 0 or s.models.load_state == .ready;
            const previous_selected = s.models.selected_index;
            const previous_window = s.models.window_start;
            var previous_tab_buf: [configured_provider.max_id_bytes]u8 = undefined;
            const previous_tab: ?[]const u8 = if (is_refresh) blk: {
                const label = s.models.providerFilter() orelse break :blk null;
                if (label.len > previous_tab_buf.len) break :blk null;
                @memcpy(previous_tab_buf[0..label.len], label);
                break :blk previous_tab_buf[0..label.len];
            } else null;

            s.models.clearSnapshot(app.alloc);
            if (s.models_owned) |*owned| owned.deinit();
            s.models_owned = null;
            s.models_owned = try own(app.alloc, result);
            const value = s.models_owned.?.value;
            const current = current_provider(app);
            errdefer s.models.clearSnapshot(app.alloc);
            if (array(field(value, "models"))) |entries| {
                try s.models.items.ensureTotalCapacity(app.alloc, entries.len);
                for (entries) |entry| {
                    const id = string(field(entry, "id")) orelse continue;
                    const source = string(field(entry, "source")) orelse "";
                    const active = source.len == 0 or current == null or std.mem.eql(u8, source, current.?);
                    // Peer ids arrive qualified; rows hold the bare id beside their provider, as in main.
                    const bare = if (!active and std.mem.startsWith(u8, id, source) and id.len > source.len and id[source.len] == '/') id[source.len + 1 ..] else id;
                    const owned_id = try app.alloc.dupe(u8, bare);
                    s.models.items.appendAssumeCapacity(.{
                        .id = owned_id,
                        .provider = source,
                        .active = active,
                        .capabilities = entryCapabilities(entry),
                    });
                    try add_tab(app, source);
                }
            } else if (array(field(value, "ids"))) |ids| {
                try s.models.items.ensureTotalCapacity(app.alloc, ids.len);
                for (ids) |id_value| {
                    const id = string(id_value) orelse continue;
                    s.models.items.appendAssumeCapacity(.{ .id = try app.alloc.dupe(u8, id), .provider = current orelse "", .capabilities = .{} });
                }
            }
            s.models.catalog_state.private_models_hidden = boolean(field(value, "private_models_hidden"));
            // Main's status row: "Models from profile settings." and its siblings.
            if (string(field(value, "access_level"))) |level| s.models.catalog_state.access_level = std.meta.stringToEnum(@typeInfo(@FieldType(menu_models.ModelMenuCatalogState, "access_level")).optional.child, level);
            if (string(field(value, "credential_source"))) |source| s.models.catalog_state.source = std.meta.stringToEnum(types.CredentialSource, source);
            const loading = boolean(field(value, "loading"));
            s.models.loading = loading;
            s.models.load_state = if (loading and s.models.items.items.len == 0) .loading else .ready;
            s.models_refresh_after_ms = if (loading) io_mod.milliTimestamp() + 250 else null;
            s.models.setQuery(app.input_runtime.edit_state.input.items);
            if (is_refresh) {
                if (previous_tab) |label| for (s.models.tabs.items, 1..) |tab, index| {
                    if (std.mem.eql(u8, tab.label, label)) {
                        s.models.provider_index = index;
                        break;
                    }
                };
                if (previous_tab == null or s.models.provider_index != 0) {
                    const count = s.models.filteredItemCount();
                    s.models.selected_index = if (count == 0) 0 else @min(previous_selected, count - 1);
                    s.models.window_start = @min(previous_window, s.models.selected_index);
                }
            }
        }

        fn add_tab(app: *App, source: []const u8) !void {
            if (source.len == 0) return;
            const s = state(app);
            for (s.models.tabs.items) |tab| if (std.mem.eql(u8, tab.label, source)) return;
            try s.models.tabs.append(app.alloc, .{ .label = source });
        }

        fn current_provider(app: *App) ?[]const u8 {
            const snapshot = app.snapshot() orelse return null;
            return string(field(field(snapshot, "config") orelse return null, "provider"));
        }

        fn route_models(app: *App, event: input_action.TerminalInputEvent) !void {
            const s = state(app);
            if (raw_byte(event)) |byte| switch (byte) {
                '\r', '\n' => return submit_model_menu(app),
                '\t' => {
                    _ = s.models.moveProvider(1);
                    return;
                },
                else => {},
            };
            if (action_of(event)) |action| switch (action) {
                .toggle_permission_mode => {
                    _ = s.models.moveProvider(-1);
                    return;
                },
                .cursor_up, .history_up => return move_models(app, -1),
                .cursor_down, .history_down => return move_models(app, 1),
                .mouse_wheel => |scroll| return move_models(app, if (scroll.direction == .up) -1 else 1),
                else => {},
            };
            _ = try Catalogs.edit_query(app, event);
        }

        fn move_models(app: *App, delta: i32) void {
            const s = state(app);
            const projection = render_input.modelMenuProjection(&s.models, app.locale);
            _ = s.models.moveVisibleItems(delta, model_menu_presentation.visibleNavigationItemsForBudget(projection, row_budget(app, model_menu_presentation.max_inline_rows)));
        }

        /// Selects the unfiltered row whose bare or provider-qualified id is `model`.
        fn select_model(s: *State, model: []const u8) bool {
            s.models.setQuery("");
            for (0..s.models.filteredItemCount()) |index| {
                const item = s.models.itemAt(index) orelse continue;
                const qualified = !item.active and model.len == item.provider.len + 1 + item.id.len and
                    std.mem.startsWith(u8, model, item.provider) and model[item.provider.len] == '/' and
                    std.mem.endsWith(u8, model, item.id);
                if (!std.mem.eql(u8, item.id, model) and !qualified) continue;
                s.models.selected_index = index;
                return true;
            }
            return false;
        }

        /// A row from another provider switches to it with the chosen model;
        /// active rows continue to their effort and Fast steps.
        fn submit_model_menu(app: *App) !void {
            const s = state(app);
            const item = s.models.selectedItem() orelse return;
            const capabilities = item.capabilities;
            if (s.shortcut or !item.active or (capabilities.reasoning_efforts.len == 0 and !capabilities.supports_fast_mode)) {
                const model = (try s.models.selectedModelAlloc(app.alloc)).?;
                defer app.alloc.free(model);
                return commit_model(app, model, keep_effort(app, capabilities), null);
            }
            try begin_stage(app, item.id, capabilities, if (capabilities.reasoning_efforts.len > 0) .effort else .fast, 0);
        }

        fn begin_stage(app: *App, model: []const u8, capabilities: model_capabilities.Capabilities, kind: picker_state.ModelPickerStage, effort_index: usize) !void {
            const s = state(app);
            var stage: Stage = .{ .kind = kind, .capabilities = capabilities, .effort_index = effort_index };
            errdefer stage.model.deinit(app.alloc);
            try stage.model.appendSlice(app.alloc, model);
            // Preselect the product default effort, and Fast when supported.
            stage.index = if (kind == .effort) effort_index else @intFromBool(capabilities.supports_fast_mode);
            const text = if (kind == .effort)
                try std.fmt.allocPrint(app.alloc, "/model {s} ", .{model})
            else
                try std.fmt.allocPrint(app.alloc, "/model {s} {s} ", .{ model, model_capabilities.reasoningEffortLabelAtIndex(&capabilities, effort_index) });
            defer app.alloc.free(text);
            stage.prefix_len = text.len;
            if (s.stage) |*previous| previous.model.deinit(app.alloc);
            s.stage = stage;
            s.models.active = false;
            try Catalogs.replace_query(app, text);
            try remember_query(app);
        }

        fn route_stage(app: *App, event: input_action.TerminalInputEvent) !void {
            const s = state(app);
            const stage = &s.stage.?;
            const filter = stage_filter(app, stage);
            const count = stage_options(stage, filter);
            if (raw_byte(event)) |byte| switch (byte) {
                '\r', '\n' => return submit_stage(app, count),
                127, 8 => if (filter.len == 0) return step_back(app),
                else => {},
            };
            if (action_of(event)) |action| switch (action) {
                .cursor_up, .history_up => return list_window.advanceSelection(&stage.index, &stage.window_start, count, -1),
                .cursor_down, .history_down => return list_window.advanceSelection(&stage.index, &stage.window_start, count, 1),
                .composer_shortcut => |shortcut| if (shortcut == .delete_backward and filter.len == 0) return step_back(app),
                else => {},
            };
            // The stage prefix is not editable; the filter after it is.
            const edit = &app.input_runtime.edit_state;
            if (edit.cursor < stage.prefix_len) _ = edit.setCursor(edit.input.items.len);
            _ = try Catalogs.edit_query(app, event);
            if (edit.input.items.len < stage.prefix_len) {
                // A word or line delete reached into the prefix: rebuild the step.
                const model = try app.alloc.dupe(u8, stage.model.items);
                defer app.alloc.free(model);
                try begin_stage(app, model, stage.capabilities, stage.kind, stage.effort_index);
            }
        }

        fn submit_stage(app: *App, count: usize) !void {
            const s = state(app);
            const stage = &s.stage.?;
            if (count == 0) return;
            const option = stage.visible_options[stage.index % count];
            switch (stage.kind) {
                .effort => {
                    const model = try app.alloc.dupe(u8, stage.model.items);
                    defer app.alloc.free(model);
                    if (stage.capabilities.supports_fast_mode) return begin_stage(app, model, stage.capabilities, .fast, option);
                    // commit_model copies the borrowed label before closing.
                    return commit_model(app, model, model_capabilities.reasoningEffortLabelAtIndex(&stage.capabilities, option), null);
                },
                .fast => {
                    const model = try app.alloc.dupe(u8, stage.model.items);
                    defer app.alloc.free(model);
                    const effort: ?[]const u8 = if (stage.capabilities.reasoning_efforts.len > 0)
                        model_capabilities.reasoningEffortLabelAtIndex(&stage.capabilities, stage.effort_index)
                    else
                        null;
                    return commit_model(app, model, effort, option == 1);
                },
                .model => unreachable,
            }
        }

        /// Fast steps back to effort; effort steps back to the catalog.
        fn step_back(app: *App) !void {
            const s = state(app);
            const stage = &s.stage.?;
            if (stage.kind == .fast and stage.capabilities.reasoning_efforts.len > 0) {
                const model = try app.alloc.dupe(u8, stage.model.items);
                defer app.alloc.free(model);
                return begin_stage(app, model, stage.capabilities, .effort, stage.effort_index);
            }
            const model = try app.alloc.dupe(u8, stage.model.items);
            defer app.alloc.free(model);
            stage.model.deinit(app.alloc);
            s.stage = null;
            s.models.active = true;
            try Catalogs.replace_query(app, model);
            try remember_query(app);
            s.models.setQuery(model);
        }

        /// Writes the selection through the host and closes the catalog. The
        /// host applies model, then effort, then Fast in request order.
        fn commit_model(app: *App, model: []const u8, effort: ?[]const u8, fast: ?bool) !void {
            const model_copy = try app.alloc.dupe(u8, model);
            defer app.alloc.free(model_copy);
            var effort_buf: [types.ReasoningEffort.max_name_bytes]u8 = undefined;
            const effort_copy: ?[]const u8 = if (effort) |label| blk: {
                const len = @min(label.len, effort_buf.len);
                @memcpy(effort_buf[0..len], label[0..len]);
                break :blk effort_buf[0..len];
            } else null;
            try Catalogs.close(app);
            const request = try send_set(app, .model, model_copy);
            state(app).model_request = request;
            if (effort_copy) |label| _ = try send_set(app, .effort, label);
            if (fast) |enabled| _ = try send_set(app, .fast_mode, if (enabled) "on" else "off");
        }

        /// Main's `selectModelKeepingEffort`: the current effort stays when
        /// the new model offers it, otherwise its default; models without
        /// efforts leave the saved effort alone.
        fn keep_effort(app: *App, capabilities: model_capabilities.Capabilities) ?[]const u8 {
            if (capabilities.reasoning_efforts.len == 0) return null;
            const config = field(app.snapshot() orelse return "default", "config") orelse return "default";
            const current = types.ReasoningEffort.parse(string(field(config, "effort")) orelse return null) orelse return "default";
            if (model_capabilities.reasoningEffortSupported(capabilities, current)) return null;
            return "default";
        }

        /// `Switched to <model>`, or `Next turn will use <model>` mid-turn,
        /// from the model the host actually saved.
        fn announce_model(app: *App, result: Value) !void {
            const rows = array(field(result, "rows")) orelse return;
            const model = for (rows) |row| {
                if (std.mem.eql(u8, string(field(row, "id")) orelse "", "model")) break string(field(row, "value")) orelse return;
            } else return;
            const prefix = if (app.running()) command_messages.text(app.locale, .model_next) else command_messages.text(app.locale, .model_switched);
            const line = try std.fmt.allocPrint(app.alloc, "{s}{s}", .{ prefix, model });
            defer app.alloc.free(line);
            try Renderer.domain_notice(app, "", .neutral, line);
        }

        fn stage_filter(app: *App, stage: *const Stage) []const u8 {
            const text = app.input_runtime.edit_state.input.items;
            if (text.len < stage.prefix_len) return "";
            return std.mem.trim(u8, text[stage.prefix_len..], " \t");
        }

        // -- query ---------------------------------------------------------

        fn settings_query(app: *App) []const u8 {
            const s = state(app);
            if (s.mode == .settings and s.models.active) return s.settings_query.items;
            return app.input_runtime.edit_state.input.items;
        }

        fn remember_query(app: *App) !void {
            const s = state(app);
            s.last_query.clearRetainingCapacity();
            try s.last_query.appendSlice(app.alloc, app.input_runtime.edit_state.input.items);
        }

        /// Applies an edited composer query to the list that borrows it.
        fn sync_query(app: *App) !void {
            const s = state(app);
            const text = app.input_runtime.edit_state.input.items;
            if (std.mem.eql(u8, text, s.last_query.items)) return;
            try remember_query(app);
            if (s.stage) |*stage| {
                stage.index = 0;
                stage.window_start = 0;
            } else if (s.models.active) {
                s.models.setQuery(text);
            } else {
                s.menu.resetForQuery(&s.snapshot, text);
            }
        }
    };
}

// ---------------------------------------------------------------------------
// Wire projection

/// Rebuilds the shared catalog snapshot from host `SettingRow`s. Strings
/// borrow `rows`; the rows' values, options, and gates are authoritative.
fn snapshotFromRows(locale: i18n.Locale, rows: []const Value) Snapshot {
    var snapshot: Snapshot = .{ .locale = locale };
    var fast_row: ?Value = null;
    for (rows) |row| {
        const id = std.meta.stringToEnum(SettingId, string(field(row, "id")) orelse continue) orelse continue;
        const value = string(field(row, "value")) orelse continue;
        switch (id) {
            inline else => |tag| {
                const name = @tagName(tag);
                if (comptime @hasField(Snapshot, name)) {
                    const T = @FieldType(Snapshot, name);
                    if (comptime T == bool) {
                        @field(snapshot, name) = std.mem.eql(u8, value, "on");
                    } else if (comptime T == []const u8) {
                        @field(snapshot, name) = value;
                    } else if (comptime T == ?[]const u8) {
                        @field(snapshot, name) = if (std.mem.eql(u8, value, "default")) null else value;
                    } else if (comptime @typeInfo(T) == .@"enum") {
                        if (std.meta.stringToEnum(T, value)) |parsed| @field(snapshot, name) = parsed;
                    }
                }
            },
        }
        switch (id) {
            .daemon_autostart => snapshot.daemon_autostart_read_failed = std.mem.eql(u8, value, "unavailable"),
            .review_model => snapshot.review_model_display = string(field(row, "display_value")),
            .effort => snapshot.reasoning_efforts = rowEfforts(row),
            .fast_mode => fast_row = row,
            else => {},
        }
    }
    if (fast_row) |row| {
        // Options appear for a supported model, or to switch off an
        // unsupported saved preference, whose description says so.
        const has_options = if (array(field(row, "options"))) |options| options.len > 0 else false;
        const unsupported = std.mem.eql(u8, string(field(row, "description")) orelse "", config_messages.text(locale, .fast_mode_unsupported_enabled_description));
        snapshot.supports_fast_mode = has_options and !(snapshot.fast_mode and unsupported);
    }
    return snapshot;
}

/// Effort option values after the leading `default`.
fn rowEfforts(row: Value) model_capabilities.ReasoningEffortOptions {
    var out: model_capabilities.ReasoningEffortOptions = .{};
    const options = array(field(row, "options")) orelse return out;
    for (options, 0..) |option, index| {
        if (index == 0 or out.len == out.values.len) continue;
        const effort = types.ReasoningEffort.parse(string(field(option, "value")) orelse continue) orelse continue;
        out.values[out.len] = effort;
        out.len += 1;
    }
    return out;
}

fn projectKey(id: SettingId) ?settings_catalog.ProjectKey {
    return switch (id) {
        .max_agent_steps => .max_agent_steps,
        .max_tool_result_bytes => .max_tool_result_bytes,
        .project_context => .context,
        else => null,
    };
}

fn is_project(id: SettingId) bool {
    return projectKey(id) != null;
}

fn is_model_row(id: SettingId) bool {
    return id == .model or id == .review_model;
}

/// Committed values from the project rows; the host's localized effective
/// value and source line replaces the locally derived one.
fn buildProjectView(view: *settings_catalog.ProjectView, locale: i18n.Locale, rows: []const Value) void {
    var raw: project_settings.Values = .{};
    for (rows) |row| {
        const key = projectKey(std.meta.stringToEnum(SettingId, string(field(row, "id")) orelse continue) orelse continue) orelse continue;
        const value = string(field(row, "value")) orelse continue;
        if (std.mem.eql(u8, value, "unset")) continue;
        switch (key) {
            .context => raw.context = std.mem.eql(u8, value, "on"),
            .max_agent_steps => raw.max_agent_steps = std.fmt.parseUnsigned(usize, value, 10) catch null,
            .max_tool_result_bytes => raw.max_tool_result_bytes = std.fmt.parseUnsigned(usize, value, 10) catch null,
        }
    }
    view.init(locale, raw, .{}, .{});
    for (rows) |row| {
        const key = projectKey(std.meta.stringToEnum(SettingId, string(field(row, "id")) orelse continue) orelse continue) orelse continue;
        const effective = string(field(row, "effective")) orelse continue;
        const entry = &view.rows[@intFromEnum(key)];
        const len = @min(effective.len, entry.effective.len);
        @memcpy(entry.effective[0..len], effective[0..len]);
        entry.effective_len = len;
    }
}

fn entryCapabilities(entry: Value) model_capabilities.Capabilities {
    var capabilities: model_capabilities.Capabilities = .{};
    if (array(field(entry, "reasoning_efforts"))) |efforts| {
        for (efforts) |effort_value| {
            if (capabilities.reasoning_efforts.len == capabilities.reasoning_efforts.values.len) break;
            const effort = types.ReasoningEffort.parse(string(effort_value) orelse continue) orelse continue;
            if (effort.isDefault()) continue;
            capabilities.reasoning_efforts.values[capabilities.reasoning_efforts.len] = effort;
            capabilities.reasoning_efforts.len += 1;
        }
    }
    capabilities.supports_reasoning = capabilities.reasoning_efforts.len > 0;
    // Unknown Fast capability stays unsupported here: the step is offered
    // only when the host reports it supported.
    capabilities.supports_fast_mode = boolean(field(entry, "fast_supported"));
    capabilities.context_window = tokenLimit(field(entry, "context_window"));
    capabilities.max_output_tokens = tokenLimit(field(entry, "max_output_tokens"));
    return capabilities;
}

fn tokenLimit(value: ?Value) ?u32 {
    const present = value orelse return null;
    return switch (present) {
        .integer => |number| std.math.cast(u32, number),
        else => null,
    };
}

/// Fills `stage.visible` with the options matching `filter`.
fn stage_options(stage: *Stage, filter: []const u8) usize {
    const total: usize = switch (stage.kind) {
        .effort => model_capabilities.reasoningEffortOptionCount(stage.capabilities),
        .fast => picker_state.model_picker_fast_options.len,
        .model => 0,
    };
    var count: usize = 0;
    for (0..@min(total, max_stage_options)) |option| {
        const label = switch (stage.kind) {
            .effort => model_capabilities.reasoningEffortLabelAtIndex(&stage.capabilities, option),
            .fast => picker_state.model_picker_fast_options[option],
            .model => unreachable,
        };
        if (filter.len > 0 and !text_utils.containsIgnoreCase(label, filter)) continue;
        stage.visible[count] = label;
        stage.visible_options[count] = option;
        count += 1;
    }
    return count;
}

fn take_request(list: *std.ArrayList(u64), id: u64) bool {
    for (list.items, 0..) |candidate, index| {
        if (candidate != id) continue;
        _ = list.orderedRemove(index);
        return true;
    }
    return false;
}

/// Deep copy that owns every string and container.
fn own(alloc: Allocator, value: Value) !Owned {
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try std.json.Stringify.value(value, .{}, &encoded.writer);
    return std.json.parseFromSlice(Value, alloc, encoded.written(), .{ .allocate = .alloc_always });
}

fn raw_byte(event: input_action.TerminalInputEvent) ?u8 {
    return switch (event) {
        .raw => |raw| raw.byte,
        .action => |decoded| switch (decoded.action) {
            .remapped_byte => |byte| byte,
            else => null,
        },
        .paste_byte => null,
    };
}

fn is_escape(event: input_action.TerminalInputEvent) bool {
    return event == .action and event.action.action == .escape;
}

fn is_action(event: input_action.TerminalInputEvent, comptime tag: std.meta.Tag(input_action.Action)) bool {
    return event == .action and event.action.action == tag;
}

fn action_of(event: input_action.TerminalInputEvent) ?input_action.Action {
    return switch (event) {
        .action => |decoded| decoded.action,
        else => null,
    };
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

fn boolean(value: ?Value) bool {
    const present = value orelse return false;
    return present == .bool and present.bool;
}

// ---------------------------------------------------------------------------
// Tests

fn parseRows(alloc: Allocator, json: []const u8) !Owned {
    return std.json.parseFromSlice(Value, alloc, json, .{});
}

test "wire rows rebuild gates, children, and effort options of the shared catalog" {
    const alloc = std.testing.allocator;
    var parsed = try parseRows(alloc,
        \\[{"id":"tool_call_mode","value":"code","options":[]},
        \\ {"id":"auto_compaction","value":"off"},
        \\ {"id":"compaction_trigger_k","value":"40k"},
        \\ {"id":"effort","value":"high","options":[{"value":"default"},{"value":"low"},{"value":"high"}]},
        \\ {"id":"review_model","value":"default","display_value":"Provider default"},
        \\ {"id":"fast_mode","value":"off","options":[{"value":"off"},{"value":"on"}]},
        \\ {"id":"daemon_autostart","value":"unavailable"}]
    );
    defer parsed.deinit();
    const snapshot = snapshotFromRows(.en, parsed.value.array.items);
    try std.testing.expect(settings_catalog.childrenActive(snapshot, .tool_call_mode));
    try std.testing.expect(!settings_catalog.childrenActive(snapshot, .auto_compaction));
    try std.testing.expect(settings_catalog.unavailableReason(snapshot, .compaction_trigger_k) != null);
    try std.testing.expectEqualStrings("40k", snapshot.value(.compaction_trigger_k));
    try std.testing.expectEqual(@as(usize, 3), settings_catalog.optionCount(&snapshot, .effort));
    try std.testing.expectEqual(@as(?usize, 2), settings_catalog.selectedOptionIndex(&snapshot, .effort));
    try std.testing.expectEqualStrings("Provider default", snapshot.review_model_display.?);
    try std.testing.expect(snapshot.review_model == null);
    try std.testing.expect(snapshot.supports_fast_mode);
    try std.testing.expect(snapshot.daemon_autostart_read_failed);
}

test "named setting search selects its row through the rebuilt snapshot" {
    const alloc = std.testing.allocator;
    var parsed = try parseRows(alloc,
        \\[{"id":"prompt_history","value":"on"},{"id":"tool_call_mode","value":"native"}]
    );
    defer parsed.deinit();
    const snapshot = snapshotFromRows(.en, parsed.value.array.items);
    var menu: settings_catalog.Menu = .{};
    menu.open();
    menu.resetForQuery(&snapshot, "tool call mode");
    const item = menu.selectedItem(&snapshot, "tool call mode").?;
    try std.testing.expectEqual(SettingId.tool_call_mode, item.id);
    // Described options preview before Enter applies them.
    try std.testing.expect(menu.previewSelectedOption(&snapshot, "tool call mode", 1));
    const change = menu.takePreviewChange(&snapshot, "tool call mode").?;
    try std.testing.expectEqualStrings("code", change.value);
    try std.testing.expect(is_project(.max_agent_steps) and !is_project(.tool_call_mode));
}

test "project rows keep the committed value and the host effective line" {
    const alloc = std.testing.allocator;
    var parsed = try parseRows(alloc,
        \\[{"id":"max_agent_steps","value":"73","effective":"Effective: 200 (from environment; overrides project)"},
        \\ {"id":"project_context","value":"unset","effective":"Effective: on (built-in default)"}]
    );
    defer parsed.deinit();
    var view: settings_catalog.ProjectView = .{};
    buildProjectView(&view, .en, parsed.value.array.items);
    var snapshot: Snapshot = .{ .project = &view };
    try std.testing.expectEqualStrings("73", snapshot.value(.max_agent_steps));
    try std.testing.expectEqualStrings("unset", snapshot.value(.project_context));
    try std.testing.expectEqualStrings("Effective: 200 (from environment; overrides project)", settings_catalog.projectEffectiveText(&snapshot, .max_agent_steps).?);
    snapshot.locale = .en;
    try std.testing.expect(settings_catalog.optionCount(&snapshot, .max_agent_steps) > 1);
}

test "model stages list effort then fast choices and filter by typed text" {
    const alloc = std.testing.allocator;
    var parsed = try parseRows(alloc,
        \\{"id":"m","source":"p","reasoning_efforts":["low","high"],"fast_supported":true}
    );
    defer parsed.deinit();
    const capabilities = entryCapabilities(parsed.value);
    try std.testing.expect(capabilities.supports_fast_mode);
    var stage: Stage = .{ .kind = .effort, .capabilities = capabilities };
    try std.testing.expectEqual(@as(usize, 3), stage_options(&stage, ""));
    try std.testing.expectEqualStrings("default", stage.visible[0]);
    try std.testing.expectEqual(@as(usize, 1), stage_options(&stage, "hi"));
    try std.testing.expectEqual(@as(usize, 2), stage.visible_options[0]);
    stage.kind = .fast;
    try std.testing.expectEqual(@as(usize, 2), stage_options(&stage, ""));
    try std.testing.expectEqualStrings("fast", stage.visible[1]);
    // Unknown Fast capability never offers the step.
    var unknown = try parseRows(alloc, "{\"id\":\"m\",\"source\":\"p\"}");
    defer unknown.deinit();
    try std.testing.expect(!entryCapabilities(unknown.value).supports_fast_mode);
}

test "settled request ids are consumed once" {
    const alloc = std.testing.allocator;
    var list: std.ArrayList(u64) = .empty;
    defer list.deinit(alloc);
    try list.appendSlice(alloc, &.{ 4, 9 });
    try std.testing.expect(take_request(&list, 9));
    try std.testing.expect(!take_request(&list, 9));
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
}

test "model entries keep context and output limits for row facts" {
    const alloc = std.testing.allocator;
    var parsed = try parseRows(alloc,
        \\{"id":"m","source":"p","context_window":128000,"max_output_tokens":32000}
    );
    defer parsed.deinit();
    const capabilities = entryCapabilities(parsed.value);
    try std.testing.expectEqual(@as(?u32, 128_000), capabilities.context_window);
    try std.testing.expectEqual(@as(?u32, 32_000), capabilities.max_output_tokens);
    try std.testing.expect(tokenLimit(.{ .string = "x" }) == null);
}
