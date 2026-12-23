//! Inline `/workspace` manager over the host `WorkspaceSnapshot`. The host owns
//! every directory and mutation; bare `/workspace` answers through the command
//! FIFO with the canonical snapshot, which this surface adopts to open main's
//! compact footer panel. Navigation is client-local (`workspace_menu.State`);
//! Enter never mutates anything itself. It hands the composer the existing
//! `/workspace add `, `/workspace remove PATH`, or `/workspace clear` command,
//! with the slash completion for that text dismissed until its trigger changes.
const std = @import("std");
const input_action = @import("../core/input/input_action.zig");
const input_reset = @import("../core/input/input_reset.zig");
const composer_stash = @import("../core/input/composer_stash.zig");
const input_limits = @import("../core/input/paste_framing.zig").default_input_limits;
const workspace_access = @import("../core/workspace/workspace_access.zig");
const workspace_menu = @import("../core/workspace/workspace_menu.zig");
const render_input = @import("footer/render_input.zig");
const selection_motion = @import("footer/selection_motion.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const State = struct {
    menu: workspace_menu.State = .{},
    /// Owned host primary directory from the adopted snapshot.
    primary_directory: []u8 = &.{},
    /// Owned entries; `saved_sources` stays empty (the host keeps them).
    access: workspace_access.WorkspaceAccess = .{},

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.access.deinit(alloc);
        if (self.primary_directory.len > 0) alloc.free(self.primary_directory);
        self.* = .{};
    }

    pub fn active(self: *const State) bool {
        return self.menu.active;
    }

    /// The manager is always a compact footer panel, never a catalog screen.
    pub fn compact(self: *const State) bool {
        return self.menu.active;
    }
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const Catalogs = @import("daemon_catalogs.zig").Runtime(App);

        fn state(app: *App) *State {
            return &app.surfaces.catalogs.workspace;
        }

        /// Claims the structured outcome of bare `/workspace` and opens the
        /// manager over it. Every other line, outcome, and malformed snapshot
        /// falls through to the ordinary command presentation.
        pub fn apply_command_result(app: *App, line: []const u8, result: Value) !bool {
            if (!is_bare_workspace(line)) return false;
            if (!std.mem.eql(u8, string(field(result, "kind")) orelse "", "snapshot")) return false;
            if (!std.mem.eql(u8, string(field(result, "snapshot_type")) orelse "", "workspace")) return false;
            var next: State = .{};
            errdefer next.deinit(app.alloc);
            if (!try parse_snapshot(app.alloc, field(result, "snapshot") orelse return false, &next)) return false;
            if (app.surfaces.catalogs.active()) try Catalogs.close(app);
            // Like main, the manager opens over an empty composer; a draft
            // typed while the command was queued returns on Escape.
            if (app.surfaces.composer == null) {
                app.surfaces.composer = composer_stash.State.capture(app.input_runtime.composerStashView());
            }
            const s = state(app);
            s.deinit(app.alloc);
            s.* = next;
            s.menu.open();
            Catalogs.changed(app);
            return true;
        }

        /// Main's compact-menu keys: Up/Down (and Ctrl-J/Ctrl-K) move between
        /// actions, Enter hands off the selected command, Escape and Ctrl-C
        /// close. Every other key and paste byte is consumed.
        pub fn route_input(app: *App, event: input_action.TerminalInputEvent) !bool {
            const s = state(app);
            if (!s.active()) return false;
            const entries = s.access.entries;
            const before = s.menu.selectedRow(entries);
            switch (event) {
                .paste_byte => return true,
                .raw => |raw| switch (raw.byte) {
                    3 => {
                        try Catalogs.close(app);
                        return true;
                    },
                    '\r' => {
                        try hand_off(app);
                        return true;
                    },
                    10 => _ = s.menu.move(1, entries),
                    11 => _ = s.menu.move(-1, entries),
                    0x80...0xff => input_reset.resetPendingTextScalarWithTrace(&app.input_runtime.text_scalar, "compact_command_menu_active"),
                    else => return true,
                },
                .action => |decoded| switch (decoded.action) {
                    .escape => {
                        try Catalogs.close(app);
                        return true;
                    },
                    .cursor_up, .history_up => _ = s.menu.move(-1, entries),
                    .cursor_down, .history_down => _ = s.menu.move(1, entries),
                    else => return true,
                },
            }
            if (s.menu.selectedRow(entries) != before) selection_motion.queueMove(&app.shell.render_requests, .workspace);
            Catalogs.changed(app);
            return true;
        }

        pub fn fill_footer(app: *App, ctx: *render_input.RenderContext) void {
            const s = state(app);
            if (!s.active()) return;
            ctx.workspace_menu = render_input.workspaceMenuProjection(&s.menu, s.primary_directory, &s.access);
        }

        /// Writes the selected existing command into the restored composer,
        /// as main's `prepareWorkspaceMenuCommand`: Add leaves `/workspace add `
        /// for the path, without the synthetic `add` completion row.
        fn hand_off(app: *App) !void {
            const s = state(app);
            const entries = s.access.entries;
            const action = s.menu.selectedAction(entries) orelse return;
            var command: std.Io.Writer.Allocating = .init(app.alloc);
            defer command.deinit();
            switch (action) {
                .add => try command.writer.writeAll("/workspace add "),
                .remove => |index| try command.writer.print("/workspace remove {s}", .{entries[index].path}),
                .clear => try command.writer.writeAll("/workspace clear"),
            }
            const text = command.written();
            if (text.len > input_limits.composer_bytes) return;
            // Staged before closing so a failed allocation keeps the manager.
            var prepared = try app.input_runtime.textReplacementState().prepare(app.alloc, text);
            defer prepared.deinit(app.alloc);
            try Catalogs.close(app);
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            app.input_runtime.textReplacementState().commit(app.alloc, &prepared);
            // Only this trigger's completion is dismissed; the input loop's
            // post-edit pass publishes the shared draft exactly once.
            app.input_runtime.picker.dismissInlinePicker(.slash);
        }
    };
}

/// Bare `/workspace` only; `list`, mutations, and `--json` keep their
/// ordinary transcript output, as in main.
fn is_bare_workspace(line: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
    const head = words.next() orelse return false;
    return std.mem.eql(u8, head, "/workspace") and words.next() == null;
}

/// Rebuilds a canonical `WorkspaceSnapshot.renderJson` list snapshot into an
/// empty `out`. Validation precedes every allocation, so false (another
/// action or a malformed snapshot) leaves `out` untouched.
fn parse_snapshot(alloc: Allocator, snapshot: Value, out: *State) !bool {
    if (!std.mem.eql(u8, string(field(snapshot, "kind")) orelse "", "workspace")) return false;
    if (!std.mem.eql(u8, string(field(snapshot, "action")) orelse "", "list")) return false;
    const primary = string(field(snapshot, "primary_directory")) orelse return false;
    const suppressed = boolean(field(snapshot, "saved_suppressed")) orelse return false;
    const list = field(snapshot, "additional_directories") orelse return false;
    if (list != .array) return false;
    for (list.array.items) |item| {
        _ = string(field(item, "path")) orelse return false;
        inline for (.{ "saved", "command_line", "available", "active" }) |name| {
            _ = boolean(field(item, name)) orelse return false;
        }
    }
    out.primary_directory = try alloc.dupe(u8, primary);
    out.access.saved_suppressed = suppressed;
    if (list.array.items.len == 0) return true;
    const entries = try alloc.alloc(workspace_access.Entry, list.array.items.len);
    var filled: usize = 0;
    errdefer {
        for (entries[0..filled]) |entry| alloc.free(entry.path);
        alloc.free(entries);
    }
    for (list.array.items, entries) |item, *entry| {
        entry.* = .{
            .path = try alloc.dupe(u8, string(field(item, "path")).?),
            .saved = boolean(field(item, "saved")).?,
            .command_line = boolean(field(item, "command_line")).?,
            .available = boolean(field(item, "available")).?,
            .active = boolean(field(item, "active")).?,
        };
        filled += 1;
    }
    out.access.entries = entries;
    return true;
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

fn boolean(value: ?Value) ?bool {
    const present = value orelse return null;
    return if (present == .bool) present.bool else null;
}

// ---------------------------------------------------------------------------

const FakeApp = struct {
    const catalogs = @import("daemon_catalogs.zig");
    alloc: Allocator,
    locale: @import("../core/i18n/i18n.zig").Locale = .en,
    shell: struct {
        render_requests: @import("render_request.zig").RenderRequestState = .{},
    } = .{},
    input_runtime: @import("../core/input/runtime.zig").Runtime = .{},
    surfaces: struct {
        catalogs: catalogs.State = .{},
        composer: ?composer_stash.State = null,
        deferred_draft: ?std.json.Parsed(Value) = null,
    } = .{},
    draft_dirty: bool = false,
    draft_inflight: ?u64 = null,
    submit_inflight: ?u64 = null,

    fn deinit(self: *FakeApp) void {
        self.surfaces.catalogs.deinit(self.alloc);
        if (self.surfaces.composer) |*saved| saved.deinit(self.alloc);
        if (self.surfaces.deferred_draft) |*draft| draft.deinit();
        self.input_runtime.deinit(self.alloc);
    }

    pub fn install_draft(self: *FakeApp, draft: Value) !void {
        try self.input_runtime.edit_state.setText(self.alloc, draft.object.get("text").?.string);
    }

    fn menu(self: *FakeApp) *State {
        return &self.surfaces.catalogs.workspace;
    }
    fn composer(self: *const FakeApp) []const u8 {
        return self.input_runtime.edit_state.input.items;
    }
    fn result(self: *FakeApp, line: []const u8, json: []const u8) !bool {
        const parsed = try std.json.parseFromSlice(Value, self.alloc, json, .{});
        defer parsed.deinit();
        return Runtime(FakeApp).apply_command_result(self, line, parsed.value);
    }
    fn key(self: *FakeApp, byte: u8) !void {
        try std.testing.expect(try Runtime(FakeApp).route_input(self, .{ .raw = .{ .byte = byte } }));
    }
    fn action(self: *FakeApp, value: input_action.Action) !void {
        try std.testing.expect(try Runtime(FakeApp).route_input(self, .{ .action = .{ .action = value } }));
    }
    fn footer(self: *FakeApp) render_input.WorkspaceMenuProjection {
        var ctx: render_input.RenderContext = .{ .stream = .{}, .has_api_key = true, .model = "", .input = &self.input_runtime };
        Runtime(FakeApp).fill_footer(self, &ctx);
        return ctx.workspace_menu;
    }
};

/// One saved entry, one launch-flag-only entry, then one saved entry.
const mixed_snapshot =
    \\{"kind":"snapshot","snapshot_type":"workspace","text":"Primary /w","snapshot":{"kind":"workspace","action":"list","changed":false,"primary_directory":"/w","saved_suppressed":false,"limit":16,"additional_directories":[
    \\{"path":"/shared","saved":true,"command_line":false,"available":true,"active":true},
    \\{"path":"/flag","saved":false,"command_line":true,"available":true,"active":true},
    \\{"path":"/gone dir","saved":true,"command_line":false,"available":false,"active":false}]}}
;

test "workspace manager adopts the canonical host snapshot only for bare /workspace" {
    const alloc = std.testing.allocator;
    const output_contracts = @import("../core/output/output_contracts.zig");
    var path = "/tmp/shared".*;
    var entries = [_]workspace_access.Entry{.{ .path = &path, .saved = true, .command_line = false, .available = true, .active = true }};
    const snapshot_json = try (output_contracts.WorkspaceSnapshot{
        .primary_directory = "/tmp/project",
        .saved_suppressed = true,
        .additional_directories = &entries,
    }).renderJson(alloc);
    defer alloc.free(snapshot_json);
    const json = try std.fmt.allocPrint(alloc, "{{\"kind\":\"snapshot\",\"snapshot_type\":\"workspace\",\"snapshot\":{s},\"text\":\"body\"}}", .{snapshot_json});
    defer alloc.free(json);

    var app: FakeApp = .{ .alloc = alloc };
    defer app.deinit();
    for ([_][]const u8{ "/workspace list", "/workspace add /tmp/x", "/workspace --json", "/status" }) |line| {
        try std.testing.expect(!try app.result(line, json));
    }
    for ([_][]const u8{
        \\{"kind":"text","text":"Workspace refresh rejected: denied"}
        ,
        \\{"kind":"snapshot","snapshot_type":"status","snapshot":{"kind":"workspace","action":"list"}}
        ,
        \\{"kind":"snapshot","snapshot_type":"workspace","snapshot":{"kind":"workspace","action":"add","primary_directory":"/w","saved_suppressed":false,"additional_directories":[]}}
        ,
        \\{"kind":"snapshot","snapshot_type":"workspace","snapshot":{"kind":"workspace","action":"list","primary_directory":"/w","saved_suppressed":false,"additional_directories":[{"path":"/a","saved":1}]}}
        ,
    }) |other| try std.testing.expect(!try app.result("/workspace", other));
    try std.testing.expect(!app.surfaces.catalogs.active());

    try std.testing.expect(try app.result("  /workspace ", json));
    try std.testing.expect(app.surfaces.catalogs.active() and app.surfaces.catalogs.compact());
    const projection = app.footer();
    try std.testing.expect(projection.active);
    try std.testing.expectEqual(@as(usize, 0), projection.selected_row);
    try std.testing.expectEqualStrings("/tmp/project", projection.primary_directory);
    try std.testing.expect(projection.saved_suppressed);
    try std.testing.expectEqual(@as(usize, 1), projection.entries.len);
    try std.testing.expectEqualStrings("/tmp/shared", projection.entries[0].path);
    try std.testing.expect(projection.entries[0].saved and projection.entries[0].active and !projection.entries[0].command_line);
}

test "workspace navigation skips launch-only rows and hands off existing commands" {
    const alloc = std.testing.allocator;
    var app: FakeApp = .{ .alloc = alloc };
    defer app.deinit();
    try std.testing.expect(try app.result("/workspace", mixed_snapshot));
    // Rows: Add, /shared, /flag, /gone dir, Clear; /flag is not an action.
    try app.action(.cursor_down);
    try std.testing.expectEqual(@as(usize, 1), app.footer().selected_row);
    try app.key(10);
    try std.testing.expectEqual(@as(usize, 3), app.footer().selected_row);
    try app.action(.history_down);
    try std.testing.expectEqual(@as(usize, 4), app.footer().selected_row);
    try app.key(11);
    try std.testing.expectEqual(@as(usize, 3), app.footer().selected_row);
    try app.key('\r');
    try std.testing.expect(!app.surfaces.catalogs.active());
    try std.testing.expectEqualStrings("/workspace remove /gone dir", app.composer());
    try std.testing.expect(app.input_runtime.picker.isInlinePickerSuppressed(.slash));
    try std.testing.expect(!try Runtime(FakeApp).route_input(&app, .{ .raw = .{ .byte = '\r' } }));

    // Up from Add wraps to Clear.
    app.input_runtime.inputResetState().clearCurrent(alloc);
    try std.testing.expect(try app.result("/workspace", mixed_snapshot));
    try app.action(.cursor_up);
    try std.testing.expectEqual(@as(usize, 4), app.footer().selected_row);
    try app.key('\r');
    try std.testing.expectEqualStrings("/workspace clear", app.composer());
}

test "workspace Add hands off without its synthetic completion until the trigger changes" {
    const alloc = std.testing.allocator;
    var app: FakeApp = .{ .alloc = alloc };
    defer app.deinit();
    // Without saved directories Add is the only action.
    try std.testing.expect(try app.result("/workspace",
        \\{"kind":"snapshot","snapshot_type":"workspace","snapshot":{"kind":"workspace","action":"list","changed":false,"primary_directory":"/w","saved_suppressed":false,"limit":16,"additional_directories":[{"path":"/flag","saved":false,"command_line":true,"available":true,"active":true}]}}
    ));
    try app.action(.cursor_down);
    try app.key(11);
    try std.testing.expectEqual(@as(usize, 0), app.footer().selected_row);
    try app.key('\r');
    try std.testing.expectEqualStrings("/workspace add ", app.composer());
    try std.testing.expect(app.input_runtime.picker.isInlinePickerSuppressed(.slash));
    // Ctrl-U empties the composer and ends the dismissal, so typing
    // `/workspace add ` again offers its completion row.
    try std.testing.expect(try app.input_runtime.killRingState(null).delete(alloc, .line_start));
    try std.testing.expectEqualStrings("", app.composer());
    try std.testing.expect(!app.input_runtime.picker.isInlinePickerSuppressed(.slash));
    _ = try app.input_runtime.replacementState(null).replaceSelectionOrInsertSliceBounded(alloc, "/workspace add ", input_limits.composer_bytes, .preserve);
    try std.testing.expect(!app.input_runtime.picker.isInlinePickerSuppressed(.slash));
}

test "workspace Escape and Ctrl-C restore the queued draft and ignore typing" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |ctrl_c| {
        var app: FakeApp = .{ .alloc = alloc };
        defer app.deinit();
        try app.input_runtime.edit_state.setText(alloc, "typed while queued");
        try std.testing.expect(try app.result("/workspace", mixed_snapshot));
        try std.testing.expectEqualStrings("", app.composer());
        try app.key('x');
        try app.key(0xe3);
        try std.testing.expect(try Runtime(FakeApp).route_input(&app, .{ .paste_byte = 'y' }));
        try app.action(.cursor_left);
        try std.testing.expectEqualStrings("", app.composer());
        try std.testing.expect(app.menu().active());
        if (ctrl_c) try app.key(3) else try app.action(.escape);
        try std.testing.expect(!app.surfaces.catalogs.active());
        try std.testing.expect(app.menu().access.entries.len == 0);
        try std.testing.expectEqualStrings("typed while queued", app.composer());
    }
}

test "workspace handoff adopts a deferred shared draft before writing the command" {
    const alloc = std.testing.allocator;
    var app: FakeApp = .{ .alloc = alloc };
    defer app.deinit();
    try std.testing.expect(try app.result("/workspace", mixed_snapshot));
    app.surfaces.deferred_draft = try std.json.parseFromSlice(Value, alloc, "{\"text\":\"other client\"}", .{ .allocate = .alloc_always });
    try app.action(.cursor_down);
    try app.key('\r');
    try std.testing.expect(app.surfaces.deferred_draft == null and app.surfaces.composer == null);
    try std.testing.expectEqualStrings("/workspace remove /shared", app.composer());
}
