//! Inline `/provider ` picker over host-owned configured providers. The list is
//! the profile `SettingsSnapshot.providers` projection; the client never reads
//! profile files. Rows are the configured ids in settings order, then the
//! localized "Add provider…" action. Navigation is client-local: selecting a
//! provider submits the ordinary `/provider <id>` command, and the action row
//! opens the host-owned provider addition wizard.
const std = @import("std");
const picker_state = @import("../core/input/picker_state.zig");
const list_window = @import("../core/shared/list_window.zig");
const configured_provider = @import("../core/config/configured_provider.zig");
const i18n = @import("../core/i18n/i18n.zig");
const messages = @import("../core/i18n/messages/app_settings.zig");
const app_input_messages = @import("../core/i18n/messages/app_input.zig");
const render_input = @import("footer/render_input.zig");
const catalogs = @import("daemon_catalogs.zig");
const daemon_surfaces = @import("daemon_surfaces.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Configured providers plus the trailing action row.
const max_rows = configured_provider.max_providers + 1;

/// Footer column. Labels borrow `State.providers` and static translations, so
/// it is rebuilt for every frame or key press and never retained past one.
pub const Column = struct {
    labels: [max_rows][]const u8 = undefined,
    annotations: [max_rows][]const u8 = undefined,
    count: usize = 0,
};

pub const State = struct {
    /// Owned configured provider ids in profile settings order.
    providers: std.ArrayList([]u8) = .empty,
    /// A profile snapshot has been installed at least once.
    loaded: bool = false,
    /// The last refresh failed; the cached list (possibly empty) stays usable.
    failed: bool = false,
    request: ?u64 = null,
    /// The picker was open at the last refresh; reopening refreshes the list.
    open: bool = false,
    /// Retained only for the footer frame that borrows it.
    column: Column = .{},

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.clear_providers(alloc);
        self.providers.deinit(alloc);
        self.* = .{};
    }

    fn clear_providers(self: *State, alloc: Allocator) void {
        for (self.providers.items) |id| alloc.free(id);
        self.providers.clearRetainingCapacity();
    }

    /// Replaces the cache from a profile SettingsSnapshot. Returns false, and
    /// keeps the cache, for project or provider-less snapshots.
    fn install(self: *State, alloc: Allocator, snapshot: Value) !bool {
        if (!std.mem.eql(u8, string(field(snapshot, "scope")) orelse "", "profile")) return false;
        const list = field(snapshot, "providers") orelse return false;
        if (list != .array) return false;
        var next: std.ArrayList([]u8) = .empty;
        errdefer {
            for (next.items) |id| alloc.free(id);
            next.deinit(alloc);
        }
        try next.ensureTotalCapacity(alloc, @min(list.array.items.len, configured_provider.max_providers));
        for (list.array.items) |entry| {
            if (next.items.len == configured_provider.max_providers) break;
            const id = string(entry) orelse continue;
            if (id.len == 0) continue;
            next.appendAssumeCapacity(try alloc.dupe(u8, id));
        }
        self.clear_providers(alloc);
        self.providers.deinit(alloc);
        self.providers = next;
        self.loaded = true;
        self.failed = false;
        return true;
    }
};

/// Fills `column` with the configured ids (annotating `current`), then the
/// add action, narrowed to `query`. Before the first snapshot nothing is
/// listed, so a partial list without configured providers never flashes.
pub fn fill_column(state: *const State, current: ?[]const u8, locale: i18n.Locale, query: []const u8, column: *Column) usize {
    column.count = 0;
    if (!state.loaded and !state.failed) return 0;
    var count: usize = 0;
    for (state.providers.items) |id| {
        column.labels[count] = id;
        column.annotations[count] = if (current != null and std.mem.eql(u8, current.?, id)) messages.text(locale, .current) else "";
        count += 1;
    }
    column.labels[count] = messages.text(locale, .add_provider);
    column.annotations[count] = messages.text(locale, .new_connection);
    count += 1;
    column.count = picker_state.filterAnnotatedLabels(query, &column.labels, &column.annotations, count);
    return column.count;
}

/// The exactly typed label wins over the highlighted row, case-sensitively
/// like provider ids; surrounding spaces are ignored.
fn selected_label(column: *const Column, query: []const u8, index: usize) ?[]const u8 {
    if (column.count == 0) return null;
    const typed = std.mem.trim(u8, query, " \t");
    if (typed.len != 0) {
        for (column.labels[0..column.count]) |label| if (std.mem.eql(u8, label, typed)) return label;
    }
    return column.labels[index % column.count];
}

fn is_add_label(locale: i18n.Locale, label: []const u8) bool {
    return std.mem.eql(u8, label, messages.text(locale, .add_provider));
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const Catalogs = catalogs.Runtime(App);
        const Surfaces = daemon_surfaces.Runtime(App);

        /// The picker owns the composer row only while idle and unborrowed.
        fn query(app: *App) ?picker_state.ProviderPickerQuery {
            if (Surfaces.active(app) or app.running()) return null;
            return app.input_runtime.picker.activeProviderPickerQuery(&app.input_runtime.edit_state);
        }

        pub fn has_query(app: *App) bool {
            return query(app) != null;
        }

        fn current_provider(app: *App) ?[]const u8 {
            const snapshot = app.snapshot() orelse return null;
            return string(field(field(snapshot, "config") orelse return null, "provider"));
        }

        fn column_for(app: *App, active: picker_state.ProviderPickerQuery, column: *Column) usize {
            return fill_column(&app.surfaces.catalogs.provider, current_provider(app), app.locale, active.query, column);
        }

        /// Call after every composer edit. Opening the picker refreshes the
        /// host list once per opening; the cache renders meanwhile.
        pub fn refresh(app: *App) !void {
            const state = &app.surfaces.catalogs.provider;
            if (!has_query(app)) {
                state.open = false;
                return;
            }
            if (state.open) return;
            state.open = true;
            try request(app);
            app.shell.render_requests.request(.footer);
        }

        fn request(app: *App) !void {
            const state = &app.surfaces.catalogs.provider;
            if (state.request != null) return;
            state.request = app.send("_reirin/settings/get", .{ .scope = "profile", .workspace_root = app.workspace_root }) catch |err| {
                // Not yet connected: the next opening retries, and the startup
                // profile snapshot also fills the cache.
                if (err == error.ClientDisconnected or err == error.ClientStopped or err == error.OutboundQueueFull or err == error.TooManyRequests) return;
                return err;
            };
        }

        /// Observes every settings response so startup preferences and
        /// settings writes also refresh the cache; claims only its own request.
        pub fn apply_response(app: *App, id: u64, method: []const u8, result: Value) !bool {
            const state = &app.surfaces.catalogs.provider;
            const own = state.request == id;
            if (own) state.request = null;
            if (std.mem.eql(u8, method, "_reirin/settings/get") or std.mem.eql(u8, method, "_reirin/settings/set")) {
                if (try state.install(app.alloc, result)) app.shell.render_requests.request(.footer);
            }
            return own;
        }

        pub fn apply_request_failed(app: *App, id: u64, message: ?[]const u8) !bool {
            const state = &app.surfaces.catalogs.provider;
            if (state.request != id) return false;
            state.request = null;
            state.failed = true;
            if (has_query(app)) try app.notice("warning", message orelse app_input_messages.text(app.locale, .request_failed));
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Up/Down. Consumes the arrow whenever the picker is open.
        pub fn move(app: *App, delta: i32) bool {
            const active = query(app) orelse return false;
            var column: Column = .{};
            const count = column_for(app, active, &column);
            const picker = &app.input_runtime.picker;
            list_window.advanceSelection(&picker.provider_column_index, &picker.provider_column_window_start, count, delta);
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Tab: writes the highlighted label after the typed `/provider ` prefix.
        pub fn autocomplete(app: *App) !bool {
            const active = query(app) orelse return false;
            var column: Column = .{};
            _ = column_for(app, active, &column);
            const label = selected_label(&column, active.query, app.input_runtime.picker.provider_column_index) orelse return true;
            const text = try std.fmt.allocPrint(app.alloc, "{s}{s}", .{ active.prefix, label });
            defer app.alloc.free(text);
            try app.input_runtime.textReplacementState().replace(app.alloc, text);
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Enter. The add action opens the wizard and returns true. A provider
        /// rewrites the composer to the canonical `/provider <id>` and returns
        /// false, so the caller's ordinary command submission (history, draft
        /// clearing, command FIFO) sends it. No matching row returns false and
        /// the typed text reaches the host, which reports the unknown provider.
        /// Before the first list arrives Enter is consumed unless the action
        /// label itself was typed: an unlisted row must never be selected.
        pub fn submit(app: *App) !bool {
            const active = query(app) orelse return false;
            if (is_add_label(app.locale, std.mem.trim(u8, active.query, " \t"))) {
                try open_wizard(app);
                return true;
            }
            const state = &app.surfaces.catalogs.provider;
            if (!state.loaded and !state.failed) return true;
            var column: Column = .{};
            _ = column_for(app, active, &column);
            const label = selected_label(&column, active.query, app.input_runtime.picker.provider_column_index) orelse return false;
            if (is_add_label(app.locale, label)) {
                try open_wizard(app);
                return true;
            }
            const text = try std.fmt.allocPrint(app.alloc, "/provider {s}", .{label});
            defer app.alloc.free(text);
            try app.input_runtime.textReplacementState().replace(app.alloc, text);
            return false;
        }

        /// Escape: hides the picker until its trigger changes.
        pub fn dismiss(app: *App) bool {
            if (!has_query(app)) return false;
            app.input_runtime.picker.clearProviderPickerFlow();
            app.input_runtime.picker.dismissInlinePicker(.provider);
            app.surfaces.catalogs.provider.open = false;
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Bare `/provider` opens this picker, as in the in-process app, rather
        /// than the host's `provider_add` outcome. A command line naming the
        /// visible action label, from history, a queued line, or a busy
        /// composer, opens the wizard instead of sending the label to the host
        /// as a provider id.
        pub fn execute_local_command(app: *App, line: []const u8) !bool {
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            const end = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
            if (!std.ascii.eqlIgnoreCase(trimmed[0..end], "/provider")) return false;
            if (end == trimmed.len) {
                // A running turn leaves the picker closed, and a replayed line
                // never replaces newer typing; the host reports either case.
                if (Surfaces.active(app) or app.running() or app.input_runtime.edit_state.input.items.len != 0) return false;
                try app.input_runtime.textReplacementState().replace(app.alloc, picker_state.provider_prefix);
                try refresh(app);
                app.shell.render_requests.request(.footer);
                return true;
            }
            if (!is_add_label(app.locale, std.mem.trim(u8, trimmed[end..], " \t"))) return false;
            try open_wizard(app);
            return true;
        }

        fn open_wizard(app: *App) !void {
            app.input_runtime.picker.clearProviderPickerFlow();
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            app.surfaces.catalogs.provider.open = false;
            _ = try Catalogs.open(app, "provider_add");
            app.shell.render_requests.request(.footer);
        }

        pub fn fill_footer(app: *App, ctx: *render_input.RenderContext) void {
            const active = query(app) orelse return;
            const state = &app.surfaces.catalogs.provider;
            const count = column_for(app, active, &state.column);
            ctx.provider_query_active = true;
            ctx.provider_picker_completions = state.column.labels[0..count];
            ctx.provider_picker_annotations = state.column.annotations[0..count];
            ctx.provider_picker_completion_index = if (count > 0) app.input_runtime.picker.provider_column_index % count else 0;
            ctx.provider_picker_completion_window_start = app.input_runtime.picker.provider_column_window_start;
            ctx.provider_picker_completion_anchor = active.token_start;
        }
    };
}

fn field(value: ?Value, name: []const u8) ?Value {
    const object = value orelse return null;
    if (object != .object) return null;
    return object.object.get(name);
}

fn string(value: ?Value) ?[]const u8 {
    const text = value orelse return null;
    return if (text == .string) text.string else null;
}

// ---------------------------------------------------------------------------
// Tests use the real daemon client App; no terminal or transport is started.

const TestApp = @import("../core/app/daemon_app.zig").App;
const Provider = Runtime(TestApp);

fn test_app(alloc: Allocator) !TestApp {
    const connection = try @import("../client/connection.zig").Connection.create(alloc, .{});
    errdefer connection.destroy();
    const root = try alloc.dupe(u8, "/tmp/project");
    return .{
        .alloc = alloc,
        .connection = connection,
        .shell = @import("transcript/runtime.zig").TranscriptRuntime.init(std.Io.File.stdout()),
        .store = @import("../client/store.zig").SessionStore.init(alloc),
        .workspace_root = root,
        .environment = std.process.Environ.Map.init(alloc),
        .locale = .en,
    };
}

fn install_profile(app: *TestApp, id: u64, json: []const u8) !bool {
    const parsed = try std.json.parseFromSlice(Value, app.alloc, json, .{});
    defer parsed.deinit();
    return Provider.apply_response(app, id, "_reirin/settings/get", parsed.value);
}

fn type_text(app: *TestApp, text: []const u8) !void {
    try app.input_runtime.textReplacementState().replace(app.alloc, text);
    try Provider.refresh(app);
}

fn footer_labels(app: *TestApp) []const []const u8 {
    var ctx: render_input.RenderContext = .{ .stream = .{}, .has_api_key = true, .model = "", .input = &app.input_runtime };
    Provider.fill_footer(app, &ctx);
    return if (ctx.provider_query_active) ctx.provider_picker_completions else &.{};
}

test "provider column lists configured ids in order, then the localized action, filtered and annotated" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    var column: Column = .{};
    try std.testing.expectEqual(@as(usize, 0), fill_column(&state, null, .en, "", &column));
    const snapshot = try std.json.parseFromSlice(Value, alloc,
        \\{"scope":"profile","workspace_root":"/w","rows":[],"providers":["zeta","alpha",7,""]}
    , .{});
    defer snapshot.deinit();
    try std.testing.expect(try state.install(alloc, snapshot.value));
    try std.testing.expectEqual(@as(usize, 3), fill_column(&state, "alpha", .en, "", &column));
    for ([_][]const u8{ "zeta", "alpha", "Add provider…" }, column.labels[0..3]) |expected, label| try std.testing.expectEqualStrings(expected, label);
    for ([_][]const u8{ "", "current", "new connection" }, column.annotations[0..3]) |expected, annotation| try std.testing.expectEqualStrings(expected, annotation);
    try std.testing.expectEqual(@as(usize, 1), fill_column(&state, null, .en, " ALP ", &column));
    try std.testing.expectEqualStrings("alpha", column.labels[0]);
    try std.testing.expectEqual(@as(usize, 1), fill_column(&state, null, .ja, "プロバイダー", &column));
    try std.testing.expectEqualStrings("プロバイダーを追加…", column.labels[0]);
    try std.testing.expectEqualStrings("新しい接続", column.annotations[0]);

    const project = try std.json.parseFromSlice(Value, alloc,
        \\{"scope":"project","workspace_root":"/w","rows":[]}
    , .{});
    defer project.deinit();
    try std.testing.expect(!try state.install(alloc, project.value));
    try std.testing.expectEqual(@as(usize, 2), state.providers.items.len);
}

test "exact typed label wins over the highlighted row and stays case-sensitive" {
    var column: Column = .{};
    column.labels[0] = "local";
    column.labels[1] = "remote";
    column.count = 2;
    try std.testing.expectEqualStrings("remote", selected_label(&column, " remote ", 0).?);
    try std.testing.expectEqualStrings("local", selected_label(&column, "REMOTE", 0).?);
    try std.testing.expectEqualStrings("remote", selected_label(&column, "", 3).?);
    column.count = 0;
    try std.testing.expect(selected_label(&column, "local", 0) == null);
}

test "opening the picker refreshes once per opening and every profile snapshot updates the cache" {
    const alloc = std.testing.allocator;
    var app = try test_app(alloc);
    defer app.deinit();
    // The startup preferences response is not the picker's own request.
    try std.testing.expect(!try install_profile(&app, 999, "{\"scope\":\"profile\",\"rows\":[],\"providers\":[\"local\",\"remote\"]}"));
    try type_text(&app, "/provider ");
    const first = app.surfaces.catalogs.provider.request.?;
    try type_text(&app, "/provider remo");
    try std.testing.expectEqual(first, app.surfaces.catalogs.provider.request.?);
    const before = footer_labels(&app);
    try std.testing.expectEqual(@as(usize, 1), before.len);
    try std.testing.expectEqualStrings("remote", before[0]);
    try std.testing.expect(try install_profile(&app, first, "{\"scope\":\"profile\",\"rows\":[],\"providers\":[\"local\",\"remote\",\"second-remote\"]}"));
    try std.testing.expect(app.surfaces.catalogs.provider.request == null);
    try std.testing.expectEqual(@as(usize, 2), footer_labels(&app).len);
    // Leaving and reopening asks the host again, for providers added meanwhile.
    try type_text(&app, "/provide");
    try std.testing.expect(!app.surfaces.catalogs.provider.open);
    try std.testing.expectEqual(@as(usize, 0), footer_labels(&app).len);
    try type_text(&app, "/provider ");
    try std.testing.expect(app.surfaces.catalogs.provider.request.? != first);
}

test "arrows, Tab, and Enter select configured providers through the ordinary command path" {
    const alloc = std.testing.allocator;
    var app = try test_app(alloc);
    defer app.deinit();
    _ = try install_profile(&app, 999, "{\"scope\":\"profile\",\"rows\":[],\"providers\":[\"local\",\"remote\"]}");
    try type_text(&app, "/provider ");
    const labels = footer_labels(&app);
    try std.testing.expectEqual(@as(usize, 3), labels.len);
    try std.testing.expectEqualStrings("Add provider…", labels[2]);
    try std.testing.expect(Provider.move(&app, 1));
    try std.testing.expect(try Provider.autocomplete(&app));
    try std.testing.expectEqualStrings("/provider remote", app.input_runtime.edit_state.input.items);
    // Enter rewrites to the canonical line and leaves submission to the caller.
    try type_text(&app, "  /PROVIDER  local ");
    try std.testing.expect(!try Provider.submit(&app));
    try std.testing.expectEqualStrings("/provider local", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.surfaces.catalogs.provider_request == null);
    // An unmatched query falls through untouched.
    try type_text(&app, "/provider nowhere");
    try std.testing.expect(!try Provider.submit(&app));
    try std.testing.expectEqualStrings("/provider nowhere", app.input_runtime.edit_state.input.items);
    // Escape hides the picker until the trigger changes.
    try type_text(&app, "/provider ");
    try std.testing.expect(Provider.dismiss(&app));
    try std.testing.expect(!Provider.has_query(&app));
    try std.testing.expect(!Provider.move(&app, 1));
}

test "the add action opens the host wizard from the sole row, the typed label, and a command line" {
    const alloc = std.testing.allocator;
    var app = try test_app(alloc);
    defer app.deinit();
    _ = try install_profile(&app, 999, "{\"scope\":\"profile\",\"rows\":[],\"providers\":[]}");
    try type_text(&app, "/provider ");
    const labels = footer_labels(&app);
    try std.testing.expectEqual(@as(usize, 1), labels.len);
    try std.testing.expect(try Provider.submit(&app));
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    const first = app.surfaces.catalogs.provider_request.?;

    _ = try install_profile(&app, 998, "{\"scope\":\"profile\",\"rows\":[],\"providers\":[\"local\",\"remote\"]}");
    try type_text(&app, "/provider Add provider…");
    try std.testing.expect(try Provider.submit(&app));
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    const second = app.surfaces.catalogs.provider_request.?;
    try std.testing.expect(second != first);

    try std.testing.expect(try Provider.execute_local_command(&app, " /provider  Add provider… "));
    try std.testing.expect(app.surfaces.catalogs.provider_request.? != second);
    try std.testing.expect(!try Provider.execute_local_command(&app, "/provider local"));
    try std.testing.expect(!try Provider.execute_local_command(&app, "/model Add provider…"));
}

test "bare /provider opens the picker and Enter waits for the host list before selecting" {
    const alloc = std.testing.allocator;
    var app = try test_app(alloc);
    defer app.deinit();
    try std.testing.expect(try Provider.execute_local_command(&app, " /provider "));
    try std.testing.expectEqualStrings("/provider ", app.input_runtime.edit_state.input.items);
    const id = app.surfaces.catalogs.provider.request.?;
    // Loading: the sole add row is not listed and Enter selects nothing.
    try std.testing.expectEqual(@as(usize, 0), footer_labels(&app).len);
    try std.testing.expect(try Provider.submit(&app));
    try std.testing.expect(app.surfaces.catalogs.provider_request == null);
    try std.testing.expectEqualStrings("/provider ", app.input_runtime.edit_state.input.items);
    // Typing the action label is explicit even while loading.
    try type_text(&app, "/provider Add provider…");
    try std.testing.expect(try Provider.submit(&app));
    try std.testing.expect(app.surfaces.catalogs.provider_request != null);
    app.surfaces.catalogs.provider_request = null;

    try type_text(&app, "/provider ");
    try std.testing.expect(try install_profile(&app, id, "{\"scope\":\"profile\",\"rows\":[],\"providers\":[\"fake\",\"second\"]}"));
    try std.testing.expect(Provider.move(&app, 1));
    try std.testing.expect(!try Provider.submit(&app));
    try std.testing.expectEqualStrings("/provider second", app.input_runtime.edit_state.input.items);
    // A replayed bare line never replaces newer composer text.
    try std.testing.expect(!try Provider.execute_local_command(&app, "/provider"));
    try std.testing.expectEqualStrings("/provider second", app.input_runtime.edit_state.input.items);
}

test "a failed refresh keeps the action reachable and the cache intact" {
    const alloc = std.testing.allocator;
    var app = try test_app(alloc);
    defer app.deinit();
    try type_text(&app, "/provider ");
    try std.testing.expectEqual(@as(usize, 0), footer_labels(&app).len);
    const id = app.surfaces.catalogs.provider.request.?;
    // Closed before the failure lands: no notice, only the retained state.
    try type_text(&app, "");
    try std.testing.expect(!try Provider.apply_request_failed(&app, id + 1, null));
    try std.testing.expect(try Provider.apply_request_failed(&app, id, "offline"));
    try std.testing.expect(app.surfaces.catalogs.provider.request == null);
    try type_text(&app, "/provider ");
    try std.testing.expect(app.surfaces.catalogs.provider.request.? != id);
    const labels = footer_labels(&app);
    try std.testing.expectEqual(@as(usize, 1), labels.len);
    try std.testing.expectEqualStrings("Add provider…", labels[0]);
    // A later snapshot replaces the failed state.
    try std.testing.expect(try install_profile(&app, app.surfaces.catalogs.provider.request.?, "{\"scope\":\"profile\",\"rows\":[],\"providers\":[\"local\"]}"));
    try std.testing.expect(!app.surfaces.catalogs.provider.failed);
    try std.testing.expectEqual(@as(usize, 2), footer_labels(&app).len);
}
