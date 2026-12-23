//! Inline `/usage` and `/cost` dashboard over the host `UsageSnapshot`. The
//! host owns every figure (`_reirin/usage/get`); this surface keeps only
//! scope navigation, model selection, and expansion, reusing the terminal
//! dashboard state (`usage_menu.State`) and its compact footer presentation.
const std = @import("std");
const input_action = @import("../core/input/input_action.zig");
const input_reset = @import("../core/input/input_reset.zig");
const usage_menu = @import("../core/session/usage_menu.zig");
const usage_report = @import("../core/session/usage_report.zig");
const command_messages = @import("../core/i18n/messages/app_commands.zig");
const render_input = @import("footer/render_input.zig");
const compact_menu = @import("footer/compact_command_menu_presentation.zig");
const selection_motion = @import("footer/selection_motion.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Scope = usage_report.Scope;

pub const State = struct {
    menu: usage_menu.State = .{},
    request: ?u64 = null,
    request_scope: Scope = .days_30,
    /// Superseded or closed queries; their outcomes are claimed silently.
    /// Holds spare capacity for `request` so retiring never allocates.
    stale: std.ArrayList(u64) = .empty,

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.menu.close(alloc);
        self.stale.deinit(alloc);
        self.* = .{};
    }

    pub fn active(self: *const State) bool {
        return self.menu.active;
    }

    /// Closes the dashboard; an in-flight query stays claimable.
    pub fn close(self: *State, alloc: Allocator) void {
        self.menu.close(alloc);
        self.retire();
    }

    fn retire(self: *State) void {
        const id = self.request orelse return;
        self.request = null;
        self.stale.appendAssumeCapacity(id);
    }

    fn take_stale(self: *State, id: u64) bool {
        const index = std.mem.findScalar(u64, self.stale.items, id) orelse return false;
        _ = self.stale.swapRemove(index);
        return true;
    }
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const Catalogs = @import("daemon_catalogs.zig").Runtime(App);

        fn state(app: *App) *State {
            return &app.surfaces.catalogs.usage;
        }

        /// Opens on 30 days, like the terminal dashboard, and queries the host.
        pub fn open(app: *App, target: []const u8) !bool {
            if (!std.mem.eql(u8, target, "usage")) return false;
            state(app).menu.openLoading(app.alloc, .days_30);
            try refresh(app, .days_30);
            return true;
        }

        pub fn apply_response(app: *App, id: u64, result: Value) !bool {
            const s = state(app);
            if (s.take_stale(id)) return true;
            if (s.request != id) return false;
            s.request = null;
            var snapshot = parse_snapshot(app.alloc, result) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.InvalidUsageSnapshot => {
                    try failed(app, s.request_scope);
                    return true;
                },
            };
            if (snapshot.scope != s.request_scope) {
                snapshot.deinit(app.alloc);
                try failed(app, s.request_scope);
                return true;
            }
            // Keeps selection and expansion by model across refreshes.
            s.menu.replaceOwned(app.alloc, snapshot);
            Catalogs.changed(app);
            return true;
        }

        pub fn apply_request_failed(app: *App, id: u64) !bool {
            const s = state(app);
            if (s.take_stale(id)) return true;
            if (s.request != id) return false;
            s.request = null;
            try failed(app, s.request_scope);
            return true;
        }

        pub fn route_input(app: *App, event: input_action.TerminalInputEvent) !bool {
            const s = state(app);
            if (!s.active()) return false;
            const before = s.menu.selected_model;
            switch (event) {
                .paste_byte => {},
                .raw => |raw| switch (raw.byte) {
                    3 => {
                        try Catalogs.close(app);
                        return true;
                    },
                    '\t' => try switch_scope(app, cycle(s.menu.navigationScope(), 1)),
                    '\r' => _ = s.menu.toggleExpanded(visible_models(app)),
                    'r', 'R' => try refresh(app, s.menu.navigationScope()),
                    10 => _ = s.menu.moveModel(1, visible_models(app)),
                    11 => _ = s.menu.moveModel(-1, visible_models(app)),
                    0x80...0xff => input_reset.resetPendingTextScalarWithTrace(&app.input_runtime.text_scalar, "compact_command_menu_active"),
                    else => {},
                },
                .action => |decoded| switch (decoded.action) {
                    .escape => {
                        try Catalogs.close(app);
                        return true;
                    },
                    .toggle_permission_mode => try switch_scope(app, cycle(s.menu.navigationScope(), -1)),
                    .cursor_left => try switch_scope(app, s.menu.navigationScope().previous()),
                    .cursor_right => try switch_scope(app, s.menu.navigationScope().next()),
                    .cursor_up, .history_up => _ = s.menu.moveModel(-1, visible_models(app)),
                    .cursor_down, .history_down => _ = s.menu.moveModel(1, visible_models(app)),
                    .mouse_wheel => |scroll| _ = s.menu.moveModel(if (scroll.direction == .up) -1 else 1, visible_models(app)),
                    else => {},
                },
            }
            if (s.menu.selected_model != before and s.menu.snapshot != null) selection_motion.queueMove(&app.shell.render_requests, .usage);
            Catalogs.changed(app);
            return true;
        }

        pub fn fill_footer(app: *App, ctx: *render_input.RenderContext) void {
            const s = state(app);
            if (s.active()) ctx.usage_menu = render_input.usageMenuProjection(&s.menu);
        }

        /// A new scope shows its tab loading until its own snapshot arrives.
        fn switch_scope(app: *App, scope: Scope) !void {
            const s = state(app);
            if (scope == s.menu.navigationScope()) return;
            s.menu.setLoadingScope(app.alloc, scope);
            try refresh(app, scope);
        }

        /// The displayed snapshot, if any, stays until the reply replaces it;
        /// a failure keeps it and marks the refresh failed.
        fn refresh(app: *App, scope: Scope) !void {
            query(app, scope) catch |err| {
                if (err == error.OutOfMemory) return err;
                try failed(app, scope);
            };
        }

        fn query(app: *App, scope: Scope) !void {
            const s = state(app);
            s.retire();
            try s.stale.ensureUnusedCapacity(app.alloc, 1);
            s.request = try app.send("_reirin/usage/get", .{
                .session_id = app.session_id(),
                .scope = @tagName(scope),
            });
            s.request_scope = scope;
        }

        fn failed(app: *App, scope: Scope) !void {
            try state(app).menu.recordRefreshFailure(app.alloc, scope, command_messages.text(app.locale, .usage_unavailable));
            Catalogs.changed(app);
        }

        /// Model rows the footer paints, so selection stays inside the window.
        fn visible_models(app: *App) usize {
            const projection = render_input.usageMenuProjection(&state(app).menu);
            const cols = app.shell.layout.cols;
            const rows = @min(compact_menu.desiredRowCount(.{ .usage = projection }, cols, app.locale), app.shell.layout.rows -| 3);
            return compact_menu.usageVisibleModelItems(projection, rows, cols, app.locale);
        }
    };
}

/// Tab order of the dashboard tabs: 30 days, 7 days, 24 hours, Session.
fn cycle(current: Scope, delta: i32) Scope {
    return if (delta < 0) switch (current) {
        .days_30 => .session,
        .days_7 => .days_30,
        .hours_24 => .days_7,
        .session => .hours_24,
    } else switch (current) {
        .days_30 => .days_7,
        .days_7 => .hours_24,
        .hours_24 => .session,
        .session => .days_30,
    };
}

pub const ParseError = Allocator.Error || error{InvalidUsageSnapshot};

/// Rebuilds a host `UsageSnapshot` (`output_contracts.UsageSnapshot.renderJson`,
/// plus the query-only `session_activity` and origin counters when present).
/// Caller owns the result.
pub fn parse_snapshot(alloc: Allocator, value: Value) ParseError!usage_report.Snapshot {
    if (!std.mem.eql(u8, string(field(value, "kind")) orelse "", "usage")) return error.InvalidUsageSnapshot;
    const scope = parse_scope(string(field(value, "period")) orelse "") orelse return error.InvalidUsageSnapshot;
    const coverage = field(value, "coverage") orelse return error.InvalidUsageSnapshot;
    const coverage_status = std.meta.stringToEnum(usage_report.Coverage, string(field(coverage, "status")) orelse "") orelse return error.InvalidUsageSnapshot;
    const completeness = std.meta.stringToEnum(usage_report.Completeness, string(field(value, "completeness")) orelse "") orelse return error.InvalidUsageSnapshot;
    const totals_value = field(value, "totals") orelse return error.InvalidUsageSnapshot;
    const totals: ?usage_report.Totals = if (totals_value == .null) null else try parse_totals(totals_value);

    var origins: usage_report.OriginUsages = .initFill(.{});
    if (field(value, "origins")) |list| {
        if (list != .array) return error.InvalidUsageSnapshot;
        for (list.array.items) |entry| {
            const origin = std.meta.stringToEnum(usage_report.FeatureOrigin, string(field(entry, "origin")) orelse "") orelse return error.InvalidUsageSnapshot;
            origins.set(origin, try parse_origin(entry));
        }
    }
    const activity = field(value, "session_activity");
    const session_activity: ?usage_report.SessionActivity = if (activity == null or activity.? == .null) null else try parse_activity(activity.?);

    const list = field(value, "models") orelse return error.InvalidUsageSnapshot;
    if (list != .array) return error.InvalidUsageSnapshot;
    const models = try alloc.alloc(usage_report.ModelUsage, list.array.items.len);
    var parsed: usize = 0;
    errdefer {
        for (models[0..parsed]) |*model| model.deinit(alloc);
        alloc.free(models);
    }
    for (list.array.items, models) |entry, *model| {
        const name = string(field(entry, "model")) orelse return error.InvalidUsageSnapshot;
        const model_totals = try parse_totals(field(entry, "totals") orelse return error.InvalidUsageSnapshot);
        model.* = .{ .model = try alloc.dupe(u8, name), .totals = model_totals };
        parsed += 1;
    }
    return .{
        .scope = scope,
        .snapshot_time_ms = try signed(field(value, "snapshot_time_ms")),
        .window_start_ms = try signed(field(value, "window_start_ms")),
        .coverage_started_at_ms = try optional_signed(field(coverage, "started_at_ms")),
        .coverage = coverage_status,
        .completeness = completeness,
        .totals = totals,
        .models = models,
        .history_turns = try optional_unsigned(field(value, "history_turns")),
        .session_activity = session_activity,
        .origins = origins,
    };
}

fn parse_scope(period: []const u8) ?Scope {
    for (std.meta.tags(Scope)) |scope| {
        if (std.mem.eql(u8, period, scope.cliValue() orelse "session")) return scope;
    }
    return null;
}

fn parse_totals(value: Value) ParseError!usage_report.Totals {
    return .{
        .total_tokens = try unsigned(field(value, "total_tokens")),
        .input_tokens = try unsigned(field(value, "input_tokens")),
        .output_tokens = try unsigned(field(value, "output_tokens")),
        .cache_read_tokens = try unsigned(field(value, "cache_read_tokens")),
        .cache_write_tokens = try unsigned(field(value, "cache_write_tokens")),
        .reasoning_tokens = try optional_unsigned(field(value, "reasoning_tokens")),
        .request_count = try optional_unsigned(field(value, "request_count")),
        .total_cost = (try number(field(value, "spend"))) orelse return error.InvalidUsageSnapshot,
        .cost_estimated = try boolean(field(value, "spend_estimated")),
    };
}

/// Without the query-only counters, settled requests stand in for
/// invocations and `complete` decides whether the spend is unknown.
fn parse_origin(value: Value) ParseError!usage_report.OriginUsage {
    const totals = field(value, "totals") orelse return error.InvalidUsageSnapshot;
    const requests = (try optional_unsigned(field(totals, "request_count"))) orelse 0;
    const complete = try boolean(field(value, "complete"));
    return .{
        .invocation_count = (try optional_unsigned(field(value, "invocation_count"))) orelse requests,
        .unbilled_count = (try optional_unsigned(field(value, "unbilled_count"))) orelse 0,
        .incomplete = if (field(value, "incomplete")) |incomplete| try boolean(incomplete) else !complete,
        .settled = .{
            .input_tokens = try unsigned(field(totals, "input_tokens")),
            .output_tokens = try unsigned(field(totals, "output_tokens")),
            .cache_read_tokens = try unsigned(field(totals, "cache_read_tokens")),
            .cache_write_tokens = try unsigned(field(totals, "cache_write_tokens")),
            .reasoning_tokens = try optional_unsigned(field(totals, "reasoning_tokens")),
            .request_count = requests,
            .total_cost = (try number(field(totals, "spend"))) orelse 0,
            .cost_estimated = try boolean(field(totals, "spend_estimated")),
        },
    };
}

fn parse_activity(value: Value) ParseError!usage_report.SessionActivity {
    return .{
        .api_duration_complete = try boolean(field(value, "api_duration_complete")),
        .wall_duration_complete = try boolean(field(value, "wall_duration_complete")),
        .code_complete = try boolean(field(value, "code_complete")),
        .api_duration_ms = try unsigned(field(value, "api_duration_ms")),
        .wall_duration_ms = try unsigned(field(value, "wall_duration_ms")),
        .lines_added = try unsigned(field(value, "lines_added")),
        .lines_removed = try unsigned(field(value, "lines_removed")),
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

fn unsigned(value: ?Value) ParseError!u64 {
    return (try optional_unsigned(value)) orelse error.InvalidUsageSnapshot;
}

fn optional_unsigned(value: ?Value) ParseError!?u64 {
    const present = value orelse return null;
    return switch (present) {
        .null => null,
        .integer => |integer| std.math.cast(u64, integer) orelse error.InvalidUsageSnapshot,
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch error.InvalidUsageSnapshot,
        else => error.InvalidUsageSnapshot,
    };
}

fn signed(value: ?Value) ParseError!i64 {
    return (try optional_signed(value)) orelse error.InvalidUsageSnapshot;
}

fn optional_signed(value: ?Value) ParseError!?i64 {
    const present = value orelse return null;
    return switch (present) {
        .null => null,
        .integer => |integer| integer,
        else => error.InvalidUsageSnapshot,
    };
}

/// A present `null` is unknown spend; a missing field is malformed.
fn number(value: ?Value) ParseError!?f64 {
    const present = value orelse return error.InvalidUsageSnapshot;
    const parsed: f64 = switch (present) {
        .null => return null,
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return error.InvalidUsageSnapshot,
        else => return error.InvalidUsageSnapshot,
    };
    if (!std.math.isFinite(parsed)) return error.InvalidUsageSnapshot;
    return parsed;
}

fn boolean(value: ?Value) ParseError!bool {
    const present = value orelse return error.InvalidUsageSnapshot;
    return if (present == .bool) present.bool else error.InvalidUsageSnapshot;
}

// ---------------------------------------------------------------------------

const totals_json =
    \\{"total_tokens":12,"input_tokens":10,"output_tokens":2,"cache_read_tokens":1,"cache_write_tokens":0,"reasoning_tokens":1,"request_count":1,"spend":0.25,"spend_estimated":false}
;

fn model_json(comptime name: []const u8) []const u8 {
    return "{\"model\":\"" ++ name ++ "\",\"totals\":" ++ totals_json ++ "}";
}

fn fixture(comptime period: []const u8, comptime models: []const u8, comptime extra: []const u8) []const u8 {
    return "{\"kind\":\"usage\",\"schema_version\":1,\"period\":\"" ++ period ++
        "\",\"snapshot_time_ms\":5,\"window_start_ms\":0,\"coverage\":{\"status\":\"full\",\"started_at_ms\":0,\"full_window\":true}," ++
        "\"completeness\":\"complete\",\"totals\":" ++ totals_json ++ ",\"models\":[" ++ models ++ "]" ++ extra ++ "}";
}

fn parse_fixture(alloc: Allocator, json: []const u8) !usage_report.Snapshot {
    const parsed = try std.json.parseFromSlice(Value, alloc, json, .{});
    defer parsed.deinit();
    return parse_snapshot(alloc, parsed.value);
}

test "usage snapshot parser round-trips the canonical host serializer" {
    const alloc = std.testing.allocator;
    const output_contracts = @import("../core/output/output_contracts.zig");
    var name = "provider/a".*;
    var models = [_]usage_report.ModelUsage{.{ .model = &name, .totals = .{
        .total_tokens = 12,
        .input_tokens = 10,
        .output_tokens = 2,
        .cache_read_tokens = 1,
        .cache_write_tokens = 0,
        .reasoning_tokens = null,
        .request_count = 3,
        .total_cost = 0.25,
        .cost_estimated = true,
    } }};
    var report: usage_report.Snapshot = .{
        .scope = .days_7,
        .snapshot_time_ms = 1000,
        .window_start_ms = 400,
        .coverage_started_at_ms = 200,
        .coverage = .partial,
        .completeness = .pending,
        .totals = models[0].totals,
        .models = &models,
    };
    report.origins.set(.planner, .{ .invocation_count = 2, .settled = .{ .input_tokens = 4, .output_tokens = 1, .request_count = 2, .total_cost = 0.5 } });
    report.origins.set(.review, .{ .invocation_count = 1, .incomplete = true });
    const json = try (output_contracts.UsageSnapshot{ .report = &report }).renderJson(alloc);
    defer alloc.free(json);

    var parsed = try parse_fixture(alloc, json);
    defer parsed.deinit(alloc);
    try std.testing.expectEqual(Scope.days_7, parsed.scope);
    try std.testing.expectEqual(@as(i64, 1000), parsed.snapshot_time_ms);
    try std.testing.expectEqual(@as(i64, 400), parsed.window_start_ms);
    try std.testing.expectEqual(@as(?i64, 200), parsed.coverage_started_at_ms);
    try std.testing.expectEqual(usage_report.Coverage.partial, parsed.coverage);
    try std.testing.expectEqual(usage_report.Completeness.pending, parsed.completeness);
    try std.testing.expectEqual(report.totals.?, parsed.totals.?);
    try std.testing.expectEqual(@as(usize, 1), parsed.models.len);
    try std.testing.expectEqualStrings("provider/a", parsed.models[0].model);
    try std.testing.expectEqual(models[0].totals, parsed.models[0].totals);
    try std.testing.expect(parsed.session_activity == null);
    for ([_]usage_report.FeatureOrigin{ .planner, .review, .retro }) |origin| {
        const expected = report.origins.get(origin);
        const actual = parsed.origins.get(origin);
        try std.testing.expectEqual(expected.hasUsage(), actual.hasUsage());
        try std.testing.expectEqual(expected.costComplete(), actual.costComplete());
        try std.testing.expectEqual(expected.incomplete, actual.incomplete);
        if (expected.hasUsage()) try std.testing.expectEqual(try expected.totals(), try actual.totals());
    }

    // The `_reirin/usage/get` variant adds exact origin counters and, for
    // Session, the activity rows; both round-trip without approximation.
    report.scope = .session;
    report.session_activity = .{ .api_duration_complete = true, .wall_duration_complete = false, .code_complete = true, .api_duration_ms = 5, .wall_duration_ms = 6, .lines_added = 7, .lines_removed = 2 };
    report.origins.set(.retro, .{ .invocation_count = 3, .unbilled_count = 1, .settled = .{ .input_tokens = 2, .request_count = 1, .total_cost = 0.1 } });
    const dashboard_json = try (output_contracts.UsageSnapshot{ .report = &report, .include_dashboard_details = true }).renderJson(alloc);
    defer alloc.free(dashboard_json);
    var dashboard = try parse_fixture(alloc, dashboard_json);
    defer dashboard.deinit(alloc);
    try std.testing.expectEqual(Scope.session, dashboard.scope);
    try std.testing.expectEqual(report.session_activity.?, dashboard.session_activity.?);
    for ([_]usage_report.FeatureOrigin{ .planner, .review, .retro }) |origin| {
        const expected = report.origins.get(origin);
        const actual = dashboard.origins.get(origin);
        try std.testing.expectEqual(expected.invocation_count, actual.invocation_count);
        try std.testing.expectEqual(expected.unbilled_count, actual.unbilled_count);
        try std.testing.expectEqual(expected.incomplete, actual.incomplete);
        try std.testing.expectEqual(expected.costComplete(), actual.costComplete());
    }
}

test "usage snapshot parser reads query-only fields and rejects malformed snapshots" {
    const alloc = std.testing.allocator;
    var session = try parse_fixture(alloc, comptime fixture("session", model_json("provider/a"),
        \\,"session_activity":{"api_duration_complete":true,"wall_duration_complete":false,"code_complete":true,"api_duration_ms":7,"wall_duration_ms":9,"lines_added":3,"lines_removed":4},
        \\"origins":[{"origin":"retro","complete":false,"invocation_count":3,"unbilled_count":1,"incomplete":false,"totals":{"total_tokens":5,"input_tokens":4,"output_tokens":1,"cache_read_tokens":0,"cache_write_tokens":0,"reasoning_tokens":null,"request_count":1,"spend":null,"spend_estimated":false}}]
    ));
    defer session.deinit(alloc);
    try std.testing.expectEqual(Scope.session, session.scope);
    try std.testing.expectEqual(@as(u64, 4), session.session_activity.?.lines_removed);
    try std.testing.expect(!session.session_activity.?.wall_duration_complete);
    const retro = session.origins.get(.retro);
    try std.testing.expectEqual(@as(u64, 3), retro.invocation_count);
    try std.testing.expect(!retro.incomplete and !retro.costComplete());

    var unknown = try parse_fixture(alloc,
        \\{"kind":"usage","period":"24h","snapshot_time_ms":1,"window_start_ms":0,"coverage":{"status":"not_started","started_at_ms":null},"completeness":"incomplete","totals":null,"models":[]}
    );
    defer unknown.deinit(alloc);
    try std.testing.expect(unknown.totals == null and unknown.coverage_started_at_ms == null);

    for ([_][]const u8{
        "[]",
        \\{"kind":"stats","period":"24h"}
        ,
        fixture("1y", "", ""),
        fixture("30d", "{\"model\":\"a\"}", ""),
        fixture("30d", "{\"model\":\"a\",\"totals\":{\"total_tokens\":-1}}", ""),
        fixture("30d", "", ",\"origins\":[{\"origin\":\"nobody\",\"complete\":true,\"totals\":{}}]"),
        fixture("30d", "", ",\"session_activity\":{\"api_duration_complete\":1}"),
    }) |json| {
        try std.testing.expectError(error.InvalidUsageSnapshot, parse_fixture(alloc, json));
    }
}

const FakeApp = struct {
    const catalogs_mod = @import("daemon_catalogs.zig");
    alloc: Allocator,
    locale: @import("../core/i18n/i18n.zig").Locale = .en,
    shell: struct {
        layout: @import("../core/shared/types.zig").Layout = .{ .rows = 36, .cols = 120, .content_bottom = 0, .divider_top_row = 0, .input_row = 0, .divider_bottom_row = 0, .hint_row = 0 },
        render_requests: @import("render_request.zig").RenderRequestState = .{},
    } = .{},
    input_runtime: @import("../core/input/runtime.zig").Runtime = .{},
    surfaces: struct {
        catalogs: catalogs_mod.State = .{},
        composer: ?@import("../core/input/composer_stash.zig").State = null,
        deferred_draft: ?std.json.Parsed(Value) = null,
    } = .{},
    draft_dirty: bool = false,
    draft_inflight: ?u64 = null,
    submit_inflight: ?u64 = null,
    next_id: u64 = 0,
    scopes: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *FakeApp) void {
        self.surfaces.catalogs.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.scopes.deinit(self.alloc);
    }

    pub fn send(self: *FakeApp, method: []const u8, params: anytype) !u64 {
        try std.testing.expectEqualStrings("_reirin/usage/get", method);
        try std.testing.expectEqualStrings("session-1", params.session_id.?);
        try self.scopes.append(self.alloc, params.scope);
        self.next_id += 1;
        return self.next_id;
    }
    pub fn session_id(_: *const FakeApp) ?[]const u8 {
        return "session-1";
    }
    pub fn install_draft(_: *FakeApp, _: Value) !void {}

    fn menu(self: *FakeApp) *usage_menu.State {
        return &self.surfaces.catalogs.usage.menu;
    }
    fn last_scope(self: *const FakeApp) []const u8 {
        return self.scopes.items[self.scopes.items.len - 1];
    }
    fn respond(self: *FakeApp, id: u64, json: []const u8) !bool {
        const parsed = try std.json.parseFromSlice(Value, self.alloc, json, .{});
        defer parsed.deinit();
        return Runtime(FakeApp).apply_response(self, id, parsed.value);
    }
    fn fail(self: *FakeApp, id: u64) !bool {
        return Runtime(FakeApp).apply_request_failed(self, id);
    }
    fn key(self: *FakeApp, byte: u8) !void {
        try std.testing.expect(try Runtime(FakeApp).route_input(self, .{ .raw = .{ .byte = byte } }));
    }
    fn action(self: *FakeApp, value: input_action.Action) !void {
        try std.testing.expect(try Runtime(FakeApp).route_input(self, .{ .action = .{ .action = value } }));
    }
};

test "usage dashboard selects, expands, and keeps the previous snapshot when a refresh fails" {
    var app: FakeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try std.testing.expect(!try Runtime(FakeApp).open(&app, "usage_extra"));
    try std.testing.expect(try Runtime(FakeApp).open(&app, "usage"));
    try std.testing.expect(app.menu().active and app.menu().snapshot == null);
    try std.testing.expectEqualStrings("days_30", app.last_scope());
    try std.testing.expect(try app.respond(app.next_id, comptime fixture("30d", model_json("provider/a") ++ "," ++ model_json("provider/b"), "")));
    try std.testing.expectEqual(@as(usize, 2), app.menu().snapshot.?.models.len);

    try app.action(.cursor_down);
    try app.key('\r');
    try std.testing.expectEqual(@as(?usize, 1), app.menu().expanded_model);
    try app.key(11);
    try app.key(10);
    try std.testing.expectEqual(@as(usize, 1), app.menu().selected_model);

    // A refresh keeps the selected and expanded model by name.
    try app.key('r');
    try std.testing.expectEqualStrings("days_30", app.last_scope());
    try std.testing.expect(app.menu().snapshot != null);
    try std.testing.expect(try app.respond(app.next_id, comptime fixture("30d", model_json("provider/b") ++ "," ++ model_json("provider/a"), "")));
    try std.testing.expectEqual(@as(usize, 0), app.menu().selected_model);
    try std.testing.expectEqual(@as(?usize, 0), app.menu().expanded_model);

    try app.key('R');
    try std.testing.expect(try app.fail(app.next_id));
    try std.testing.expect(app.menu().refresh_error != null);
    try std.testing.expectEqualStrings("provider/b", app.menu().snapshot.?.models[0].model);

    // Non-ASCII input never reaches the hidden composer.
    try app.key(0xe3);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "usage dashboard scope keys load each scope and claim superseded replies" {
    var app: FakeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    _ = try Runtime(FakeApp).open(&app, "usage");
    try std.testing.expect(try app.fail(app.next_id));
    try std.testing.expect(app.menu().snapshot == null and app.menu().refresh_error != null);

    try app.key('\t');
    try std.testing.expectEqualStrings("days_7", app.last_scope());
    try std.testing.expect(app.menu().refresh_error == null);
    try std.testing.expect(try app.fail(app.next_id));
    try app.action(.cursor_left);
    try std.testing.expectEqualStrings("hours_24", app.last_scope());
    const superseded = app.next_id;
    try app.action(.cursor_left);
    try std.testing.expectEqualStrings("session", app.last_scope());
    try std.testing.expectEqual(Scope.session, app.menu().navigationScope());
    // The superseded 24-hour reply is claimed without replacing Session.
    try std.testing.expect(try app.respond(superseded, fixture("24h", "", "")));
    try std.testing.expect(app.menu().snapshot == null);
    try std.testing.expect(try app.respond(app.next_id, fixture("session", "",
        \\,"session_activity":{"api_duration_complete":true,"wall_duration_complete":true,"code_complete":true,"api_duration_ms":1,"wall_duration_ms":2,"lines_added":0,"lines_removed":0}
    )));
    try std.testing.expectEqual(Scope.session, app.menu().scope());
    try std.testing.expect(app.menu().snapshot.?.session_activity != null);
    // Left stops at Session; Shift+Tab and Right walk back.
    const sent = app.scopes.items.len;
    try app.action(.cursor_left);
    try std.testing.expectEqual(sent, app.scopes.items.len);
    try app.action(.toggle_permission_mode);
    try std.testing.expectEqualStrings("hours_24", app.last_scope());
    try app.action(.cursor_right);
    try std.testing.expectEqualStrings("days_7", app.last_scope());
    // A reply for another scope is a failed refresh, never a mislabeled tab.
    try std.testing.expect(try app.respond(app.next_id, fixture("30d", "", "")));
    try std.testing.expect(app.menu().snapshot == null and app.menu().refresh_error != null);
    try std.testing.expectEqual(Scope.days_7, app.menu().navigationScope());

    try app.key('\t');
    const pending = app.next_id;
    try app.action(.escape);
    try std.testing.expect(!app.surfaces.catalogs.active());
    try std.testing.expect(try app.fail(pending));
    try std.testing.expect(!try app.fail(pending));
    try std.testing.expect(!try Runtime(FakeApp).route_input(&app, .{ .raw = .{ .byte = '\t' } }));
}
