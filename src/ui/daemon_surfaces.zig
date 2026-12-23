//! Daemon-client interactive surfaces: host interactions (permission,
//! question, secret, confirm, form, choice, device login, elicitation), the
//! command catalog overlays opened by `CommandOutcome.open`, and the read-only
//! crew fortress. Every product decision is answered through
//! `_reirin/interaction/respond|cancel`; nothing here executes local work.
const std = @import("std");
const input_action = @import("../core/input/input_action.zig");
const paste_framing = @import("../core/input/paste_framing.zig");
const composer_stash = @import("../core/input/composer_stash.zig");
const approval_prompt = @import("../core/permissions/approval_prompt.zig");
const approval_decision = @import("../core/permissions/approval_decision.zig");
const permission_request = @import("../core/permissions/permission_request.zig");
const question_prompt = @import("../core/agent/question_prompt.zig");
const types = @import("../core/shared/types.zig");
const io_mod = @import("../core/shared/io.zig");
const i18n = @import("../core/i18n/i18n.zig");
const display_width = @import("../core/shared/display_width.zig");
const localized_text = @import("../core/i18n/localized_text.zig");
const crew_model = @import("../core/crew/model.zig");
const crew_rules = @import("../core/crew/rules.zig");
const crew_memorial = @import("../core/crew/memorial.zig");
const app_lifecycle = @import("../core/app/app_lifecycle.zig");
const render_input = @import("footer/render_input.zig");
const question_freeform_layout = @import("footer/question_freeform_layout.zig");
const interaction_state = @import("footer/interaction_state.zig");
const crew_view = @import("crew_view.zig");
const motion = @import("motion.zig");
const render_request = @import("render_request.zig");
const ui_render = @import("render.zig");
const catalogs_mod = @import("daemon_catalogs.zig");
const sessions_mod = @import("daemon_catalog_sessions.zig");
const extras_mod = @import("daemon_catalog_mcp_skills.zig");
const ui_visual = @import("visual/root.zig");
const visual_draw = @import("visual/draw.zig");
const shared_theme = @import("../core/shared/theme.zig");
const record_tape = @import("../core/workspace/record_tape.zig");
const blob_fetch = @import("../client/blob_fetch.zig");
const telemetry = @import("../core/telemetry/telemetry.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const OwnedValue = std.json.Parsed(Value);

/// Decision text editors are bounded like the old prompt surfaces.
const decision_input_limit: usize = 4096;
const InsertResult = question_prompt.FreeformInsertResult;
const cemetery_limit: usize = 64;
/// Ctrl+T opens the visual viewer from the composer and closes it again;
/// Ctrl+G already toggles progress panel focus.
pub const visual_toggle_byte: u8 = 20;

// ---------------------------------------------------------------------------
// Interactions

pub const InteractionKind = enum { permission, question, secret, confirm, form, choice, elicitation };

/// How the active interaction is projected onto the existing prompt engines.
const Presentation = enum {
    /// Canonical once/always/deny (or confirmation once/deny) choices use the
    /// approval panel byte-for-byte.
    approval,
    /// Every other decision is a question batch with semantic entries.
    question,
};

/// Wire meaning of one question-prompt entry.
const EntryRole = union(enum) {
    /// `question.questions[index]`.
    question: QuestionEntry,
    /// Dynamic permission choice list; option index maps to `choices[index]`.
    permission,
    secret,
    confirm_choice,
    confirm_typed,
    form_field: FormField,
    form_action,
    choice: ChoiceEntry,
    elicitation_field: FormField,
    elicitation_action,
};

const QuestionEntry = struct {
    index: usize,
    multi: bool,
    allow_other: bool,
    option_count: usize,
};

const ChoiceEntry = struct {
    multi: bool,
    option_count: usize,
};

pub const FieldType = enum { text, password, select, bool, number };

const FormField = struct {
    index: usize,
    kind: FieldType,
    option_count: usize,
};

const Interaction = struct {
    owned: OwnedValue,
    id: []const u8,
    kind: InteractionKind,
    presentation: Presentation,
    roles: std.ArrayList(EntryRole) = .empty,
    /// Multi-select state per entry, indexed by option.
    toggles: std.ArrayList(std.ArrayList(bool)) = .empty,
    /// Request id of an outstanding respond or cancel.
    inflight: ?u64 = null,
    inflight_cancel: bool = false,
    retain_form_draft: bool = false,
    review_request: ?u64 = null,
    review_requested: bool = false,
    review: ?*MaterializedReview = null,

    fn value(self: *const Interaction) Value {
        return self.owned.value;
    }

    fn deinit(self: *Interaction, alloc: Allocator) void {
        for (self.toggles.items) |*row| row.deinit(alloc);
        self.toggles.deinit(alloc);
        self.roles.deinit(alloc);
        if (self.review) |review| review.destroy(alloc);
        self.owned.deinit();
    }
};

const RetainedFormDraft = struct {
    interaction: Interaction,
    prompt: question_prompt.QuestionPrompt,

    fn deinit(self: *RetainedFormDraft, alloc: Allocator) void {
        self.prompt.deinit(alloc);
        self.interaction.deinit(alloc);
    }
};

const MaterializedReview = struct {
    arena: std.heap.ArenaAllocator,
    review: @import("../core/output/diff.zig").FileReview,

    fn create(alloc: Allocator, value: Value) !*MaterializedReview {
        const diff = @import("../core/output/diff.zig");
        const source = array(field(value, "lines")) orelse return error.InvalidFileReview;
        const additions = unsigned(field(value, "additions")) orelse return error.InvalidFileReview;
        const deletions = unsigned(field(value, "deletions")) orelse return error.InvalidFileReview;
        const self = try alloc.create(MaterializedReview);
        errdefer alloc.destroy(self);
        self.arena = .init(alloc);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const lines = try a.alloc(diff.ReviewLine, source.len);
        for (source, lines) |row, *line| line.* = .{
            .op = enum_field(diff.PreviewOp, row, "op") orelse return error.InvalidFileReview,
            .old_line = if (unsigned(field(row, "old_line"))) |number| std.math.cast(u32, number) orelse return error.InvalidFileReview else null,
            .new_line = if (unsigned(field(row, "new_line"))) |number| std.math.cast(u32, number) orelse return error.InvalidFileReview else null,
            .text = try a.dupe(u8, string(field(row, "text")) orelse return error.InvalidFileReview),
            .elision_count = @intCast(unsigned(field(row, "elision_count")) orelse 0),
        };
        self.review = .{ .mode = .{ .projected = lines }, .additions = @intCast(additions), .deletions = @intCast(deletions) };
        return self;
    }

    fn destroy(self: *MaterializedReview, alloc: Allocator) void {
        self.arena.deinit();
        alloc.destroy(self);
    }
};

/// Versioned host presentation, independent of execution and decision routing.
const PermissionPresentation = struct {
    version: u32,
    request_id: u64 = 0,
    label: []const u8,
    root_request: ?[]const u8 = null,
    child_work: ?permission_request.ChildWork = null,
    explanation: ?[]const u8 = null,
    tool_arguments_preview: ?[]const u8 = null,
    command: ?[]const u8 = null,
    file: ?struct {
        kind: @FieldType(permission_request.FileApprovalRequest, "kind"),
        intent: permission_request.FileApprovalIntent,
        preview: @FieldType(permission_request.FileApprovalRequest, "preview"),
        scope: struct { kind: enum { workspace_files, external_tree }, tail: ?[]const u8 = null },
    } = null,
    desktop: ?permission_request.DesktopApprovalRequest = null,
    amendment_allowed: bool,
    confirmation_only: bool,
};

/// The arena owns parsed arrays until ApprovalPrompt clones the request.
fn apply_permission_presentation(a: Allocator, value: Value, request: *permission_request.PermissionRequest) !void {
    const presentation = field(value, "presentation") orelse return;
    const version = field(presentation, "version") orelse return;
    if (version != .integer or version.integer != 1) return;
    const parsed = try std.json.parseFromValue(PermissionPresentation, a, presentation, .{ .ignore_unknown_fields = true });
    const typed = parsed.value;
    request.id = typed.request_id;
    request.label = typed.label;
    request.root_request = typed.root_request;
    request.child_work = typed.child_work;
    request.explanation = typed.explanation;
    request.tool_arguments_preview = typed.tool_arguments_preview;
    request.command = typed.command;
    request.desktop = typed.desktop;
    request.amendment_allowed = typed.amendment_allowed;
    request.confirmation_only = typed.confirmation_only;
    if (typed.file) |file| request.file = .{
        .kind = file.kind,
        .intent = file.intent,
        .preview = file.preview,
        .scope = switch (file.scope.kind) {
            .workspace_files => .workspace_files,
            .external_tree => .{ .external_tree = file.scope.tail orelse return error.InvalidPermissionPresentation },
        },
    };
}

test "permission presentation preserves typed command and provenance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSlice(Value, a,
        \\{"presentation":{"version":1,"request_id":11,"label":"shell.run touch marker","command":"touch marker","root_request":"Update protected file","child_work":{"request_id":"req","child_id":"child","work_id":"work"},"explanation":"Needs approval","tool_arguments_preview":"arguments","desktop":{"access":"input","grant_target":"machine/editor"},"amendment_allowed":false,"confirmation_only":true}}
    , .{});
    var request: permission_request.PermissionRequest = .{ .id = 5, .root_turn_id = 7, .label = "generic" };
    try apply_permission_presentation(a, parsed.value, &request);
    var owned = try permission_request.OwnedPermissionRequest.dupe(std.testing.allocator, request);
    defer owned.deinit(std.testing.allocator);
    const view = owned.view();
    try std.testing.expectEqual(@as(u64, 11), view.id);
    try std.testing.expectEqualStrings("touch marker", view.command.?);
    try std.testing.expectEqualStrings("Update protected file", view.root_request.?);
    try std.testing.expectEqualStrings("child", view.child_work.?.child_id);
    try std.testing.expectEqualStrings("machine/editor", view.desktop.?.grant_target);
    try std.testing.expectEqual(@as(u64, 7), view.root_turn_id);
    try std.testing.expect(!view.amendment_allowed);
    try std.testing.expect(view.confirmation_only);
}

test "permission presentation preserves file review preview and scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSlice(Value, a,
        \\{"presentation":{"version":1,"label":"write_file notes.txt","file":{"kind":"write","intent":"mutation","preview":{"path":"notes.txt","path_basename_start":0,"path_source_truncated":false,"lines":[{"op":"addition","old_line":null,"new_line":1,"text":"new text"}],"additions":1,"deletions":0,"truncated":false},"scope":{"kind":"external_tree","tail":"project"}},"amendment_allowed":true,"confirmation_only":false}}
    , .{});
    var request: permission_request.PermissionRequest = .{ .label = "generic" };
    try apply_permission_presentation(a, parsed.value, &request);
    var owned = try permission_request.OwnedPermissionRequest.dupe(std.testing.allocator, request);
    defer owned.deinit(std.testing.allocator);
    const file = owned.view().file.?;
    try std.testing.expectEqualStrings("notes.txt", file.preview.path);
    try std.testing.expectEqualStrings("new text", file.preview.lines[0].text);
    try std.testing.expectEqualStrings("project", file.scope.external_tree);
    try std.testing.expectEqual(@as(usize, 1), file.preview.additions);
}

test "permission presentation unknown version retains generic projection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSlice(Value, a, "{\"presentation\":{\"version\":2}}", .{});
    var request: permission_request.PermissionRequest = .{ .label = "generic" };
    try apply_permission_presentation(a, parsed.value, &request);
    try std.testing.expectEqualStrings("generic", request.label);
    try std.testing.expectEqual(@as(?[]const u8, null), request.command);
}

test "materialized permission review owns every row beyond the bounded preview" {
    const alloc = std.testing.allocator;
    const diff = @import("../core/output/diff.zig");
    var rows: [90]diff.ReviewLine = undefined;
    for (&rows, 0..) |*row, index| row.* = .{ .op = .addition, .new_line = @intCast(index + 1), .text = "review line" };
    const json = try std.json.Stringify.valueAlloc(alloc, .{ .lines = &rows, .additions = 90, .deletions = 0 }, .{});
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(Value, alloc, json, .{ .allocate = .alloc_always });
    const review = MaterializedReview.create(alloc, parsed.value) catch |err| {
        parsed.deinit();
        return err;
    };
    parsed.deinit();
    defer review.destroy(alloc);
    try std.testing.expectEqual(@as(usize, 90), review.review.rowCount());
    const tail = try review.review.viewport(alloc, 88, 10);
    defer tail.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), tail.lines.len);
    try std.testing.expectEqual(@as(?u32, 90), tail.lines[1].new_line);
    try std.testing.expectEqualStrings("review line", tail.lines[1].text);
}

test "permission response omits absent feedback and preserves an amendment" {
    const FakeApp = struct {
        alloc: Allocator,
        locale: i18n.Locale = .en,
        surfaces: State = .{},
        shell: struct { render_requests: render_request.RenderRequestState = .{} } = .{},
        sent: ?[]u8 = null,

        fn session_id(_: *@This()) ?[]const u8 {
            return "session";
        }

        fn send(self: *@This(), method: []const u8, params: anytype) anyerror!u64 {
            try std.testing.expectEqualStrings("_reirin/interaction/respond", method);
            self.sent = try std.json.Stringify.valueAlloc(self.alloc, params, .{});
            return 7;
        }

        fn notice(_: *@This(), _: []const u8, _: []const u8) !void {}
    };
    const alloc = std.testing.allocator;
    var app: FakeApp = .{ .alloc = alloc };
    defer app.surfaces.deinit(alloc);
    const owned = try std.json.parseFromSlice(Value, alloc, "{\"interaction_id\":\"permission\"}", .{});
    app.surfaces.interaction = .{ .owned = owned, .id = "permission", .kind = .permission, .presentation = .approval };
    for ([_][]const u8{ "", "Use the exact command, then report." }) |draft| {
        try Runtime(FakeApp).respond_permission_choice(&app, "once", draft);
        const json = app.sent.?;
        defer alloc.free(json);
        const parsed = try std.json.parseFromSlice(Value, alloc, json, .{});
        defer parsed.deinit();
        const value = field(parsed.value, "value").?;
        try std.testing.expectEqualStrings("once", string(field(value, "choice_id")).?);
        if (draft.len == 0) {
            try std.testing.expect(!value.object.contains("feedback"));
        } else {
            try std.testing.expectEqualStrings(draft, string(field(value, "feedback")).?);
        }
    }
}

test "rule confirm with a presentation uses the confirmation-only approval panel" {
    const FakeApp = struct {
        alloc: Allocator,
        locale: i18n.Locale = .en,
        surfaces: State = .{},
        shell: struct {
            render_requests: render_request.RenderRequestState = .{},
            layout: types.Layout = .{ .rows = 20, .cols = 64, .content_bottom = 16, .divider_top_row = 17, .input_row = 18, .divider_bottom_row = 19, .hint_row = 20 },
            terminal_dimensions_invalid: bool = false,
            pending_resize_observation: ?u8 = null,
        } = .{},
        sent: ?[]u8 = null,

        fn session_id(_: *@This()) ?[]const u8 {
            return "session";
        }

        fn send(self: *@This(), method: []const u8, params: anytype) anyerror!u64 {
            try std.testing.expectEqualStrings("_reirin/interaction/respond", method);
            self.sent = try std.json.Stringify.valueAlloc(self.alloc, params, .{});
            return 7;
        }

        fn notice(_: *@This(), _: []const u8, _: []const u8) !void {}

        // Rule confirms carry no file; affirmative file paths fail if reached.
        fn admit_resize(_: *@This()) bool {
            @panic("unexpected file approval");
        }

        fn claimApprovalAffirmative(_: *@This()) bool {
            @panic("unexpected file approval");
        }

        fn releaseApprovalAffirmative(_: *@This()) void {}
    };
    const Surfaces = Runtime(FakeApp);
    const confirm_with_presentation =
        \\{"interaction_id":"rule","kind":"confirm","prompt":"Confirm revocation.","detail":"touch x","confirm_label":"Revoke saved-session permission rule","danger":true,
        \\"presentation":{"version":1,"label":"Revoke saved-session permission rule","explanation":"Confirm revocation.","command":"touch x","amendment_allowed":false,"confirmation_only":true}}
    ;
    const alloc = std.testing.allocator;
    const plain = try std.json.parseFromSlice(Value, alloc, "{\"kind\":\"confirm\",\"prompt\":\"Continue?\",\"confirm_label\":\"Continue\",\"danger\":false}", .{});
    defer plain.deinit();
    try std.testing.expect(Surfaces.approval_shape(.confirm, plain.value) == null);

    for ([_]bool{ true, false }) |accept| {
        var app: FakeApp = .{ .alloc = alloc };
        defer app.surfaces.deinit(alloc);
        const owned = try std.json.parseFromSlice(Value, alloc, confirm_with_presentation, .{});
        const shape = Surfaces.approval_shape(.confirm, owned.value).?;
        try std.testing.expect(shape.confirmation_only);
        app.surfaces.interaction = .{ .owned = owned, .id = "rule", .kind = .confirm, .presentation = .approval };
        try Surfaces.sync_approval(&app, &app.surfaces.interaction.?);
        const request = app.surfaces.approval_prompt.request.?;
        try std.testing.expect(request.confirmation_only);
        try std.testing.expect(!request.amendment_allowed);
        try std.testing.expectEqualStrings("Revoke saved-session permission rule", request.label);

        try Surfaces.submit_permission(&app, if (accept) .once else .deny);
        const json = app.sent.?;
        defer alloc.free(json);
        const parsed = try std.json.parseFromSlice(Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(accept, boolean(field(field(parsed.value, "value").?, "confirmed")).?);
    }
}

test "form last field Enter submits and Back is not an extra question" {
    const FakeApp = struct {
        alloc: Allocator,
        locale: i18n.Locale = .en,
        surfaces: State = .{},
        shell: struct { render_requests: render_request.RenderRequestState = .{}, layout: types.Layout = .{ .rows = 20, .cols = 64, .content_bottom = 16, .divider_top_row = 17, .input_row = 18, .divider_bottom_row = 19, .hint_row = 20 } } = .{},
        sent: ?[]u8 = null,
        notices: usize = 0,

        fn session_id(_: *@This()) ?[]const u8 {
            return "session";
        }

        fn send(self: *@This(), method: []const u8, params: anytype) anyerror!u64 {
            try std.testing.expectEqualStrings("_reirin/interaction/respond", method);
            try std.testing.expect(self.sent == null);
            self.sent = try std.json.Stringify.valueAlloc(self.alloc, params, .{});
            return 7;
        }

        fn notice(self: *@This(), _: []const u8, _: []const u8) !void {
            self.notices += 1;
        }
    };
    const alloc = std.testing.allocator;
    const Surfaces = Runtime(FakeApp);
    for ([_]enum { submit, back, empty }{ .submit, .back, .empty }) |scenario| {
        var app: FakeApp = .{ .alloc = alloc };
        defer app.surfaces.deinit(alloc);
        defer if (app.sent) |json| alloc.free(json);
        const payload = if (scenario == .empty)
            "{\"interaction_id\":\"form\",\"kind\":\"form\",\"title\":\"Empty form\",\"fields\":[],\"submit_label\":\"Submit\"}"
        else
            "{\"interaction_id\":\"form\",\"kind\":\"form\",\"title\":\"Add provider\",\"fields\":[{\"id\":\"name\",\"label\":\"Name\",\"type\":\"text\",\"required\":true}],\"actions\":[{\"id\":\"next\",\"label\":\"Submit\",\"role\":\"submit\"},{\"id\":\"back\",\"label\":\"Back\",\"role\":\"back\"}],\"submit_label\":\"Submit\"}";
        const owned = try std.json.parseFromSlice(Value, alloc, payload, .{});
        app.surfaces.interaction = .{ .owned = owned, .id = "form", .kind = .form, .presentation = .question };
        try Surfaces.build_question(&app, &app.surfaces.interaction.?);
        const prompt = &app.surfaces.question_prompt;
        try std.testing.expectEqual(@as(usize, 1), prompt.entries.items.len);
        if (scenario != .empty) try std.testing.expect(prompt.isFreeformSelected());
        if (scenario == .submit) _ = try prompt.insertFreeformSlice(alloc, "secondary", decision_input_limit);
        if (scenario == .back) _ = try Surfaces.route_question(&app, .{ .action = .{ .action = .history_up } });
        _ = try Surfaces.route_question(&app, .{ .raw = .{ .byte = '\r', .question_action = .submit } });
        try std.testing.expectEqual(@as(usize, 0), app.notices);
        var response = try std.json.parseFromSlice(Value, alloc, app.sent orelse return error.TestExpectedFormResponse, .{});
        defer response.deinit();
        const value = response.value.object.get("value").?.object;
        const values = value.get("values").?.object;
        if (scenario == .empty) {
            try std.testing.expectEqual(@as(usize, 0), values.count());
            try std.testing.expect(value.get("action") == null);
        } else {
            try std.testing.expectEqualStrings(if (scenario == .back) "back" else "next", value.get("action").?.string);
            try std.testing.expectEqualStrings(if (scenario == .back) "" else "secondary", values.get("name").?.string);
            try std.testing.expect(values.get("action") == null);
        }
    }
}

test "question allow_other adds a freeform slot that plain arrows edit vertically" {
    const FakeApp = struct {
        alloc: Allocator,
        locale: i18n.Locale = .en,
        surfaces: State = .{},
        shell: struct {
            render_requests: render_request.RenderRequestState = .{},
            layout: types.Layout = .{ .rows = 20, .cols = 64, .content_bottom = 16, .divider_top_row = 17, .input_row = 18, .divider_bottom_row = 19, .hint_row = 20 },
        } = .{},

        fn session_id(_: *@This()) ?[]const u8 {
            return "session";
        }

        fn send(_: *@This(), _: []const u8, _: anytype) anyerror!u64 {
            return error.TestUnexpectedSend;
        }

        fn notice(_: *@This(), _: []const u8, _: []const u8) !void {}
    };
    const Surfaces = Runtime(FakeApp);
    const alloc = std.testing.allocator;
    const payload =
        \\{"interaction_id":"ask","kind":"question","questions":[
        \\{"id":"open","prompt":"Next?","allow_other":true,"options":[{"id":"inspect","label":"Inspect"},{"id":"tests","label":"Run tests"}]},
        \\{"id":"closed","prompt":"Pick","options":[{"id":"a","label":"A"},{"id":"b","label":"B"}]}]}
    ;
    var app: FakeApp = .{ .alloc = alloc };
    defer app.surfaces.deinit(alloc);
    const owned = try std.json.parseFromSlice(Value, alloc, payload, .{});
    app.surfaces.interaction = .{ .owned = owned, .id = "ask", .kind = .question, .presentation = .question };
    try Surfaces.build_question(&app, &app.surfaces.interaction.?);

    const prompt = &app.surfaces.question_prompt;
    try std.testing.expectEqual(@as(usize, 3), prompt.entries.items[0].options.items.len);
    try std.testing.expect(prompt.entries.items[0].options.items[2].is_freeform_slot);
    try std.testing.expectEqual(@as(usize, 2), prompt.entries.items[1].options.items.len);
    for (prompt.entries.items[1].options.items) |option| try std.testing.expect(!option.is_freeform_slot);

    const key = struct {
        fn event(action: input_action.Action) input_action.TerminalInputEvent {
            return .{ .action = .{ .action = action } };
        }
    };
    _ = try Surfaces.route_question(&app, .{ .raw = .{ .byte = '3', .question_action = .{ .select_ordinal = 2 } } });
    try std.testing.expect(prompt.isFreeformSelected());
    try std.testing.expectEqual(question_prompt.FreeformInsertResult.inserted, try prompt.insertFreeformSlice(alloc, "line-one\nxy\nline-three", decision_input_limit));

    // Plain Up edits the middle row instead of leaving the answer.
    _ = try Surfaces.route_question(&app, key.event(.cursor_up));
    try std.testing.expect(prompt.isFreeformSelected());
    const entry = &prompt.entries.items[0];
    try std.testing.expectEqualStrings("xy", entry.freeform_buffer.items["line-one\n".len..entry.freeform_cursor]);

    // History arrows choose options while the draft is preserved.
    _ = try Surfaces.route_question(&app, key.event(.history_up));
    try std.testing.expectEqual(@as(u8, 1), entry.choice_index);
    _ = try Surfaces.route_question(&app, key.event(.history_down));
    try std.testing.expect(prompt.isFreeformSelected());
    try std.testing.expectEqualStrings("line-one\nxy\nline-three", entry.freeform_buffer.items);

    // The cursor stayed on the middle row; one Up reaches the first row and
    // the next leaves the freeform slot.
    _ = try Surfaces.route_question(&app, key.event(.cursor_up));
    try std.testing.expect(prompt.isFreeformSelected());
    try std.testing.expect(entry.freeform_cursor <= "line-one".len);
    _ = try Surfaces.route_question(&app, key.event(.cursor_up));
    try std.testing.expectEqual(@as(u8, 1), entry.choice_index);
}

test "raw UTF-8 bytes reach question freeform and approval amendment editors" {
    const text_scalar = @import("../core/input/text_scalar.zig");
    const FakeApp = struct {
        alloc: Allocator,
        locale: i18n.Locale = .en,
        surfaces: State = .{},
        shell: struct {
            render_requests: render_request.RenderRequestState = .{},
            layout: types.Layout = .{ .rows = 20, .cols = 64, .content_bottom = 16, .divider_top_row = 17, .input_row = 18, .divider_bottom_row = 19, .hint_row = 20 },
            terminal_dimensions_invalid: bool = false,
            pending_resize_observation: ?u8 = null,
        } = .{},

        fn session_id(_: *@This()) ?[]const u8 {
            return "session";
        }

        fn send(_: *@This(), _: []const u8, _: anytype) anyerror!u64 {
            return error.TestUnexpectedSend;
        }

        fn notice(_: *@This(), _: []const u8, _: []const u8) !void {}

        // This test never submits; affirmative paths fail if reached.
        fn admit_resize(_: *@This()) bool {
            @panic("unexpected approval submission");
        }

        fn claimApprovalAffirmative(_: *@This()) bool {
            @panic("unexpected approval submission");
        }

        fn releaseApprovalAffirmative(_: *@This()) void {}
    };
    const Surfaces = Runtime(FakeApp);
    const cjk = "你好";
    const route = struct {
        /// daemon_input.route_raw: the surface first, then scalar assembly for
        /// a released high byte into the paste owner's editor, as
        /// route_surface_text_byte and insert_paste do.
        fn bytes(app: *FakeApp, scalar_state: *text_scalar.State, text: []const u8) !void {
            for (text) |byte| {
                const raw: input_action.TerminalInputEvent = .{ .raw = .{ .byte = byte } };
                const consumed = switch (app.surfaces.interaction.?.presentation) {
                    .approval => try Surfaces.route_approval(app, raw),
                    .question => try Surfaces.route_question(app, raw),
                };
                if (consumed) return error.TestUtf8ByteConsumed;
                const owner = Surfaces.paste_owner(app);
                const scalar_owner: text_scalar.Owner = switch (owner) {
                    .question_freeform => .question_freeform,
                    .approval_amendment => .approval_amendment,
                    else => return error.TestUnexpectedOwner,
                };
                const transition = text_scalar.advance(scalar_state.*, scalar_owner, byte);
                scalar_state.* = transition.next;
                const scalar = transition.step.scalar orelse continue;
                const text_slice = scalar.slice();
                try std.testing.expect(std.unicode.utf8ValidateSlice(text_slice));
                switch (owner) {
                    .question_freeform => _ = try app.surfaces.question_prompt.insertFreeformSlice(app.alloc, text_slice, decision_input_limit),
                    .approval_amendment => _ = try app.surfaces.approval_prompt.decision.insertAmendmentSlice(app.alloc, text_slice, decision_input_limit),
                    else => unreachable,
                }
            }
        }
    };
    const alloc = std.testing.allocator;

    {
        var app: FakeApp = .{ .alloc = alloc };
        defer app.surfaces.deinit(alloc);
        const owned = try std.json.parseFromSlice(Value, alloc,
            \\{"interaction_id":"ask","kind":"question","questions":[{"id":"open","prompt":"Next?","allow_other":true,"options":[{"id":"inspect","label":"Inspect"}]}]}
        , .{});
        app.surfaces.interaction = .{ .owned = owned, .id = "ask", .kind = .question, .presentation = .question };
        try Surfaces.build_question(&app, &app.surfaces.interaction.?);
        const prompt = &app.surfaces.question_prompt;

        // A UTF-8 byte without a freeform editor stays consumed.
        try std.testing.expect(try Surfaces.route_question(&app, .{ .raw = .{ .byte = cjk[0] } }));
        _ = try Surfaces.route_question(&app, .{ .raw = .{ .byte = '2', .question_action = .{ .select_ordinal = 1 } } });
        try std.testing.expect(prompt.isFreeformSelected());

        var scalar_state: text_scalar.State = .{};
        try route.bytes(&app, &scalar_state, cjk);
        try std.testing.expectEqualStrings(cjk, prompt.entries.items[0].freeform_buffer.items);
    }

    {
        var app: FakeApp = .{ .alloc = alloc };
        defer app.surfaces.deinit(alloc);
        const owned = try std.json.parseFromSlice(Value, alloc, "{\"interaction_id\":\"permission\"}", .{});
        app.surfaces.interaction = .{ .owned = owned, .id = "permission", .kind = .permission, .presentation = .approval };
        try std.testing.expect(try app.surfaces.approval_prompt.syncRequest(alloc, .{ .id = 5, .label = "shell.run ls" }));

        try std.testing.expect(try Surfaces.route_approval(&app, .{ .raw = .{ .byte = cjk[0] } }));
        _ = try app.surfaces.approval_prompt.decision.apply(alloc, .tab, true, decision_input_limit);
        try std.testing.expect(app.surfaces.approval_prompt.isAmending());

        var scalar_state: text_scalar.State = .{};
        try route.bytes(&app, &scalar_state, cjk);
        try std.testing.expectEqualStrings(cjk, app.surfaces.approval_prompt.decision.selectedDraft());
    }
}

// ---------------------------------------------------------------------------
// Crew

const CrewSurface = struct {
    open: bool = false,
    view: crew_view.View = .{},
    plain: bool = false,
    painted_size: ?Size = null,
    cache: crew_view.FrameCache = .{},
    picture: crew_model.Picture = .{},
    /// Owned cemetery records of the adopted page.
    cemetery_entries: std.ArrayList(crew_memorial.Entry) = .empty,
    cemetery_offset: usize = 0,
    cemetery_total: usize = 0,
    cemetery_error: ?[]u8 = null,
    cemetery_incomplete: bool = false,
    cemetery_parent: crew_model.Text(255) = .{},
    cemetery_child: crew_model.Text(255) = .{},
    request: ?u64 = null,
    requested_offset: ?usize = null,
    cemetery_revision: u64 = 0,
    /// Hash of the last adopted crew event projection.
    event_hash: u64 = 0,
    local: ?io_mod.LocalClock = null,
    /// Paint or screen failure, reported in the transcript by the next sync.
    failure: ?anyerror = null,

    const Size = struct { rows: u16, cols: u16 };

    fn release(self: *CrewSurface, alloc: Allocator) void {
        self.cache.deinit(alloc);
        self.cemetery_entries.deinit(alloc);
        if (self.cemetery_error) |text| alloc.free(text);
        const failure = self.failure;
        self.* = .{};
        self.failure = failure;
    }

    fn cemetery(self: *const CrewSurface) crew_view.Cemetery {
        return .{
            .entries = self.cemetery_entries.items,
            .offset = self.cemetery_offset,
            .total = self.cemetery_total,
            .error_name = self.cemetery_error,
            .incomplete = self.cemetery_incomplete,
        };
    }

    fn rememberCemeterySelection(self: *CrewSurface) void {
        if (self.cemetery().entry(self.view.cemetery.selected)) |entry| {
            self.cemetery_parent = entry.parent_id;
            self.cemetery_child = entry.child_id;
        } else {
            self.cemetery_parent = .{};
            self.cemetery_child = .{};
        }
    }

    fn showPage(self: *CrewSurface, page: crew_view.Page) void {
        self.view.page = page;
        self.view.scroll = 0;
        self.view.detail = false;
        crew_view.normalizeSelection(&self.view, &self.picture.roster);
    }

    fn cyclePage(self: *CrewSurface, forward: bool) void {
        const count = std.meta.fields(crew_view.Page).len;
        const index: usize = @intFromEnum(self.view.page);
        const next = if (forward) (index + 1) % count else (index + count - 1) % count;
        self.showPage(@enumFromInt(next));
    }

    /// Esc and Backspace: help, then detail, then the view. True to close.
    fn back(self: *CrewSurface) bool {
        if (self.view.help) {
            self.view.help = false;
            self.view.scroll = 0;
            if (self.view.page == .cemetery) self.view.cemetery.scroll = 0;
            return false;
        }
        if (self.view.page == .cemetery and self.view.cemetery.detail) {
            self.view.cemetery.detail = false;
            self.view.cemetery.scroll = 0;
            return false;
        }
        if (self.view.detail) {
            self.view.detail = false;
            return false;
        }
        return true;
    }
};

/// View keys after terminal decoding; `other` is swallowed while open.
const CrewCommand = enum {
    up,
    down,
    left,
    right,
    pan_up,
    pan_down,
    pan_left,
    pan_right,
    follow,
    next_active,
    activate,
    next_page,
    previous_page,
    page_fortress,
    page_party,
    page_quests,
    page_hall,
    page_cemetery,
    scroll_up,
    scroll_down,
    home,
    end,
    help,
    back,
    close,
    redraw,
    other,
};

fn crewByteInput(byte: u8) CrewCommand {
    return switch (byte) {
        3, 'q', 'Q' => .close,
        '\t' => .next_page,
        '\r', '\n', ' ' => .activate,
        127, 8 => .back,
        'k' => .up,
        'j' => .down,
        'h' => .left,
        'l' => .right,
        'w' => .pan_up,
        'a' => .pan_left,
        's' => .pan_down,
        'd' => .pan_right,
        'f' => .follow,
        'n' => .next_active,
        '1' => .page_fortress,
        '2' => .page_party,
        '3' => .page_quests,
        '4' => .page_hall,
        '5' => .page_cemetery,
        '?' => .help,
        12 => .redraw,
        else => .other,
    };
}

fn crewActionInput(resolved: input_action.Action) CrewCommand {
    return switch (resolved) {
        .cursor_up, .history_up => .up,
        .cursor_down, .history_down => .down,
        .cursor_left => .left,
        .cursor_right => .right,
        .mouse_wheel => |scroll| if (scroll.direction == .up) .up else .down,
        .home => .home,
        .end => .end,
        .page_up => .scroll_up,
        .page_down => .scroll_down,
        .word_left, .toggle_permission_mode => .previous_page,
        .word_right => .next_page,
        .escape => .back,
        .composer_shortcut => |shortcut| switch (shortcut) {
            .redraw => .redraw,
            .delete_backward => .back,
            else => .other,
        },
        else => .other,
    };
}

fn crewMoveDirection(command: CrewCommand) crew_view.Direction {
    return switch (command) {
        .left, .pan_left => .left,
        .right, .pan_right => .right,
        .up, .pan_up => .up,
        .down, .pan_down => .down,
        else => unreachable,
    };
}

// ---------------------------------------------------------------------------
// Visual viewer

/// Largest scene or raster blob the viewer assembles from `_reirin/blob/get`.
const visual_blob_limit: usize = 16 * 1024 * 1024;

const VisualBlobRead = struct {
    request: u64 = 0,
    purpose: enum { scene, raster },
    blob_id: []u8,
    node_id: ?[]u8 = null,
    state_rev: u64 = 0,
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(self: *VisualBlobRead, alloc: Allocator) void {
        alloc.free(self.blob_id);
        if (self.node_id) |node| alloc.free(node);
        self.bytes.deinit(alloc);
    }
};

/// The full-screen viewer of one `kind: "visual"` block. It owns only local
/// view state; every product change goes through `_reirin/visual/*`,
/// `_reirin/turn/submit`, or `_reirin/interaction/respond`.
const VisualViewerSurface = struct {
    open: bool = false,
    viewer: ?ui_visual.viewer.ViewerState = null,
    painted_size: ?Size = null,
    pending_dispatch_req: ?u64 = null,
    pending_query_req: ?u64 = null,
    pending_query_source: ?[]u8 = null,
    pending_raster_req: ?u64 = null,
    pending_raster_node_id: ?[]u8 = null,
    pending_submit_req: ?u64 = null,
    blob_read: ?VisualBlobRead = null,
    /// Partial UTF-8 scalar typed into the viewer.
    utf8: [4]u8 = undefined,
    utf8_len: u8 = 0,
    /// Paint or screen failure, reported in the transcript by the next sync.
    failure: ?anyerror = null,

    const Size = struct { rows: u16, cols: u16 };

    fn release(self: *VisualViewerSurface, alloc: Allocator) void {
        if (self.viewer) |*viewer| viewer.deinit();
        if (self.pending_query_source) |source| alloc.free(source);
        if (self.pending_raster_node_id) |node| alloc.free(node);
        if (self.blob_read) |*read| read.deinit(alloc);
        const failure = self.failure;
        self.* = .{};
        self.failure = failure;
    }
};

const VisualKey = ui_visual.viewer.KeyEvent;

fn visualByteKey(byte: u8) ?VisualKey {
    return switch (byte) {
        '\r', '\n' => .{ .key = .enter },
        '\t' => .{ .key = .tab },
        127, 8 => .{ .key = .backspace },
        0x1b => .{ .key = .escape },
        1...7, 11, 14...26 => .{ .key = .{ .char = @as(u21, 'a' - 1) + byte }, .ctrl = true },
        32...126 => .{ .key = .{ .char = byte } },
        else => null,
    };
}

fn visualActionKey(action: input_action.Action) ?VisualKey {
    return switch (action) {
        .cursor_up, .history_up => .{ .key = .up },
        .cursor_down, .history_down => .{ .key = .down },
        .cursor_left, .word_left => .{ .key = .left },
        .cursor_right, .word_right => .{ .key = .right },
        .home => .{ .key = .home },
        .end => .{ .key = .end },
        .page_up => .{ .key = .page_up },
        .page_down => .{ .key = .page_down },
        .mouse_wheel => |scroll| .{ .key = if (scroll.direction == .up) .up else .down },
        .toggle_permission_mode => .{ .key = .backtab },
        .escape => .{ .key = .escape },
        .composer_shortcut => |shortcut| switch (shortcut) {
            .delete_backward => .{ .key = .backspace },
            else => null,
        },
        else => null,
    };
}

// ---------------------------------------------------------------------------
// State

pub const State = struct {
    approval_prompt: approval_prompt.ApprovalPrompt = .{},
    approval_screen: interaction_state.ApprovalScreenState = .{},
    question_prompt: question_prompt.QuestionPrompt = .{},
    interaction: ?Interaction = null,
    retained_form: ?RetainedFormDraft = null,
    /// Interaction ids answered or cancelled locally whose resolution event
    /// has not yet arrived; they are never reopened.
    settled: std.ArrayList([]u8) = .empty,
    crew: CrewSurface = .{},
    visual: VisualViewerSurface = .{},
    catalogs: catalogs_mod.State = .{},
    /// Composer saved while a catalog overlay borrows it as a query box.
    composer: ?composer_stash.State = null,
    /// Latest shared draft received while the composer was borrowed.
    deferred_draft: ?OwnedValue = null,

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.approval_prompt.deinit(alloc);
        self.approval_screen.clear();
        self.question_prompt.deinit(alloc);
        if (self.interaction) |*active| active.deinit(alloc);
        self.clearFormDraft(alloc);
        for (self.settled.items) |id| alloc.free(id);
        self.settled.deinit(alloc);
        self.crew.release(alloc);
        self.visual.release(alloc);
        self.catalogs.deinit(alloc);
        if (self.composer) |*saved| saved.deinit(alloc);
        if (self.deferred_draft) |*draft| draft.deinit();
        self.* = .{};
    }

    fn clearFormDraft(self: *State, alloc: Allocator) void {
        if (self.retained_form) |*draft| draft.deinit(alloc);
        self.retained_form = null;
    }
};

// ---------------------------------------------------------------------------
// Runtime

pub fn Runtime(comptime App: type) type {
    return struct {
        const Catalogs = catalogs_mod.Runtime(App);
        const Sessions = sessions_mod.Runtime(App);
        const Extras = extras_mod.Runtime(App);

        // -- public App callbacks ------------------------------------------

        /// Closes overlays and restores a borrowed composer. Host interactions
        /// stay pending: shutdown never answers or cancels them.
        pub fn prepare_shutdown(app: *App) !void {
            _ = try crew_dismiss(app);
            try close_visual_viewer(app);
            try Catalogs.close(app);
            try release_composer(app);
        }

        /// Caches a shared draft while an overlay owns the composer.
        pub fn install_shared_draft(app: *App, draft: Value) !bool {
            if (!composer_owned(app)) return false;
            const owned = try clone_value(app.alloc, draft);
            if (app.surfaces.deferred_draft) |*previous| previous.deinit();
            app.surfaces.deferred_draft = owned;
            return true;
        }

        pub fn composer_owned(app: *App) bool {
            return app.surfaces.composer != null;
        }

        pub fn open_sessions(app: *App) !void {
            _ = try Catalogs.open(app, "session_picker");
        }

        pub fn attach_succeeded(app: *App) !void {
            try Sessions.attach_succeeded(app);
        }

        pub fn attach_failed(app: *App, code: []const u8, message: ?[]const u8) !bool {
            return Sessions.attach_failed(app, code, message);
        }

        pub fn session_event(app: *App, params: Value) !void {
            const event_type = string(field(params, "type")) orelse "";
            if (std.mem.eql(u8, event_type, "visual_state_changed")) {
                if (string(field(params, "visual_id"))) |visual_id| try sync_visual_from_store(app, visual_id);
                if (string(field(params, "error"))) |message| try set_visual_error(app, string(field(params, "visual_id")) orelse "", message);
            } else if (std.mem.eql(u8, event_type, "block_updated") or std.mem.eql(u8, event_type, "block_added")) {
                const block = field(params, "block") orelse .null;
                if (std.mem.eql(u8, string(field(block, "kind")) orelse "", "visual")) {
                    if (string(field(block, "visual_id"))) |visual_id| try sync_visual_from_store(app, visual_id);
                }
            }
            if (std.mem.eql(u8, string(field(params, "type")) orelse "", "interaction_resolved")) {
                const id = string(field(params, "interaction_id")) orelse "";
                const answered = std.mem.eql(u8, string(field(params, "resolution")) orelse "", "answered");
                if (app.surfaces.interaction) |*current| if (std.mem.eql(u8, current.id, id)) {
                    current.retain_form_draft = current.kind == .form and answered;
                };
                if (!answered) if (app.surfaces.retained_form) |*draft| if (std.mem.eql(u8, draft.interaction.id, id)) {
                    app.surfaces.clearFormDraft(app.alloc);
                };
            }
            try Sessions.session_event(app, params);
        }

        pub fn app_interactions_changed(app: *App) void {
            if (app.surfaces.interaction) |*current| {
                if (current.kind == .form and std.mem.eql(u8, string(field(current.value(), "scope")) orelse "", "app")) {
                    current.retain_form_draft = current.inflight != null and !current.inflight_cancel;
                }
            }
        }

        /// Reconciles the active prompt with the authoritative interactions.
        pub fn sync_interactions(app: *App) !void {
            app.surfaces.approval_screen.locale = app.locale;
            try report_crew_failure(app);
            try report_visual_failure(app);
            try sync_crew_from_snapshot(app);
            const snapshot = app.snapshot() orelse return clear_interaction(app);
            const list = field(snapshot, "interactions") orelse return clear_interaction(app);
            if (list != .array) return clear_interaction(app);
            prune_settled(app, list.array.items);
            Sessions.sync_interactions(app, list.array.items);
            if (app.surfaces.interaction) |*current| {
                for (list.array.items) |item| {
                    if (std.mem.eql(u8, string(field(item, "interaction_id")) orelse "", current.id)) {
                        try request_file_review(app, current);
                        return;
                    }
                }
                for (list.array.items) |item| if (std.mem.eql(u8, string(field(item, "retry_of")) orelse "", current.id)) {
                    current.retain_form_draft = current.kind == .form;
                    break;
                };
                try rescue_amendment(app);
                clear_interaction(app);
            }
            for (list.array.items) |item| {
                const id = string(field(item, "interaction_id")) orelse continue;
                if (is_settled(app, id)) continue;
                // Blocking visuals are answered from the viewer, never as a prompt.
                if (std.mem.eql(u8, string(field(item, "kind")) orelse "", "visual")) continue;
                prepare_form_retry(app, item);
                if (try Extras.owns_interaction(app, item)) continue;
                if (try Sessions.adopt_interaction(app, item)) return;
                try open_interaction(app, item);
                return;
            }
        }

        pub fn apply_response(app: *App, id: u64, method: []const u8, result: Value) !bool {
            if (try Catalogs.apply_response(app, id, method, result)) return true;
            if (try apply_visual_response(app, id, result)) return true;
            if (std.mem.eql(u8, method, "_reirin/interaction/file_review")) {
                if (app.surfaces.interaction) |*current| if (current.review_request == id) {
                    current.review_request = null;
                    const review = try MaterializedReview.create(app.alloc, result);
                    if (current.review) |previous| previous.destroy(app.alloc);
                    current.review = review;
                    app.surfaces.approval_screen.clear();
                    _ = app.surfaces.approval_prompt.syncReview(&review.review);
                    request_modal(app);
                };
                return true;
            }
            if (app.surfaces.interaction) |*current| {
                if (current.inflight == id) {
                    current.inflight = null;
                    try settle(app, current.id);
                    clear_interaction(app);
                    try sync_interactions(app);
                    return true;
                }
            }
            if (app.surfaces.crew.request == id) {
                app.surfaces.crew.request = null;
                try adopt_crew(app, result, .query);
                if (!app.surfaces.crew.open) try open_crew(app);
                return true;
            }
            return false;
        }

        pub fn apply_command_result(app: *App, line: []const u8, result: Value) !bool {
            if (try Catalogs.apply_command_result(app, line, result)) return true;
            const kind = string(field(result, "kind")) orelse return false;
            if (std.mem.eql(u8, kind, "interaction")) {
                try sync_interactions(app);
                if (string(field(result, "text"))) |text| try app.notice("info", text);
                return true;
            }
            if (std.mem.eql(u8, kind, "open")) {
                const target = string(field(result, "open")) orelse return false;
                if (std.mem.eql(u8, target, "crew")) {
                    try request_crew(app, 0);
                    return true;
                }
                return Catalogs.open(app, target);
            }
            return false;
        }

        pub fn apply_request_failed(app: *App, id: u64, _: anyerror, message: ?[]const u8) !bool {
            if (try Catalogs.apply_request_failed(app, id, message)) return true;
            if (try apply_visual_request_failed(app, id, message)) return true;
            if (app.surfaces.interaction) |*current| {
                if (current.review_request == id) {
                    current.review_request = null;
                    try app.notice("error", message orelse localized(app.locale, .response_failed));
                    request_modal(app);
                    return true;
                }
                if (current.inflight == id) {
                    current.inflight = null;
                    // The host keeps an invalid answer pending; the editor
                    // stays intact so the user can correct it.
                    reopen_editor(app);
                    try app.notice("error", message orelse localized(app.locale, .response_failed));
                    request_modal(app);
                    return true;
                }
            }
            if (app.surfaces.crew.request == id) {
                app.surfaces.crew.request = null;
                try app.notice("error", message orelse localized(app.locale, .crew_failed));
                return true;
            }
            return false;
        }

        // -- internal peer API ---------------------------------------------

        pub fn route_input(app: *App, event: input_action.TerminalInputEvent) !bool {
            if (app.surfaces.crew.open) return route_crew(app, event);
            if (visual_open(app)) return route_visual_viewer(app, event);
            if (app.surfaces.interaction == null) return Catalogs.route_input(app, event);
            const current = &app.surfaces.interaction.?;
            if (current.inflight != null) {
                // An answer is in flight; keys never answer twice.
                return switch (event) {
                    .paste_byte => true,
                    .raw => true,
                    .action => |decoded| decoded.action != .toggle_full_transcript,
                };
            }
            return switch (current.presentation) {
                .approval => route_approval(app, event),
                .question => route_question(app, event),
            };
        }

        pub fn paste_owner(app: *App) paste_framing.Owner {
            if (app.surfaces.crew.open or visual_open(app)) return .decision_prompt;
            if (app.surfaces.interaction != null) {
                if (app.surfaces.approval_prompt.isAmending()) return .approval_amendment;
                if (app.surfaces.question_prompt.isFreeformSelected()) return .question_freeform;
                return .decision_prompt;
            }
            if (composer_owned(app)) return .composer;
            return .none;
        }

        /// Decision editors report their bounded insert; the caller owns limit
        /// feedback and the paste trace.
        pub fn insert_paste(app: *App, owner: paste_framing.Owner, text: []const u8) !InsertResult {
            const result: InsertResult = switch (owner) {
                .question_freeform => if (!std.unicode.utf8ValidateSlice(text))
                    .inactive
                else
                    try app.surfaces.question_prompt.insertFreeformSlice(app.alloc, text, decision_input_limit),
                .approval_amendment => try app.surfaces.approval_prompt.decision.insertAmendmentSlice(app.alloc, text, decision_input_limit),
                .composer => {
                    if (app.surfaces.catalogs.active()) try Catalogs.insert_paste(app, text);
                    return .inserted;
                },
                .decision_prompt, .none => return .inactive,
            };
            if (result == .inserted) request_modal(app);
            return result;
        }

        pub fn question_freeform_selected(app: *App) bool {
            return app.surfaces.question_prompt.isFreeformSelected();
        }

        pub fn composer_visible(app: *App) bool {
            return app.surfaces.interaction == null and !app.surfaces.crew.open and !app.surfaces.visual.open;
        }

        pub fn active(app: *App) bool {
            return app.surfaces.interaction != null or app.surfaces.crew.open or app.surfaces.visual.open or composer_owned(app);
        }

        pub fn tick(app: *App, now_ms: i64) !void {
            if (app.surfaces.interaction == null) try Catalogs.tick(app, now_ms);
        }

        pub fn next_wake_ms(app: *const App) ?i64 {
            if (app.surfaces.interaction != null) return null;
            return Catalogs.next_wake_ms(app);
        }

        pub fn fill_footer(app: *App, ctx: *render_input.RenderContext) void {
            if (app.surfaces.interaction) |*interaction| {
                if (interaction.presentation == .question) ctx.question = app.surfaces.question_prompt.projection();
            }
            if (app.surfaces.interaction == null) Catalogs.fill_footer(app, ctx);
            ctx.composer_visible = composer_visible(app);
        }

        pub fn catalog_menu_active(app: *App) bool {
            return app.surfaces.catalogs.active() and !app.surfaces.catalogs.compact();
        }

        pub fn crew_open(app: *App) bool {
            return app.surfaces.crew.open;
        }

        /// Closes the view without repainting the main grid. True when a
        /// view or screen closed.
        pub fn crew_dismiss(app: *App) !bool {
            const crew = &app.surfaces.crew;
            const was_open = crew.open;
            defer crew.release(app.alloc);
            crew.open = false;
            const screen = app.terminal.crewViewScreenActive();
            if (screen) try app_lifecycle.leaveCrewViewScreen(&app.terminal, &app.shell, &app.metrics);
            if (was_open or screen) {
                app.shell.render_requests.request(.transcript);
                app.shell.render_requests.request(.footer);
            }
            return was_open or screen;
        }

        /// Paints the open view into the alternate screen. A failure closes
        /// the view; the next sync reports it in the transcript.
        pub fn render_crew(app: *App, sample: motion.Sample) render_request.CommittedMotion {
            return render_crew_screen(app, sample) catch |err| {
                _ = crew_dismiss(app) catch {};
                app.surfaces.crew.failure = err;
                app.shell.render_requests.request(.footer);
                return .{};
            };
        }

        /// The viewer yields the screen to any open host interaction and
        /// returns once it resolves.
        pub fn visual_open(app: *App) bool {
            return app.surfaces.visual.open and app.surfaces.interaction == null;
        }

        /// Opens the viewer on `visual_id`, or on the latest visual block.
        pub fn open_visual_viewer(app: *App, visual_id: ?[]const u8) !void {
            if (app.surfaces.crew.open) return;
            const block = find_visual_block(app, visual_id) orelse
                return app.notice("info", localized(app.locale, if (visual_id == null) .visual_none else .visual_missing));
            var viewer = try ui_visual.viewer.ViewerState.init(app.alloc, block, app.locale);
            errdefer viewer.deinit();
            viewer.graphics_caps = .{
                .kitty_graphics = app.terminal.graphics_capabilities.kitty_graphics,
                .sixel = app.terminal.graphics_capabilities.sixel,
            };
            const surface = &app.surfaces.visual;
            surface.release(app.alloc);
            surface.viewer = viewer;
            surface.open = true;
            if (field(block, "scene") == null) if (string(field(block, "scene_blob_id"))) |blob_id| {
                try begin_visual_blob(app, .scene, blob_id, null, unsigned(field(block, "state_rev")) orelse 0);
            };
            request_modal(app);
            app.shell.render_requests.request(.footer);
        }

        /// Leaves the viewer screen and frees the view; the main grid repaints.
        pub fn close_visual_viewer(app: *App) !void {
            const surface = &app.surfaces.visual;
            const was_open = surface.open;
            defer surface.release(app.alloc);
            surface.open = false;
            const screen = app.terminal.visualViewerScreenActive();
            if (screen) try app_lifecycle.leaveVisualViewerScreen(&app.terminal, &app.shell, &app.metrics);
            if (was_open or screen) {
                app.shell.render_requests.request(.transcript);
                app.shell.render_requests.request(.footer);
            }
        }

        /// Adopts the store's copy of the open visual after
        /// `visual_state_changed` or a block update: a newer revision
        /// replaces the scene, and an inline scene blob is fetched.
        pub fn sync_visual_from_store(app: *App, visual_id: []const u8) !void {
            const surface = &app.surfaces.visual;
            if (!surface.open) return;
            const viewer = if (surface.viewer) |*value| value else return;
            if (!std.mem.eql(u8, viewer.visual_id, visual_id)) return;
            const block = find_visual_block(app, visual_id) orelse return;
            const rev = unsigned(field(block, "state_rev")) orelse viewer.state_rev;
            if (string(field(block, "interaction_id"))) |id| {
                if (viewer.interaction_id == null or !std.mem.eql(u8, viewer.interaction_id.?, id)) {
                    const owned = try app.alloc.dupe(u8, id);
                    if (viewer.interaction_id) |old| app.alloc.free(old);
                    viewer.interaction_id = owned;
                }
            }
            if (rev >= viewer.state_rev) try adopt_visual_result(app, block);
            if (boolean(field(block, "closed")) orelse false) try viewer.setError(localized(app.locale, .visual_closed));
            request_modal(app);
        }

        /// Paints the open viewer into the alternate screen. A failure closes
        /// the viewer; the next sync reports it in the transcript.
        pub fn render_visual_viewer(app: *App, sample: motion.Sample) render_request.CommittedMotion {
            return render_visual_screen(app, sample) catch |err| {
                close_visual_viewer(app) catch {};
                app.surfaces.visual.failure = err;
                app.shell.render_requests.request(.footer);
                return .{};
            };
        }

        /// The renderer could not paint the approval screen: deny through the
        /// host and leave the prompt until the host resolves it.
        pub fn approval_screen_failed(app: *App) !void {
            app.surfaces.approval_screen.clear();
            try submit_permission(app, .deny);
        }

        // -- interactions --------------------------------------------------

        fn request_modal(app: *App) void {
            app.shell.render_requests.request(.modal);
        }

        fn is_settled(app: *App, id: []const u8) bool {
            for (app.surfaces.settled.items) |item| if (std.mem.eql(u8, item, id)) return true;
            return false;
        }

        fn settle(app: *App, id: []const u8) !void {
            if (is_settled(app, id)) return;
            const owned = try app.alloc.dupe(u8, id);
            errdefer app.alloc.free(owned);
            try app.surfaces.settled.append(app.alloc, owned);
        }

        fn prune_settled(app: *App, items: []const Value) void {
            var index: usize = 0;
            while (index < app.surfaces.settled.items.len) {
                const id = app.surfaces.settled.items[index];
                var pending = false;
                for (items) |item| {
                    if (std.mem.eql(u8, string(field(item, "interaction_id")) orelse "", id)) pending = true;
                }
                if (pending) {
                    index += 1;
                    continue;
                }
                app.alloc.free(id);
                _ = app.surfaces.settled.swapRemove(index);
            }
        }

        /// Another client answered while this one was writing approval feedback:
        /// the typed text moves into the composer with a notice, never vanishing.
        /// A local answer settles first and already sent its own feedback.
        fn rescue_amendment(app: *App) !void {
            const current = app.surfaces.interaction orelse return;
            if (current.presentation != .approval or current.inflight != null or is_settled(app, current.id)) return;
            const decision = app.surfaces.approval_prompt.decision;
            const yes = decision.draftForChoice(0);
            const no = decision.draftForChoice(2);
            const text = if (decision.amendmentChoice() == 2 or yes.len == 0) no else yes;
            if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
            const json = try std.json.Stringify.valueAlloc(app.alloc, .{ .text = text, .attachments = [_]Value{}, .skills = [_][]const u8{} }, .{});
            defer app.alloc.free(json);
            var draft = try std.json.parseFromSlice(Value, app.alloc, json, .{});
            defer draft.deinit();
            try @import("daemon_input.zig").Runtime(App).restore_submission(app, draft.value);
            try app.draft_changed();
            try app.notice("warning", localized(app.locale, .amendment_kept));
        }

        fn clear_interaction(app: *App) void {
            var interaction = app.surfaces.interaction orelse return;
            app.surfaces.interaction = null;
            app.surfaces.approval_prompt.clear(app.alloc);
            app.surfaces.approval_screen.clear();
            if (interaction.kind == .form and interaction.retain_form_draft and !interaction.inflight_cancel) {
                app.surfaces.clearFormDraft(app.alloc);
                app.surfaces.retained_form = .{ .interaction = interaction, .prompt = app.surfaces.question_prompt };
                app.surfaces.question_prompt = .{};
            } else {
                app.surfaces.question_prompt.discard(app.alloc, "interaction_closed");
                interaction.deinit(app.alloc);
            }
            request_modal(app);
            app.shell.render_requests.request(.footer);
        }

        fn open_interaction(app: *App, item: Value) !void {
            prepare_form_retry(app, item);
            const kind_name = string(field(item, "kind")) orelse return;
            const kind = std.meta.stringToEnum(InteractionKind, kind_name) orelse return;
            var owned = try clone_value(app.alloc, item);
            errdefer owned.deinit();
            var interaction: Interaction = .{
                .owned = owned,
                .id = string(field(owned.value, "interaction_id")).?,
                .kind = kind,
                .presentation = if (approval_shape(kind, owned.value) != null) .approval else .question,
            };
            errdefer {
                interaction.roles.deinit(app.alloc);
                for (interaction.toggles.items) |*row| row.deinit(app.alloc);
                interaction.toggles.deinit(app.alloc);
            }
            try @import("daemon_render.zig").Runtime(App).interaction_boundary(app);
            if (interaction.presentation == .approval) {
                try sync_approval(app, &interaction);
            } else {
                try build_question(app, &interaction);
                restore_form_retry(app, &interaction);
            }
            try request_file_review(app, &interaction);
            app.surfaces.interaction = interaction;
            request_modal(app);
            app.shell.render_requests.request(.footer);
        }

        fn prepare_form_retry(app: *App, item: Value) void {
            const draft = if (app.surfaces.retained_form) |*value| value else return;
            if (!std.mem.eql(u8, string(field(item, "kind")) orelse "", "form") or !std.mem.eql(u8, string(field(item, "retry_of")) orelse "", draft.interaction.id)) app.surfaces.clearFormDraft(app.alloc);
        }

        fn restore_form_retry(app: *App, interaction: *const Interaction) void {
            const draft = if (app.surfaces.retained_form) |*value| value else return;
            if (interaction.kind != .form or !std.mem.eql(u8, string(field(interaction.value(), "retry_of")) orelse "", draft.interaction.id)) return;
            for (interaction.roles.items, 0..) |role, index| {
                const data = switch (role) {
                    .form_field => |value| value,
                    else => continue,
                };
                const key = field_key(interaction, role) orelse continue;
                for (draft.interaction.roles.items, 0..) |previous, old_index| {
                    const old_data = switch (previous) {
                        .form_field => |value| value,
                        else => continue,
                    };
                    if (data.kind != old_data.kind or !std.mem.eql(u8, key, field_key(&draft.interaction, previous) orelse "")) continue;
                    const target = &app.surfaces.question_prompt.entries.items[index];
                    const source = &draft.prompt.entries.items[old_index];
                    if (target.masked != source.masked) break;
                    const choice: usize = source.confirmed_choice_index orelse source.choice_index;
                    if (choice < source.options.items.len and source.options.items[choice].is_freeform_slot) {
                        for (target.options.items, 0..) |option, selected| if (option.is_freeform_slot) {
                            target.choice_index = @intCast(selected);
                            break;
                        };
                    } else if (choice < old_data.option_count) {
                        if (data.kind == .bool and choice < data.option_count) target.choice_index = @intCast(choice);
                        if (data.kind == .select) {
                            const old_options = field_options(field_source(&draft.interaction, previous) orelse .null);
                            const options = field_options(field_source(interaction, role) orelse .null);
                            if (choice < old_options.len) for (options, 0..) |option, selected| if (option_matches(option, option_identity(old_options[choice]))) {
                                target.choice_index = @intCast(selected);
                                break;
                            };
                        }
                    }
                    if (target.masked) {
                        std.crypto.secureZero(u8, target.freeform_buffer.allocatedSlice());
                        std.crypto.secureZero(u8, target.confirmed_freeform_buffer.allocatedSlice());
                    }
                    target.freeform_buffer.deinit(app.alloc);
                    target.confirmed_freeform_buffer.deinit(app.alloc);
                    target.freeform_buffer = source.freeform_buffer;
                    target.confirmed_freeform_buffer = source.confirmed_freeform_buffer;
                    source.freeform_buffer = .empty;
                    source.confirmed_freeform_buffer = .empty;
                    target.freeform_cursor = source.freeform_cursor;
                    target.freeform_preferred_column = source.freeform_preferred_column;
                    target.answer = null;
                    target.confirmed_choice_index = null;
                    break;
                }
            }
            app.surfaces.clearFormDraft(app.alloc);
        }

        fn review_required(interaction: *const Interaction) bool {
            if (interaction.presentation != .approval) return false;
            const value = interaction.value();
            const presentation = field(value, "presentation") orelse return false;
            if (unsigned(field(presentation, "version")) != 1) return false;
            const file = field(presentation, "file") orelse return false;
            if (file == .null) return false;
            const origin = string(field(field(value, "origin") orelse .null, "kind")) orelse "root";
            return !std.mem.eql(u8, origin, "child") or unsigned(field(file, "row_count")) != null;
        }

        fn request_file_review(app: *App, interaction: *Interaction) !void {
            if (interaction.review_requested or !review_required(interaction)) return;
            const session = app.session_id() orelse return;
            interaction.review_request = app.send("_reirin/interaction/file_review", .{
                .session_id = session,
                .interaction_id = interaction.id,
            }) catch |err| switch (err) {
                error.ClientDisconnected, error.OutboundQueueFull, error.TooManyRequests => return,
                else => return err,
            };
            interaction.review_requested = true;
        }

        // -- permission ----------------------------------------------------

        const ApprovalShape = struct { confirmation_only: bool };

        /// Exactly once/always/deny or once/deny keep the approval panel, as
        /// does a choice confirm that carries an approval presentation.
        fn approval_shape(kind: InteractionKind, interaction: Value) ?ApprovalShape {
            switch (kind) {
                .permission => {},
                .confirm => return if (field(interaction, "presentation") != null and field(interaction, "typed_confirmation") == null)
                    .{ .confirmation_only = true }
                else
                    null,
                else => return null,
            }
            const choices = array(field(interaction, "choices")) orelse return null;
            const legacy = [_][]const u8{ "once", "always", "deny" };
            const confirmation = [_][]const u8{ "once", "deny" };
            if (scopes_match(choices, &legacy)) return .{ .confirmation_only = false };
            if (scopes_match(choices, &confirmation)) return .{ .confirmation_only = true };
            return null;
        }

        fn scopes_match(choices: []const Value, expected: []const []const u8) bool {
            if (choices.len != expected.len) return false;
            for (choices, expected) |choice, scope| {
                if (!std.mem.eql(u8, string(field(choice, "scope")) orelse "", scope)) return false;
            }
            return true;
        }

        fn sync_approval(app: *App, interaction: *const Interaction) !void {
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            const value = interaction.value();
            const action = field(value, "action") orelse .null;
            const origin = field(value, "origin") orelse .null;
            const origin_kind = string(field(origin, "kind")) orelse "root";
            const shape = approval_shape(interaction.kind, value).?;
            var request: permission_request.PermissionRequest = .{
                .root_turn_id = if (string(field(value, "turn_id"))) |turn| if (std.mem.startsWith(u8, turn, "t")) std.fmt.parseInt(u64, turn[1..], 10) catch 0 else 0 else 0,
                .label = string(field(action, "summary")) orelse string(field(action, "tool")) orelse string(field(value, "title")) orelse "",
                .origin = if (std.mem.eql(u8, origin_kind, "child"))
                    .{ .subagent = string(field(origin, "label")) orelse "" }
                else
                    .active_session,
                .explanation = try permission_explanation(a, value),
                .tool_arguments_preview = try permission_detail(a, action),
                .amendment_allowed = true,
                .confirmation_only = shape.confirmation_only,
            };
            try apply_permission_presentation(a, value, &request);
            // A foreground root's approval keeps its ordinary heading; only a
            // background root's approval names its original request.
            if (std.mem.eql(u8, origin_kind, "root")) request.root_request = null;
            _ = try app.surfaces.approval_prompt.syncRequest(app.alloc, request);
        }

        /// Description followed by the host's risk markers, unchanged.
        fn permission_explanation(a: Allocator, interaction: Value) !?[]const u8 {
            var out: std.ArrayList(u8) = .empty;
            if (string(field(interaction, "description"))) |description| try out.appendSlice(a, description);
            if (array(field(interaction, "risk_markers"))) |markers| {
                for (markers) |marker| {
                    const text = string(marker) orelse string(field(marker, "label")) orelse continue;
                    if (out.items.len > 0) try out.appendSlice(a, " · ");
                    try out.appendSlice(a, text);
                }
            }
            return if (out.items.len == 0) null else out.items;
        }

        /// Detail plus targets, unchanged.
        fn permission_detail(a: Allocator, action: Value) !?[]const u8 {
            var out: std.ArrayList(u8) = .empty;
            if (string(field(action, "detail"))) |detail| try out.appendSlice(a, detail);
            if (array(field(action, "targets"))) |targets| {
                for (targets) |target| {
                    const text = string(target) orelse string(field(target, "path")) orelse string(field(target, "label")) orelse continue;
                    if (out.items.len > 0) try out.appendSlice(a, "\n");
                    try out.appendSlice(a, text);
                }
            }
            return if (out.items.len == 0) null else out.items;
        }

        fn route_approval(app: *App, event: input_action.TerminalInputEvent) !bool {
            switch (event) {
                .paste_byte => return true,
                .raw => |raw| {
                    // UTF-8 bytes belong to the amendment editor's scalar
                    // assembly in daemon_input; decision bytes stay consumed.
                    const action = raw.approval_action orelse
                        return !(raw.byte >= 0x80 and app.surfaces.approval_prompt.isAmending());
                    try apply_approval(app, action);
                    return true;
                },
                .action => |decoded| {
                    const prompt = &app.surfaces.approval_prompt;
                    const amending = prompt.isAmending();
                    if (amending) {
                        if (decoded.approval_focused_edit) |edit| {
                            try apply_approval(app, .{ .edit_draft = edit });
                            return true;
                        }
                    }
                    switch (decoded.action) {
                        .toggle_full_transcript, .paste_start, .paste_end => return false,
                        .escape => try cancel_interaction(app),
                        .cursor_left, .word_left => if (!amending) try apply_approval(app, .{ .move_choice = .previous }),
                        .cursor_right, .word_right => if (!amending) try apply_approval(app, .{ .move_choice = .next }),
                        .history_up, .cursor_up => try apply_approval(app, .{ .move_choice = .previous }),
                        .history_down, .cursor_down => try apply_approval(app, .{ .move_choice = .next }),
                        .mouse_wheel => |scroll| scroll_approval_document(app, @import("approval_screen.zig").documentWheelDelta(scroll.direction)),
                        // Page keys never edit the amendment, so they scroll in
                        // every state; Home and End stay with the amendment cursor.
                        .page_up => scroll_approval_document(app, app.surfaces.approval_screen.documentPageDelta(true)),
                        .page_down => scroll_approval_document(app, app.surfaces.approval_screen.documentPageDelta(false)),
                        else => {},
                    }
                    return true;
                },
            }
        }

        /// The wheel and the page keys share one guard: only a painted,
        /// scrollable review of the current request scrolls, and scrolling
        /// never touches the choice.
        fn scroll_approval_document(app: *App, delta: i32) void {
            const prompt = &app.surfaces.approval_prompt;
            const request = prompt.request orelse return;
            const commit = app.surfaces.approval_screen.screen_commit orelse return;
            // Only the alternate review screen records commits, so a matching
            // commit means the review is painted.
            if (commit.request_id != request.id or
                commit.request_generation != prompt.request_generation or
                !commit.document_scrollable)
            {
                return;
            }
            app.surfaces.approval_screen.scrollDocument(delta);
            request_modal(app);
        }

        fn apply_approval(app: *App, action: approval_decision.Action) !void {
            const prompt = &app.surfaces.approval_prompt;
            const allowed: ?bool = if (prompt.request) |request| request.amendment_allowed else null;
            switch (try prompt.decision.apply(app.alloc, action, allowed, decision_input_limit)) {
                .none, .limit_exceeded => {},
                .redraw => request_modal(app),
                .decision => |decision| try submit_permission(app, decision),
            }
        }

        fn submit_permission(app: *App, decision: types.ToolPermissionDecision) !void {
            const interaction = if (app.surfaces.interaction) |*value| value else return;
            var affirmative_claimed = false;
            if (decision != .deny) {
                const prompt = &app.surfaces.approval_prompt;
                if (prompt.request != null and prompt.request.?.file != null) {
                    if (review_required(interaction) and prompt.currentReview() == null) {
                        request_modal(app);
                        return;
                    }
                    _ = app.admit_resize();
                    const approval = prompt.projection() orelse return;
                    if (!@import("approval_screen.zig").fileApprovalAffirmativeReady(&app.shell, approval, &app.surfaces.approval_screen) or
                        !app.claimApprovalAffirmative())
                    {
                        request_modal(app);
                        return;
                    }
                    affirmative_claimed = true;
                }
            }
            defer if (affirmative_claimed) app.releaseApprovalAffirmative();
            if (interaction.kind == .confirm) return respond(app, .{ .confirmed = decision != .deny });
            const scope = switch (decision) {
                .once => "once",
                .always => "always",
                .deny => "deny",
                else => "deny",
            };
            const choices = array(field(interaction.value(), "choices")) orelse return;
            const choice_id = for (choices) |choice| {
                if (std.mem.eql(u8, string(field(choice, "scope")) orelse "", scope)) break string(field(choice, "id")) orelse return;
            } else return;
            const draft = app.surfaces.approval_prompt.decision.selectedDraft();
            try respond_permission_choice(app, choice_id, draft);
        }

        fn respond_permission_choice(app: *App, choice_id: []const u8, draft: []const u8) !void {
            if (draft.len == 0) {
                try respond(app, .{ .choice_id = choice_id });
            } else {
                try respond(app, .{ .choice_id = choice_id, .feedback = draft });
            }
        }

        // -- question-shaped interactions ----------------------------------

        fn build_question(app: *App, interaction: *Interaction) !void {
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            var entries: std.ArrayList(types.QuestionBatchEntry) = .empty;
            const value = interaction.value();
            const title = string(field(value, "title")) orelse "";
            const description = try review_description(a, value);
            switch (interaction.kind) {
                .permission => {
                    const choices = array(field(value, "choices")) orelse &.{};
                    var options: std.ArrayList(types.QuestionOption) = .empty;
                    for (choices) |choice| try options.append(a, .{ .label = string(field(choice, "label")) orelse string(field(choice, "id")) orelse "" });
                    const action = field(value, "action") orelse .null;
                    var text: std.ArrayList(u8) = .empty;
                    try text.appendSlice(a, title);
                    if (string(field(action, "summary"))) |summary| try append_line(a, &text, summary);
                    if (try permission_detail(a, action)) |detail| try append_line(a, &text, detail);
                    if (try permission_explanation(a, value)) |explanation| try append_line(a, &text, explanation);
                    if (origin_label(value)) |label| try append_line(a, &text, label);
                    try entries.append(a, .{ .question = text.items, .options = options.items, .submission = .choice });
                    try add_role(app, interaction, .permission, choices.len);
                },
                .question => {
                    const questions = array(field(value, "questions")) orelse &.{};
                    for (questions, 0..) |question, index| {
                        const options = array(field(question, "options")) orelse &.{};
                        const multi = boolean(field(question, "multi")) orelse false;
                        const allow_other = boolean(field(question, "allow_other")) orelse false;
                        const prompt_text = try wizard_text(a, if (questions.len == 1) title else "", string(field(question, "prompt")) orelse "", if (index == 0) description else null);
                        try entries.append(a, .{
                            .question = prompt_text,
                            .options = try option_list(a, options, multi, null, app.locale),
                            .submission = if (allow_other) .none else .choice,
                        });
                        try add_role(app, interaction, .{ .question = .{ .index = index, .multi = multi, .allow_other = allow_other, .option_count = options.len } }, options.len);
                    }
                },
                .secret => {
                    const prompt_text = try wizard_text(a, title, string(field(value, "field_label")) orelse string(field(value, "prompt")) orelse "", description orelse string(field(value, "prompt")));
                    try entries.append(a, .{ .question = prompt_text, .options = &.{}, .submission = .input, .masked = true });
                    try add_role(app, interaction, .secret, 0);
                },
                .confirm => {
                    var text: std.ArrayList(u8) = .empty;
                    try text.appendSlice(a, try wizard_text(a, title, string(field(value, "prompt")) orelse "", description));
                    if (string(field(value, "detail"))) |detail| try append_line(a, &text, detail);
                    if (string(field(value, "typed_confirmation"))) |typed| {
                        try append_line(a, &text, try std.fmt.allocPrint(a, "{s} {s}", .{ localized(app.locale, .type_to_confirm), typed }));
                        try entries.append(a, .{ .question = text.items, .options = &.{}, .submission = .input });
                        try add_role(app, interaction, .confirm_typed, 0);
                    } else {
                        const options = try a.alloc(types.QuestionOption, 2);
                        options[0] = .{ .label = string(field(value, "confirm_label")) orelse localized(app.locale, .confirm) };
                        options[1] = .{ .label = localized(app.locale, .cancel) };
                        try entries.append(a, .{ .question = text.items, .options = options, .submission = .choice });
                        try add_role(app, interaction, .confirm_choice, 2);
                    }
                },
                .form => {
                    const fields = array(field(value, "fields")) orelse &.{};
                    const actions = array(field(value, "actions")) orelse &.{};
                    var navigation_count: usize = 0;
                    var has_submit = false;
                    for (actions) |candidate| {
                        if (std.mem.eql(u8, string(field(candidate, "role")) orelse "", "submit")) has_submit = true else navigation_count += 1;
                    }
                    for (fields, 0..) |form_field, index| {
                        const kind = std.meta.stringToEnum(FieldType, string(field(form_field, "type")) orelse "text") orelse .text;
                        const label = string(field(form_field, "label")) orelse string(field(form_field, "id")) orelse "";
                        // A host-supplied terminal layout (the /login wizard) replaces the generic prompt.
                        const field_prompt = string(field(value, "terminal_text")) orelse try wizard_text(a, title, label, description);
                        const prompt_text = if (string(field(form_field, "error"))) |message| try std.fmt.allocPrint(a, "{s}\n{s}", .{ field_prompt, message }) else field_prompt;
                        var entry = try field_entry(a, prompt_text, kind, field(form_field, "options"), app.locale);
                        const data_options = entry.options.len;
                        if (navigation_count != 0) {
                            const options = try a.alloc(types.QuestionOption, data_options + navigation_count);
                            @memcpy(options[0..data_options], entry.options);
                            var action_index = data_options;
                            for (actions) |candidate| {
                                if (std.mem.eql(u8, string(field(candidate, "role")) orelse "", "submit")) continue;
                                options[action_index] = .{ .label = string(field(candidate, "label")) orelse string(field(candidate, "id")) orelse "" };
                                action_index += 1;
                            }
                            entry.options = options;
                        }
                        try entries.append(a, entry);
                        try add_role(app, interaction, .{ .form_field = .{ .index = index, .kind = kind, .option_count = data_options } }, entry.options.len);
                    }
                    if (fields.len == 0 or (actions.len != 0 and !has_submit)) {
                        const options = if (actions.len != 0) try option_list(a, actions, false, null, app.locale) else legacy: {
                            const one = try a.alloc(types.QuestionOption, 1);
                            one[0] = .{ .label = string(field(value, "submit_label")) orelse localized(app.locale, .done) };
                            break :legacy one;
                        };
                        try entries.append(a, .{ .question = try wizard_text(a, title, string(field(value, "submit_label")) orelse "", description), .options = options, .submission = .choice });
                        try add_role(app, interaction, .form_action, options.len);
                    }
                },
                .choice => {
                    const options = array(field(value, "options")) orelse &.{};
                    const multi = boolean(field(value, "multi")) orelse false;
                    const prompt_text = string(field(value, "terminal_text")) orelse try wizard_text(a, title, string(field(value, "prompt")) orelse "", description);
                    try entries.append(a, .{ .question = prompt_text, .options = try option_list(a, options, multi, null, app.locale), .submission = .choice });
                    try add_role(app, interaction, .{ .choice = .{ .multi = multi, .option_count = options.len } }, options.len);
                },
                .elicitation => try build_elicitation(app, interaction, a, &entries),
            }
            // Questions that allow Other get the synthetic freeform slot; every
            // other kind lists exactly the host's choices.
            if (interaction.kind == .question) {
                try app.surfaces.question_prompt.syncFrom(app.alloc, entries.items);
            } else {
                try app.surfaces.question_prompt.syncChoicesFrom(app.alloc, entries.items);
            }
            try prefill_defaults(app, interaction);
            if (interaction.kind == .form) for (interaction.roles.items, 0..) |role, index| {
                const source = field_source(interaction, role) orelse continue;
                if (string(field(source, "error")) != null) {
                    app.surfaces.question_prompt.current_index = @intCast(index);
                    break;
                }
            };
        }

        fn build_elicitation(app: *App, interaction: *Interaction, a: Allocator, entries: *std.ArrayList(types.QuestionBatchEntry)) !void {
            const value = interaction.value();
            const title = string(field(value, "title")) orelse "";
            const message = string(field(value, "message")) orelse string(field(value, "description"));
            const schema = field(value, "requestedSchema") orelse .null;
            const properties = field(schema, "properties") orelse .null;
            if (properties == .object and properties.object.count() > 0) {
                var iterator = properties.object.iterator();
                var index: usize = 0;
                while (iterator.next()) |entry| : (index += 1) {
                    const property = entry.value_ptr.*;
                    const label = string(field(property, "title")) orelse entry.key_ptr.*;
                    const kind: FieldType = if (field(property, "enum") != null or field(property, "oneOf") != null)
                        .select
                    else if (std.mem.eql(u8, string(field(property, "type")) orelse "string", "boolean"))
                        .bool
                    else if (std.mem.eql(u8, string(field(property, "type")) orelse "string", "number") or std.mem.eql(u8, string(field(property, "type")) orelse "string", "integer"))
                        .number
                    else
                        .text;
                    var prompt_text: std.ArrayList(u8) = .empty;
                    try prompt_text.appendSlice(a, try wizard_text(a, title, label, if (index == 0) message else null));
                    if (string(field(property, "description"))) |text| try append_line(a, &prompt_text, text);
                    const choices = field(property, "enum") orelse field(property, "oneOf");
                    const built = try field_entry(a, prompt_text.items, kind, choices, app.locale);
                    try entries.append(a, built);
                    try add_role(app, interaction, .{ .elicitation_field = .{ .index = index, .kind = kind, .option_count = built.options.len } }, built.options.len);
                }
                return;
            }
            var text: std.ArrayList(u8) = .empty;
            try text.appendSlice(a, try wizard_text(a, title, "", message));
            if (string(field(value, "url"))) |url| try append_line(a, &text, url);
            const options = try a.alloc(types.QuestionOption, 3);
            options[0] = .{ .label = localized(app.locale, .accept) };
            options[1] = .{ .label = localized(app.locale, .decline) };
            options[2] = .{ .label = localized(app.locale, .cancel) };
            try entries.append(a, .{ .question = text.items, .options = options, .submission = .choice });
            try add_role(app, interaction, .elicitation_action, 3);
        }

        fn add_role(app: *App, interaction: *Interaction, role: EntryRole, option_count: usize) !void {
            try interaction.roles.append(app.alloc, role);
            var toggles: std.ArrayList(bool) = .empty;
            errdefer toggles.deinit(app.alloc);
            try toggles.appendNTimes(app.alloc, false, option_count);
            try interaction.toggles.append(app.alloc, toggles);
        }

        /// Text and number fields start from the host default; passwords never.
        fn prefill_defaults(app: *App, interaction: *Interaction) !void {
            const prompt = &app.surfaces.question_prompt;
            for (interaction.roles.items, 0..) |role, entry_index| {
                const form_field = switch (role) {
                    .form_field, .elicitation_field => |value| value,
                    else => continue,
                };
                const source = field_source(interaction, role) orelse continue;
                const default = field(source, "default") orelse continue;
                const entry = &prompt.entries.items[entry_index];
                switch (form_field.kind) {
                    .text, .number => {
                        var buf: [64]u8 = undefined;
                        const text = switch (default) {
                            .string => |text| text,
                            .integer => |number| try std.fmt.bufPrint(&buf, "{d}", .{number}),
                            .float => |number| try std.fmt.bufPrint(&buf, "{d}", .{number}),
                            .number_string => |text| text,
                            else => continue,
                        };
                        try entry.freeform_buffer.appendSlice(app.alloc, text);
                        entry.freeform_cursor = entry.freeform_buffer.items.len;
                    },
                    .bool => entry.choice_index = if (default == .bool and !default.bool) 1 else 0,
                    .select => {
                        const options = field_options(source);
                        for (options, 0..) |option, index| {
                            if (option_matches(option, default)) entry.choice_index = @intCast(index);
                        }
                    },
                    .password => {},
                }
            }
        }

        fn field_source(interaction: *const Interaction, role: EntryRole) ?Value {
            const value = interaction.value();
            return switch (role) {
                .form_field => |form_field| blk: {
                    const fields = array(field(value, "fields")) orelse break :blk null;
                    break :blk if (form_field.index < fields.len) fields[form_field.index] else null;
                },
                .elicitation_field => |form_field| blk: {
                    const properties = field(field(value, "requestedSchema") orelse .null, "properties") orelse break :blk null;
                    if (properties != .object or form_field.index >= properties.object.count()) break :blk null;
                    break :blk properties.object.values()[form_field.index];
                },
                else => null,
            };
        }

        fn field_key(interaction: *const Interaction, role: EntryRole) ?[]const u8 {
            const value = interaction.value();
            return switch (role) {
                .form_field => string(field(field_source(interaction, role) orelse return null, "id")),
                .elicitation_field => |form_field| blk: {
                    const properties = field(field(value, "requestedSchema") orelse .null, "properties") orelse break :blk null;
                    if (properties != .object or form_field.index >= properties.object.count()) break :blk null;
                    break :blk properties.object.keys()[form_field.index];
                },
                else => null,
            };
        }

        fn route_question(app: *App, event: input_action.TerminalInputEvent) !bool {
            const prompt = &app.surfaces.question_prompt;
            const action: question_prompt.Action = switch (event) {
                .paste_byte => return true,
                .raw => |raw| raw.question_action orelse
                    return !(raw.byte >= 0x80 and prompt.isFreeformSelected()),
                .action => |decoded| blk: {
                    if (decoded.question_action) |question_action| break :blk question_action;
                    switch (decoded.action) {
                        .toggle_full_transcript, .paste_start, .paste_end => return false,
                        .escape => break :blk .cancel,
                        // Plain arrows move inside a multiline freeform answer and
                        // leave it at its first or last row; history arrows always
                        // choose options.
                        .cursor_up, .cursor_down => {
                            const up = decoded.action == .cursor_up;
                            if (move_freeform_cursor_vertical(app, if (up) .up else .down)) {
                                request_modal(app);
                                return true;
                            }
                            break :blk .{ .move_choice = if (up) .previous else .next };
                        },
                        .history_up => break :blk .{ .move_choice = .previous },
                        .history_down => break :blk .{ .move_choice = .next },
                        .cursor_left, .word_left => {
                            if (prompt.retreatToPrevious() == .redraw) request_modal(app);
                            return true;
                        },
                        .mouse_wheel => |scroll| break :blk .{ .move_choice = if (scroll.direction == .up) .previous else .next },
                        else => return true,
                    }
                },
            };
            if (action == .cancel) {
                try cancel_interaction(app);
                return true;
            }
            if (try route_form_action(app, action)) return true;
            if (try toggle_multi(app, action)) return true;
            switch (try prompt.applyBounded(app.alloc, action, decision_input_limit)) {
                .none, .limit_exceeded => {},
                .redraw, .decision => request_modal(app),
                .cancelled => try cancel_interaction(app),
                .all_decided => try submit_question(app),
            }
            return true;
        }

        fn move_freeform_cursor_vertical(app: *App, direction: question_freeform_layout.Direction) bool {
            const prompt = &app.surfaces.question_prompt;
            const view = prompt.freeformCursorView() orelse return false;
            const movement = question_freeform_layout.moveCursor(
                view.buffer,
                view.cursor,
                question_freeform_layout.contentWidth(view.choice_index, app.shell.layout.cols),
                direction,
                view.preferred_column,
            );
            prompt.applyFreeformCursorMove(movement.cursor, movement.preferred_column);
            return movement.moved;
        }

        /// Multi-select entries toggle the chosen option; the trailing Done
        /// row confirms the set. Labels carry the check state.
        fn toggle_multi(app: *App, action: question_prompt.Action) !bool {
            const interaction = if (app.surfaces.interaction) |*value| value else return false;
            const prompt = &app.surfaces.question_prompt;
            const entry_index: usize = prompt.current_index;
            if (entry_index >= interaction.roles.items.len) return false;
            const option_count = multi_option_count(interaction.roles.items[entry_index]) orelse return false;
            const entry = &prompt.entries.items[entry_index];
            const target: usize = switch (action) {
                .submit => entry.choice_index,
                .select_ordinal => |ordinal| ordinal,
                else => return false,
            };
            if (target >= option_count) {
                // Done (or Other): require a selection unless Other is chosen.
                if (target == option_count and !any_toggled(interaction.toggles.items[entry_index].items)) return true;
                return false;
            }
            const toggles = interaction.toggles.items[entry_index].items;
            toggles[target] = !toggles[target];
            const label = entry.options.items[target].label;
            if (label.len >= 4 and (std.mem.startsWith(u8, label, "[ ] ") or std.mem.startsWith(u8, label, "[x] "))) {
                @constCast(label)[1] = if (toggles[target]) 'x' else ' ';
            }
            entry.choice_index = @intCast(target);
            request_modal(app);
            return true;
        }

        fn multi_option_count(role: EntryRole) ?usize {
            return switch (role) {
                .question => |question| if (question.multi) question.option_count else null,
                .choice => |choice| if (choice.multi) choice.option_count else null,
                else => null,
            };
        }

        fn route_form_action(app: *App, action: question_prompt.Action) !bool {
            const interaction = if (app.surfaces.interaction) |*value| value else return false;
            if (interaction.kind != .form) return false;
            const prompt = &app.surfaces.question_prompt;
            if (prompt.current_index >= interaction.roles.items.len) return false;
            const entry = &prompt.entries.items[prompt.current_index];
            const target: usize = switch (action) {
                .submit => entry.choice_index,
                .select_ordinal => |ordinal| ordinal,
                else => return false,
            };
            if (target >= entry.options.items.len) return false;
            const actions = array(field(interaction.value(), "actions")) orelse &.{};
            const selected = switch (interaction.roles.items[prompt.current_index]) {
                .form_field => |data| selected: {
                    if (target < data.option_count) return false;
                    var index = data.option_count;
                    for (actions) |candidate| {
                        if (std.mem.eql(u8, string(field(candidate, "role")) orelse "", "submit")) continue;
                        if (index == target) break :selected candidate;
                        index += 1;
                    }
                    return false;
                },
                .form_action => selected: {
                    if (actions.len == 0) {
                        var arena = std.heap.ArenaAllocator.init(app.alloc);
                        defer arena.deinit();
                        try respond_form(app, arena.allocator(), null, false);
                        return true;
                    }
                    if (target >= actions.len) return false;
                    break :selected actions[target];
                },
                else => return false,
            };
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            const partial = !std.mem.eql(u8, string(field(selected, "role")) orelse "", "submit");
            try respond_form(app, arena.allocator(), string(field(selected, "id")) orelse return false, partial);
            return true;
        }

        fn respond_form(app: *App, a: Allocator, action_id: ?[]const u8, partial: bool) !void {
            const interaction = if (app.surfaces.interaction) |*value| value else return;
            const prompt = &app.surfaces.question_prompt;
            var values: std.json.ObjectMap = .empty;
            for (interaction.roles.items, 0..) |role, entry_index| {
                const data = switch (role) {
                    .form_field => |data| data,
                    else => continue,
                };
                const key = field_key(interaction, role) orelse continue;
                const entry = &prompt.entries.items[entry_index];
                const typed: Value = if (partial) collected: {
                    const text = entry.freeform_buffer.items;
                    const index = entry.confirmed_choice_index orelse entry.choice_index;
                    switch (data.kind) {
                        .text, .password => break :collected .{ .string = text },
                        .number => {
                            const trimmed = std.mem.trim(u8, text, " \t");
                            if (std.fmt.parseInt(i64, trimmed, 10)) |number| break :collected .{ .integer = number } else |_| {}
                            if (std.fmt.parseFloat(f64, trimmed)) |number| break :collected .{ .float = number } else |_| {}
                            continue;
                        },
                        .bool => {
                            if (index >= data.option_count) continue;
                            break :collected .{ .bool = index == 0 };
                        },
                        .select => {
                            if (index >= data.option_count) continue;
                            const options = field_options(field_source(interaction, role) orelse continue);
                            if (index >= options.len) continue;
                            break :collected try option_value(a, options[index]);
                        },
                    }
                } else (try field_value(app, a, interaction, role, entry_index)) orelse return;
                if (!partial and (boolean(field(field_source(interaction, role) orelse .null, "required")) orelse false) and typed == .string and typed.string.len == 0) {
                    prompt.current_index = @intCast(entry_index);
                    try app.notice("warning", localized(app.locale, .required_field));
                    request_modal(app);
                    return;
                }
                try values.put(a, key, typed);
            }
            if (action_id) |id| try respond(app, .{ .values = Value{ .object = values }, .action = id }) else try respond(app, .{ .values = Value{ .object = values } });
            if (interaction.inflight != null) interaction.retain_form_draft = true;
        }

        fn reopen_editor(app: *App) void {
            const prompt = &app.surfaces.question_prompt;
            if (prompt.active and prompt.current_index >= prompt.entries.items.len and prompt.entries.items.len > 0) {
                prompt.current_index = 0;
            }
        }

        fn submit_question(app: *App) !void {
            const interaction = if (app.surfaces.interaction) |*value| value else return;
            const prompt = &app.surfaces.question_prompt;
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            const value = interaction.value();
            switch (interaction.kind) {
                .permission => {
                    const choices = array(field(value, "choices")) orelse return;
                    const index = confirmed_index(prompt, 0) orelse return;
                    if (index >= choices.len) return;
                    try respond_permission_choice(app, string(field(choices[index], "id")) orelse return, "");
                },
                .question => {
                    const questions = array(field(value, "questions")) orelse return;
                    var answers = std.json.Array.init(a);
                    for (interaction.roles.items, 0..) |role, entry_index| {
                        const question = role.question;
                        const source = questions[question.index];
                        const options = array(field(source, "options")) orelse &.{};
                        var answer: std.json.ObjectMap = .empty;
                        try answer.put(a, "id", .{ .string = string(field(source, "id")) orelse "" });
                        var selected = std.json.Array.init(a);
                        const index = confirmed_index(prompt, entry_index) orelse return;
                        const entry = &prompt.entries.items[entry_index];
                        if (question.multi) {
                            for (interaction.toggles.items[entry_index].items, 0..) |on, option| {
                                if (on) try selected.append(.{ .string = string(field(options[option], "id")) orelse "" });
                            }
                        } else if (index < question.option_count) {
                            try selected.append(.{ .string = string(field(options[index], "id")) orelse "" });
                        }
                        if (index < entry.options.items.len and entry.options.items[index].is_freeform_slot) {
                            try answer.put(a, "other", .{ .string = try a.dupe(u8, entry.confirmed_freeform_buffer.items) });
                        }
                        try answer.put(a, "selected", .{ .array = selected });
                        try answers.append(.{ .object = answer });
                    }
                    try respond(app, .{ .answers = Value{ .array = answers } });
                },
                .secret => {
                    // The secret slice stays in the masked prompt buffer, which
                    // is wiped when the prompt closes; transport wipes frames.
                    try respond(app, .{ .secret = prompt.entries.items[0].confirmed_freeform_buffer.items });
                },
                .confirm => switch (interaction.roles.items[0]) {
                    .confirm_typed => try respond(app, .{ .confirmed = true, .typed = prompt.entries.items[0].confirmed_freeform_buffer.items }),
                    else => try respond(app, .{ .confirmed = (confirmed_index(prompt, 0) orelse return) == 0 }),
                },
                .form => {
                    const actions = array(field(value, "actions")) orelse &.{};
                    const action_id: ?[]const u8 = selected: {
                        for (actions) |candidate| if (std.mem.eql(u8, string(field(candidate, "role")) orelse "", "submit")) break :selected string(field(candidate, "id"));
                        break :selected null;
                    };
                    if (actions.len != 0 and action_id == null) return;
                    try respond_form(app, a, action_id, false);
                },
                .choice => {
                    const options = array(field(value, "options")) orelse return;
                    const role = interaction.roles.items[0].choice;
                    var selected = std.json.Array.init(a);
                    if (role.multi) {
                        for (interaction.toggles.items[0].items, 0..) |on, option| {
                            if (on) try selected.append(.{ .string = string(field(options[option], "id")) orelse "" });
                        }
                    } else {
                        const index = confirmed_index(prompt, 0) orelse return;
                        if (index >= options.len) return;
                        try selected.append(.{ .string = string(field(options[index], "id")) orelse "" });
                    }
                    try respond(app, .{ .selected = Value{ .array = selected } });
                },
                .elicitation => {
                    if (interaction.roles.items.len > 0 and interaction.roles.items[0] == .elicitation_action) {
                        const index = confirmed_index(prompt, 0) orelse return;
                        try respond(app, .{ .action = switch (index) {
                            0 => "accept",
                            1 => "decline",
                            else => "cancel",
                        } });
                        return;
                    }
                    var content: std.json.ObjectMap = .empty;
                    for (interaction.roles.items, 0..) |role, entry_index| {
                        const key = field_key(interaction, role) orelse continue;
                        const typed = (try field_value(app, a, interaction, role, entry_index)) orelse return;
                        try content.put(a, key, typed);
                    }
                    try respond(app, .{ .action = "accept", .content = Value{ .object = content } });
                },
            }
        }

        fn confirmed_index(prompt: *const question_prompt.QuestionPrompt, entry_index: usize) ?usize {
            if (entry_index >= prompt.entries.items.len) return null;
            const index = prompt.entries.items[entry_index].confirmed_choice_index orelse return null;
            return index;
        }

        /// Typed field value; null leaves the editor open after a notice.
        fn field_value(app: *App, a: Allocator, interaction: *const Interaction, role: EntryRole, entry_index: usize) !?Value {
            const form_field = switch (role) {
                .form_field, .elicitation_field => |value| value,
                else => return null,
            };
            const prompt = &app.surfaces.question_prompt;
            const entry = &prompt.entries.items[entry_index];
            const text = entry.confirmed_freeform_buffer.items;
            switch (form_field.kind) {
                .text, .password => return .{ .string = text },
                .number => {
                    const trimmed = std.mem.trim(u8, text, " \t");
                    if (std.fmt.parseInt(i64, trimmed, 10)) |number| return .{ .integer = number } else |_| {}
                    if (std.fmt.parseFloat(f64, trimmed)) |number| return .{ .float = number } else |_| {}
                    prompt.current_index = @intCast(entry_index);
                    try app.notice("warning", localized(app.locale, .invalid_number));
                    request_modal(app);
                    return null;
                },
                .bool => return .{ .bool = (entry.confirmed_choice_index orelse 0) == 0 },
                .select => {
                    const source = field_source(interaction, role) orelse return null;
                    const options = field_options(source);
                    const index = entry.confirmed_choice_index orelse return null;
                    if (index >= options.len) return null;
                    return try option_value(a, options[index]);
                },
            }
        }

        fn respond(app: *App, value: anytype) !void {
            const interaction = if (app.surfaces.interaction) |*current| current else return;
            const session = app.session_id() orelse return;
            const id = app.send("_reirin/interaction/respond", .{
                .session_id = session,
                .interaction_id = interaction.id,
                .value = value,
            }) catch |err| switch (err) {
                error.ClientDisconnected, error.OutboundQueueFull, error.TooManyRequests => {
                    reopen_editor(app);
                    try app.notice("warning", localized(app.locale, .response_deferred));
                    request_modal(app);
                    return;
                },
                else => return err,
            };
            interaction.inflight = id;
            interaction.inflight_cancel = false;
            request_modal(app);
        }

        /// Explicit user cancellation only.
        fn cancel_interaction(app: *App) !void {
            app.surfaces.clearFormDraft(app.alloc);
            const interaction = if (app.surfaces.interaction) |*value| value else return;
            interaction.retain_form_draft = false;
            const session = app.session_id() orelse return;
            const id = app.send("_reirin/interaction/cancel", .{
                .session_id = session,
                .interaction_id = interaction.id,
            }) catch |err| switch (err) {
                error.ClientDisconnected, error.OutboundQueueFull, error.TooManyRequests => {
                    reopen_editor(app);
                    try app.notice("warning", localized(app.locale, .response_deferred));
                    return;
                },
                else => return err,
            };
            interaction.inflight = id;
            interaction.inflight_cancel = true;
            request_modal(app);
        }

        // -- composer borrowing --------------------------------------------

        fn release_composer(app: *App) !void {
            var saved = app.surfaces.composer orelse return;
            app.surfaces.composer = null;
            saved.restore(app.alloc, app.input_runtime.composerStashView());
            var deferred = app.surfaces.deferred_draft orelse return;
            app.surfaces.deferred_draft = null;
            defer deferred.deinit();
            if (!app.draft_dirty and app.draft_inflight == null and app.submit_inflight == null) try app.install_draft(deferred.value);
        }

        // -- visual viewer -------------------------------------------------

        fn find_visual_block(app: *App, visual_id: ?[]const u8) ?Value {
            const blocks = array(field(app.snapshot() orelse return null, "blocks")) orelse return null;
            var index = blocks.len;
            while (index > 0) {
                index -= 1;
                const block = blocks[index];
                if (!std.mem.eql(u8, string(field(block, "kind")) orelse "", "visual")) continue;
                const id = visual_id orelse return block;
                if (std.mem.eql(u8, string(field(block, "visual_id")) orelse "", id)) return block;
            }
            return null;
        }

        fn report_visual_failure(app: *App) !void {
            const err = app.surfaces.visual.failure orelse return;
            app.surfaces.visual.failure = null;
            telemetry.log(.warn, "ui", .{}, "visual viewer failed err={s}", .{@errorName(err)});
            try app.notice("error", localized(app.locale, .visual_failed));
        }

        fn set_visual_error(app: *App, visual_id: []const u8, message: []const u8) !void {
            const viewer = if (app.surfaces.visual.viewer) |*value| value else return;
            if (visual_id.len > 0 and !std.mem.eql(u8, viewer.visual_id, visual_id)) return;
            try viewer.setError(message);
            request_modal(app);
        }

        /// Applies a dispatch result or a store block: revision, state,
        /// scene (inline or as a blob), and error.
        fn adopt_visual_result(app: *App, value: Value) !void {
            const viewer = if (app.surfaces.visual.viewer) |*current| current else return;
            const rev = unsigned(field(value, "state_rev")) orelse viewer.state_rev;
            const closed = if (field(value, "closed")) |c| (c == .bool and c.bool) else false;
            const streaming = if (field(value, "streaming")) |st| (st == .bool and st.bool) else false;
            viewer.streaming = streaming and !closed;
            if (field(value, "state")) |state| {
                const json = try std.json.Stringify.valueAlloc(app.alloc, state, .{});
                if (viewer.state_json) |old| app.alloc.free(old);
                viewer.state_json = json;
            }
            if (field(value, "scene")) |scene| {
                const json = try std.json.Stringify.valueAlloc(app.alloc, scene, .{});
                defer app.alloc.free(json);
                if (rev != viewer.state_rev or !std.mem.eql(u8, json, viewer.scene_json)) try viewer.setScene(json, rev);
            } else if (string(field(value, "scene_blob_id"))) |blob_id| {
                if (rev != viewer.state_rev) try begin_visual_blob(app, .scene, blob_id, null, rev);
            } else viewer.state_rev = rev;
            try viewer.setError(string(field(value, "error")));
        }

        /// Transport loss keeps the viewer open with a banner; the request
        /// is simply not tracked.
        fn visual_send(app: *App, method: []const u8, params: anytype) !?u64 {
            return app.send(method, params) catch |err| switch (err) {
                error.ClientDisconnected, error.OutboundQueueFull, error.TooManyRequests => {
                    if (app.surfaces.visual.viewer) |*viewer| try viewer.setError(localized(app.locale, .visual_offline));
                    request_modal(app);
                    return null;
                },
                else => return err,
            };
        }

        fn begin_visual_blob(app: *App, purpose: @FieldType(VisualBlobRead, "purpose"), blob_id: []const u8, node_id: ?[]const u8, state_rev: u64) !void {
            const surface = &app.surfaces.visual;
            if (surface.blob_read) |*previous| previous.deinit(app.alloc);
            surface.blob_read = null;
            const owned_id = try app.alloc.dupe(u8, blob_id);
            errdefer app.alloc.free(owned_id);
            const owned_node = if (node_id) |node| try app.alloc.dupe(u8, node) else null;
            errdefer if (owned_node) |node| app.alloc.free(node);
            var read: VisualBlobRead = .{ .purpose = purpose, .blob_id = owned_id, .node_id = owned_node, .state_rev = state_rev };
            read.request = try visual_send(app, "_reirin/blob/get", .{ .blob_id = read.blob_id, .offset = @as(u64, 0), .length = blob_fetch.chunk_bytes }) orelse {
                read.deinit(app.alloc);
                return;
            };
            surface.blob_read = read;
        }

        /// Appends one `_reirin/blob/get` chunk; the last one becomes the
        /// scene or the raster sequence.
        fn apply_visual_blob(app: *App, result: Value) !void {
            const surface = &app.surfaces.visual;
            const read = &surface.blob_read.?;
            const data = string(field(result, "data_b64")) orelse return error.InvalidBlobResponse;
            const eof = boolean(field(result, "eof")) orelse return error.InvalidBlobResponse;
            const decoder = std.base64.standard.Decoder;
            const size = decoder.calcSizeForSlice(data) catch return error.InvalidBlobBase64;
            if (read.bytes.items.len + size > visual_blob_limit) return error.VisualBlobTooLarge;
            if (!eof and size == 0) return error.BlobNoProgress;
            try read.bytes.ensureUnusedCapacity(app.alloc, size);
            decoder.decode(read.bytes.unusedCapacitySlice()[0..size], data) catch return error.InvalidBlobBase64;
            read.bytes.items.len += size;
            if (!eof) {
                read.request = try visual_send(app, "_reirin/blob/get", .{ .blob_id = read.blob_id, .offset = @as(u64, read.bytes.items.len), .length = blob_fetch.chunk_bytes }) orelse {
                    read.deinit(app.alloc);
                    surface.blob_read = null;
                    return;
                };
                return;
            }
            var done = read.*;
            surface.blob_read = null;
            defer done.deinit(app.alloc);
            const viewer = if (surface.viewer) |*value| value else return;
            switch (done.purpose) {
                .scene => try viewer.setScene(done.bytes.items, done.state_rev),
                .raster => {
                    const seq = try done.bytes.toOwnedSlice(app.alloc);
                    viewer.setRaster(done.node_id orelse "", seq) catch |err| {
                        app.alloc.free(seq);
                        return err;
                    };
                },
            }
        }

        fn apply_visual_raster(app: *App, result: Value) !void {
            const surface = &app.surfaces.visual;
            const node = surface.pending_raster_node_id orelse return;
            surface.pending_raster_node_id = null;
            defer app.alloc.free(node);
            const viewer = if (surface.viewer) |*value| value else return;
            if (string(field(result, "data_base64"))) |data| {
                const decoder = std.base64.standard.Decoder;
                const size = decoder.calcSizeForSlice(data) catch return error.InvalidBlobBase64;
                if (size > visual_blob_limit) return error.VisualBlobTooLarge;
                const seq = try app.alloc.alloc(u8, size);
                errdefer app.alloc.free(seq);
                decoder.decode(seq, data) catch return error.InvalidBlobBase64;
                try viewer.setRaster(string(field(result, "node_id")) orelse node, seq);
            } else if (string(field(result, "blob_id"))) |blob_id| {
                try begin_visual_blob(app, .raster, blob_id, string(field(result, "node_id")) orelse node, viewer.state_rev);
            } else return error.InvalidRasterResponse;
        }

        fn apply_visual_response(app: *App, id: u64, result: Value) !bool {
            const surface = &app.surfaces.visual;
            if (surface.pending_submit_req == id) {
                surface.pending_submit_req = null;
                try close_visual_viewer(app);
                return true;
            }
            const handled = blk: {
                if (surface.pending_dispatch_req == id) {
                    surface.pending_dispatch_req = null;
                    break :blk adopt_visual_result(app, result);
                }
                if (surface.pending_query_req == id) {
                    surface.pending_query_req = null;
                    const source = surface.pending_query_source orelse break :blk {};
                    surface.pending_query_source = null;
                    defer app.alloc.free(source);
                    const viewer = if (surface.viewer) |*value| value else break :blk {};
                    const json = try std.json.Stringify.valueAlloc(app.alloc, result, .{});
                    defer app.alloc.free(json);
                    break :blk viewer.setQueryResult(string(field(result, "source")) orelse source, json);
                }
                if (surface.pending_raster_req == id) {
                    surface.pending_raster_req = null;
                    break :blk apply_visual_raster(app, result);
                }
                if (surface.blob_read) |read| if (read.request == id) break :blk apply_visual_blob(app, result);
                return false;
            };
            handled catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    if (surface.blob_read) |*read| if (read.request == id) {
                        read.deinit(app.alloc);
                        surface.blob_read = null;
                    };
                    telemetry.log(.warn, "ui", .{}, "visual response failed err={s}", .{@errorName(err)});
                    if (surface.viewer) |*viewer| try viewer.setError(localized(app.locale, .visual_request_failed));
                },
            };
            request_modal(app);
            return true;
        }

        fn apply_visual_request_failed(app: *App, id: u64, message: ?[]const u8) !bool {
            const surface = &app.surfaces.visual;
            if (surface.pending_dispatch_req == id) {
                surface.pending_dispatch_req = null;
            } else if (surface.pending_query_req == id) {
                surface.pending_query_req = null;
                if (surface.pending_query_source) |source| app.alloc.free(source);
                surface.pending_query_source = null;
            } else if (surface.pending_raster_req == id) {
                surface.pending_raster_req = null;
                if (surface.pending_raster_node_id) |node| app.alloc.free(node);
                surface.pending_raster_node_id = null;
            } else if (surface.pending_submit_req == id) {
                surface.pending_submit_req = null;
            } else if (if (surface.blob_read) |read| read.request == id else false) {
                surface.blob_read.?.deinit(app.alloc);
                surface.blob_read = null;
            } else return false;
            if (surface.viewer) |*viewer| try viewer.setError(message orelse localized(app.locale, .visual_request_failed));
            request_modal(app);
            return true;
        }

        fn render_visual_screen(app: *App, sample: motion.Sample) !render_request.CommittedMotion {
            const surface = &app.surfaces.visual;
            const viewer = if (surface.viewer) |*value| value else return error.VisualViewerMissing;
            viewer.locale = app.locale;
            const layout = app.shell.layout;
            try app_lifecycle.enterVisualViewerScreen(&app.terminal, &app.shell, &app.metrics);
            if (app.shell.shadow_vt) |grid| {
                if (grid.cols != layout.cols or grid.rows != layout.rows) try grid.resize(layout.cols, layout.rows);
            }
            const theme = if (sample.color == .none or !shared_theme.colorEnabled()) visual_draw.neutral_theme else shared_theme.current();
            const frame = try viewer.renderFrame(app.alloc, layout.rows, layout.cols, theme);
            defer frame.deinit(app.alloc);
            try app_lifecycle.writeLifecycleTerminalBytes(&app.shell, &app.metrics, frame.text_ansi);
            var written = frame.text_ansi.len;
            // Graphics bypass the shadow VT: Kitty APC and Sixel DCS must
            // never reach cell diffing.
            if (frame.overlay_graphics_raw) |raw| {
                try app.shell.stdout_file.writeStreamingAll(io_mod.getIo(), raw);
                record_tape.recordStdout(raw);
                app.metrics.ansi_bytes += raw.len;
                written += raw.len;
            }
            surface.painted_size = .{ .rows = layout.rows, .cols = layout.cols };
            if (frame.intent != .none) try execute_visual_intent(app, frame.intent);
            return .{ .bytes_written = written };
        }

        pub fn route_visual_viewer(app: *App, event: input_action.TerminalInputEvent) !bool {
            const surface = &app.surfaces.visual;
            const key: VisualKey = switch (event) {
                // A paste is captured and dropped: never view keys or composer.
                .paste_byte => return true,
                .raw => |raw| switch (raw.byte) {
                    3, visual_toggle_byte => {
                        try close_visual_viewer(app);
                        return true;
                    },
                    12 => {
                        surface.painted_size = null;
                        request_modal(app);
                        return true;
                    },
                    0x80...0xff => (visual_utf8_key(surface, raw.byte) orelse return true),
                    else => (visualByteKey(raw.byte) orelse return true),
                },
                .action => |decoded| switch (decoded.action) {
                    .remapped_byte => |byte| switch (byte) {
                        3, visual_toggle_byte => {
                            try close_visual_viewer(app);
                            return true;
                        },
                        else => (visualByteKey(byte) orelse return true),
                    },
                    .paste_start, .paste_end, .ignore => return true,
                    else => (visualActionKey(decoded.action) orelse return true),
                },
            };
            const viewer = if (surface.viewer) |*value| value else return true;
            viewer.locale = app.locale;
            const intent = try viewer.handleKey(app.alloc, key);
            defer intent.deinit(app.alloc);
            try execute_visual_intent(app, intent);
            return true;
        }

        fn visual_utf8_key(surface: *VisualViewerSurface, byte: u8) ?VisualKey {
            if (surface.utf8_len == 0) {
                const len = std.unicode.utf8ByteSequenceLength(byte) catch return null;
                if (len < 2) return null;
            } else if (byte & 0xc0 != 0x80) {
                surface.utf8_len = 0;
                return visual_utf8_key(surface, byte);
            }
            surface.utf8[surface.utf8_len] = byte;
            surface.utf8_len += 1;
            const need = std.unicode.utf8ByteSequenceLength(surface.utf8[0]) catch unreachable;
            if (surface.utf8_len < need) return null;
            surface.utf8_len = 0;
            const scalar = std.unicode.utf8Decode(surface.utf8[0..need]) catch return null;
            return .{ .key = .{ .char = scalar } };
        }

        /// Runs what the viewer asked for. Intent slices stay owned by the
        /// caller.
        fn execute_visual_intent(app: *App, intent: ui_visual.viewer.ViewerIntent) !void {
            const surface = &app.surfaces.visual;
            switch (intent) {
                .none => request_modal(app),
                .close => try close_visual_viewer(app),
                .dispatch => |dispatch| {
                    const viewer = &surface.viewer.?;
                    var arena = std.heap.ArenaAllocator.init(app.alloc);
                    defer arena.deinit();
                    const payload = try parse_payload(arena.allocator(), dispatch.payload_json);
                    const blk = find_visual_block(app, viewer.visual_id);
                    const is_live_visual = if (blk) |b|
                        (if (field(b, "streaming")) |st| (st == .bool and st.bool) else false) or
                            (if (field(b, "tick_ms")) |tm| (tm == .integer and tm.integer > 0) else false)
                    else
                        false;
                    surface.pending_dispatch_req = if (is_live_visual)
                        try visual_send(app, "_reirin/visual/dispatch", .{
                            .session_id = app.session_id(),
                            .visual_id = viewer.visual_id,
                            .event = dispatch.event,
                            .payload = payload,
                        })
                    else
                        try visual_send(app, "_reirin/visual/dispatch", .{
                            .session_id = app.session_id(),
                            .visual_id = viewer.visual_id,
                            .event = dispatch.event,
                            .payload = payload,
                            .base_rev = viewer.state_rev,
                        });
                    request_modal(app);
                },
                .query_source => |query| {
                    const viewer = &surface.viewer.?;
                    const source = try app.alloc.dupe(u8, query.source);
                    errdefer app.alloc.free(source);
                    const id = if (query.search.len > 0)
                        try visual_send(app, "_reirin/visual/query", .{ .session_id = app.session_id(), .visual_id = viewer.visual_id, .source = query.source, .search = query.search, .offset = @as(u64, query.offset), .limit = @as(u64, 100) })
                    else
                        try visual_send(app, "_reirin/visual/query", .{ .session_id = app.session_id(), .visual_id = viewer.visual_id, .source = query.source, .offset = @as(u64, query.offset), .limit = @as(u64, 100) });
                    if (surface.pending_query_source) |old| app.alloc.free(old);
                    surface.pending_query_source = null;
                    surface.pending_query_req = id;
                    if (id == null) app.alloc.free(source) else surface.pending_query_source = source;
                    request_modal(app);
                },
                .request_raster => |raster| {
                    const viewer = &surface.viewer.?;
                    const node = try app.alloc.dupe(u8, raster.node_id);
                    errdefer app.alloc.free(node);
                    const id = try visual_send(app, "_reirin/visual/raster", .{
                        .session_id = app.session_id(),
                        .visual_id = viewer.visual_id,
                        .node_id = raster.node_id,
                        .width_px = raster.width_px,
                        .height_px = raster.height_px,
                        .theme = if (ui_render.is_light) "light" else "dark",
                        .encoding = if (viewer.graphics_caps.kitty_graphics) "kitty" else "sixel",
                    });
                    if (surface.pending_raster_node_id) |old| app.alloc.free(old);
                    surface.pending_raster_node_id = null;
                    surface.pending_raster_req = id;
                    if (id == null) app.alloc.free(node) else surface.pending_raster_node_id = node;
                },
                .submit_action => |submit| try submit_visual_action(app, submit),
            }
        }

        /// Blocking visuals answer their host interaction; interactive ones
        /// queue a `visual_action` turn submit that leaves the composer
        /// draft untouched. Either way the viewer closes so the turn shows.
        fn submit_visual_action(app: *App, submit: @FieldType(ui_visual.viewer.ViewerIntent, "submit_action")) !void {
            const surface = &app.surfaces.visual;
            const viewer = &surface.viewer.?;
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            const payload = try parse_payload(a, submit.payload_json);
            var action: std.json.ObjectMap = .empty;
            try action.put(a, "visual_id", .{ .string = viewer.visual_id });
            try action.put(a, "state_rev", .{ .integer = std.math.cast(i64, viewer.state_rev) orelse std.math.maxInt(i64) });
            try action.put(a, "action_id", .{ .string = submit.action_id });
            try action.put(a, "label", .{ .string = submit.label });
            try action.put(a, "payload", payload);
            if (viewer.interaction_id) |interaction_id| {
                if (field(payload, "state")) |state| if (state == .object) try action.put(a, "values", state);
                surface.pending_submit_req = try visual_send(app, "_reirin/interaction/respond", .{
                    .session_id = app.session_id(),
                    .interaction_id = interaction_id,
                    .value = Value{ .object = action },
                });
                request_modal(app);
                return;
            }
            try app.submit_visual_action(if (app.running()) .steer else .prompt, .{ .object = action });
            try close_visual_viewer(app);
        }

        fn parse_payload(a: Allocator, json: []const u8) !Value {
            if (json.len == 0) return .{ .object = .empty };
            return std.json.parseFromSliceLeaky(Value, a, json, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .object = .empty },
            };
        }

        // -- crew ----------------------------------------------------------

        fn request_crew(app: *App, offset: usize) !void {
            const crew = &app.surfaces.crew;
            crew.request = try app.send("_reirin/crew/get", .{
                .workspace_root = app.workspace_root,
                .session_id = app.session_id(),
                .cemetery_offset = offset,
                .cemetery_limit = cemetery_limit,
            });
            crew.requested_offset = offset;
        }

        fn open_crew(app: *App) !void {
            if (app.terminal.alternate_screen_owner != .none) return error.AlternateScreenAlreadyOwned;
            const crew = &app.surfaces.crew;
            crew.view = .{};
            crew.plain = if (app.environment.get("TERM")) |term| std.mem.eql(u8, term, "dumb") else false;
            crew.painted_size = null;
            crew.cache.invalidate();
            crew.open = true;
            crew_view.normalizeSelection(&crew.view, &crew.picture.roster);
            request_modal(app);
        }

        /// Session crew events and attach refreshes replace the picture. Only
        /// an actual change repaints; the open cemetery window stays the
        /// user's page and is re-queried when the host revision moves.
        fn sync_crew_from_snapshot(app: *App) !void {
            if (!app.surfaces.crew.open) return;
            const snapshot = app.snapshot() orelse return;
            const crew = field(snapshot, "crew") orelse return;
            var hashing = std.Io.Writer.Allocating.init(app.alloc);
            defer hashing.deinit();
            try std.json.Stringify.value(crew, .{}, &hashing.writer);
            const hash = std.hash.Wyhash.hash(0, hashing.written());
            if (app.surfaces.crew.event_hash == hash) return;
            app.surfaces.crew.event_hash = hash;
            try adopt_crew(app, crew, .event);
        }

        fn report_crew_failure(app: *App) !void {
            const err = app.surfaces.crew.failure orelse return;
            app.surfaces.crew.failure = null;
            const body = try localized_text.format(.app_runtime, "crew_view_failed", &.{.{ .string = @errorName(err) }}).render(app.alloc, app.locale);
            defer app.alloc.free(body);
            try app.notice("error", body);
        }

        const CrewSource = enum { query, event };

        /// Replaces the cached crew picture; keeps selection by key.
        fn adopt_crew(app: *App, value: Value, source: CrewSource) !void {
            const crew = &app.surfaces.crew;
            const selected_key: crew_model.Text(72) = if (crew.picture.roster.len > 0)
                crew.picture.roster.items[@min(crew.view.selected, crew.picture.roster.len - 1)].key
            else
                .{};
            var picture: crew_model.Picture = .{};
            decode_picture(value, &picture);
            crew.picture = picture;
            crew.view.selected = crew.picture.roster.indexOfKey(selected_key.slice()) orelse 0;
            crew_view.normalizeSelection(&crew.view, &crew.picture.roster);
            const cemetery = field(value, "cemetery") orelse .null;
            const other_window = source == .event and crew.requested_offset != null and
                (unsigned(field(cemetery, "offset")) orelse 0) != crew.cemetery_offset;
            if (other_window) {
                // An event page describes another window: adopt health and
                // totals, and refetch the user's window when records changed.
                try adopt_cemetery_health(app, cemetery);
                const revision = unsigned(field(cemetery, "revision")) orelse 0;
                if (revision != crew.cemetery_revision) {
                    crew.cemetery_revision = revision;
                    crew.cemetery_total = unsigned(field(cemetery, "total")) orelse crew.cemetery_total;
                    if (crew.request == null) request_crew(app, crew.cemetery_offset) catch |err| switch (err) {
                        error.ClientDisconnected, error.OutboundQueueFull, error.TooManyRequests => {},
                        else => return err,
                    };
                }
            } else try adopt_cemetery(app, cemetery);
            crew.local = io_mod.localClock(io_mod.milliTimestamp());
            if (crew.open) try refresh_cemetery_window(app);
            request_modal(app);
        }

        /// Explicit source health: an unavailable cemetery is never an empty one.
        fn adopt_cemetery_health(app: *App, value: Value) !void {
            const crew = &app.surfaces.crew;
            if (crew.cemetery_error) |text| app.alloc.free(text);
            crew.cemetery_error = null;
            crew.cemetery_incomplete = false;
            if (value != .object) {
                crew.cemetery_error = try app.alloc.dupe(u8, "unavailable");
                return;
            }
            const source_error = string(field(value, "source_error"));
            if (!(boolean(field(value, "available")) orelse false)) {
                crew.cemetery_error = try app.alloc.dupe(u8, source_error orelse "unavailable");
            } else if (boolean(field(value, "incomplete")) orelse false) {
                crew.cemetery_incomplete = true;
                crew.cemetery_error = try app.alloc.dupe(u8, source_error orelse "incomplete");
            }
        }

        fn adopt_cemetery(app: *App, value: Value) !void {
            const crew = &app.surfaces.crew;
            try adopt_cemetery_health(app, value);
            crew.cemetery_entries.clearRetainingCapacity();
            if (value != .object) {
                crew.cemetery_total = 0;
                crew.cemetery_offset = 0;
                return;
            }
            for (array(field(value, "records")) orelse &.{}) |record| {
                try crew.cemetery_entries.append(app.alloc, decode_memorial(record));
            }
            crew.cemetery_revision = unsigned(field(value, "revision")) orelse 0;
            crew.cemetery_offset = unsigned(field(value, "offset")) orelse 0;
            crew.cemetery_total = @max(unsigned(field(value, "total")) orelse 0, crew.cemetery_offset + crew.cemetery_entries.items.len);
            crew.view.cemetery.selected = @min(crew.view.cemetery.selected, crew.cemetery_total -| 1);
            if (crew.cemetery_child.len > 0) {
                for (crew.cemetery_entries.items, 0..) |*entry, index| {
                    if (entry.sameIdentity(crew.cemetery_parent.slice(), crew.cemetery_child.slice())) {
                        crew.view.cemetery.selected = crew.cemetery_offset + index;
                        break;
                    }
                }
            }
            // A page outside the selection keeps the remembered identity.
            if (crew.cemetery().entry(crew.view.cemetery.selected) != null) crew.rememberCemeterySelection();
        }

        /// Requests the page holding the selection when it is outside the
        /// adopted window.
        fn refresh_cemetery_window(app: *App) !void {
            const crew = &app.surfaces.crew;
            if (crew.view.page != .cemetery or crew.request != null) return;
            const selected = crew.view.cemetery.selected;
            if (selected >= crew.cemetery_offset and selected < crew.cemetery_offset + crew.cemetery_entries.items.len) return;
            if (crew.cemetery_total == 0) return;
            const offset = selected / cemetery_limit * cemetery_limit;
            request_crew(app, offset) catch |err| switch (err) {
                error.ClientDisconnected, error.OutboundQueueFull, error.TooManyRequests => {},
                else => return err,
            };
        }

        fn render_crew_screen(app: *App, sample: motion.Sample) !render_request.CommittedMotion {
            const crew = &app.surfaces.crew;
            const layout = app.shell.layout;
            const size: CrewSurface.Size = .{ .rows = layout.rows, .cols = layout.cols };
            const clear = !app.terminal.crewViewScreenActive() or
                crew.painted_size == null or
                !std.meta.eql(crew.painted_size.?, size);
            crew.painted_size = null;
            try app_lifecycle.enterCrewViewScreen(&app.terminal, &app.shell, &app.metrics);
            if (app.shell.shadow_vt) |grid| {
                if (grid.cols != layout.cols or grid.rows != layout.rows) try grid.resize(layout.cols, layout.rows);
            }
            if (clear) crew.cache.invalidate();
            var picture = crew.picture;
            picture.awaiting_user = picture.awaiting_user or app.surfaces.interaction != null;
            const terminal_background = ui_render.terminalBackground();
            const frame = try crew_view.paint(app.alloc, &picture, crew.view, .{
                .locale = app.locale,
                .cols = layout.cols,
                .rows = layout.rows,
                .sample = sample,
                .clear = clear,
                .plain = crew.plain,
                .theme = .{
                    .light = ui_render.is_light,
                    .background = if (terminal_background) |rgb| .{ .r = rgb.r, .g = rgb.g, .b = rgb.b } else null,
                },
                .local = crew.local,
                .workspace_name = std.fs.path.basename(app.workspace_root),
                .cemetery = crew.cemetery(),
            }, &crew.cache);
            defer frame.deinit(app.alloc);
            try app_lifecycle.writeLifecycleTerminalBytes(&app.shell, &app.metrics, frame.bytes);
            crew.view.scroll = frame.scroll;
            crew.view.camera = frame.camera;
            crew.view.selected = frame.selected;
            crew.view.cemetery.scroll = frame.cemetery_scroll;
            crew.painted_size = size;
            return .{ .sample = sample, .deadline = frame.deadline, .bytes_written = frame.bytes.len };
        }

        fn route_crew(app: *App, event: input_action.TerminalInputEvent) !bool {
            switch (event) {
                // A paste is captured and dropped: never view keys or composer.
                .paste_byte => return true,
                .raw => |raw| try apply_crew(app, crewByteInput(raw.byte)),
                .action => |decoded| switch (decoded.action) {
                    .remapped_byte => |byte| try apply_crew(app, crewByteInput(byte)),
                    .paste_start, .paste_end, .ignore => {},
                    else => try apply_crew(app, crewActionInput(decoded.action)),
                },
            }
            return true;
        }

        fn close_crew(app: *App) !void {
            _ = try crew_dismiss(app);
            app.shell.render_requests.request(.footer);
        }

        fn apply_crew(app: *App, command: CrewCommand) !void {
            if (command == .other) return;
            const crew = &app.surfaces.crew;
            // A waiting decision answers only after the view closes.
            if (crew.picture.awaiting_user or app.surfaces.interaction != null) {
                switch (command) {
                    .close, .activate, .back => return close_crew(app),
                    .redraw => {},
                    else => return,
                }
            }
            const layout = app.shell.layout;
            const sample = app.shell.render_requests.sampleAt(io_mod.awakeMillis());
            const plain = crew.plain or sample.color == .none;
            if (crew.view.page == .cemetery) {
                var handled = true;
                const c = crew.cemetery();
                const scrolling = crew.view.cemetery.detail or crew.view.help;
                switch (command) {
                    .up, .down, .left, .right => {
                        crew.view.cemetery.selected = crew_view.cemeteryMove(crew.view, crewMoveDirection(command), layout.cols, layout.rows, plain, c.total);
                        crew.view.cemetery.scroll = 0;
                    },
                    .scroll_up, .scroll_down => {
                        if (scrolling) {
                            const step = crew_view.pageRows(layout.cols, layout.rows, plain);
                            if (command == .scroll_up) crew.view.cemetery.scroll -|= step else crew.view.cemetery.scroll +|= step;
                        } else {
                            const step = crew_view.cemeteryCapacity(layout.cols, layout.rows, plain);
                            crew.view.cemetery.selected = if (command == .scroll_up) crew.view.cemetery.selected -| step else @min(crew.view.cemetery.selected +| step, c.total -| 1);
                        }
                    },
                    .home, .end => {
                        if (scrolling) crew.view.cemetery.scroll = if (command == .home) 0 else std.math.maxInt(u16) else crew.view.cemetery.selected = if (command == .home) 0 else c.total -| 1;
                    },
                    .pan_up, .pan_down, .pan_left, .pan_right, .follow, .next_active => {},
                    else => handled = false,
                }
                if (handled) {
                    crew.rememberCemeterySelection();
                    try refresh_cemetery_window(app);
                    request_modal(app);
                    return;
                }
            }
            switch (command) {
                .other => unreachable,
                .close => return close_crew(app),
                .back => if (crew.back()) return close_crew(app),
                .redraw => crew.painted_size = null,
                .help => {
                    crew.view.help = !crew.view.help;
                    // Help and the page beneath it share one scroll offset.
                    crew.view.scroll = 0;
                    if (crew.view.page == .cemetery) crew.view.cemetery.scroll = 0;
                },
                .activate => if (!crew.view.help) {
                    if (crew.view.page == .cemetery) {
                        // Incomplete pages keep readable records; an unavailable source has none.
                        if ((crew.cemetery_error == null or crew.cemetery_incomplete) and crew.cemetery().total > 0) {
                            crew.view.cemetery.detail = !crew.view.cemetery.detail;
                            crew.view.cemetery.scroll = 0;
                        }
                    } else crew.view.detail = !crew.view.detail;
                },
                .next_page, .previous_page => crew.cyclePage(command == .next_page),
                .page_fortress => crew.showPage(.fortress),
                .page_party => crew.showPage(.party),
                .page_quests => crew.showPage(.quests),
                .page_hall => crew.showPage(.hall),
                .page_cemetery => crew.showPage(.cemetery),
                .scroll_up => crew.view.scroll -|= crew_view.pageRows(layout.cols, layout.rows, plain),
                .scroll_down => crew.view.scroll +|= crew_view.pageRows(layout.cols, layout.rows, plain),
                .home => crew.view.scroll = 0,
                .end => crew.view.scroll = std.math.maxInt(u16),
                .up, .down, .left, .right => {
                    const selected = crew_view.move(&crew.picture, crew.view, crewMoveDirection(command), layout.cols, layout.rows, plain);
                    if (selected != crew.view.selected) crew.view.scroll = 0;
                    crew.view.selected = selected;
                },
                .pan_up, .pan_down, .pan_left, .pan_right => crew_view.pan(&crew.view, crewMoveDirection(command), layout.cols, layout.rows, sample),
                .follow => crew_view.follow(&crew.view),
                .next_active => if (crew.view.page == .fortress or crew.view.page == .party) {
                    const selected = crew_view.nextActive(&crew.picture, crew.view.selected);
                    if (selected != crew.view.selected) crew.view.scroll = 0;
                    crew.view.selected = selected;
                },
            }
            try refresh_cemetery_window(app);
            request_modal(app);
        }
    };
}

// ---------------------------------------------------------------------------
// Crew wire decoding (CrewSnapshot -> core crew model)

fn decode_picture(value: Value, picture: *crew_model.Picture) void {
    picture.* = .{};
    picture.now_wall_ms = signed(field(value, "sampled_at_ms")) orelse 0;
    picture.awaiting_user = boolean(field(value, "awaiting_user")) orelse false;
    for (array(field(value, "employees")) orelse &.{}) |item| {
        var employee: crew_model.Employee = .{ .kind = enum_field(crew_model.Kind, item, "kind") orelse .subagent_run };
        employee.key.set(string(field(item, "id")) orelse "");
        employee.name.set(string(field(item, "name")) orelse "");
        employee.state = enum_field(crew_model.State, item, "state") orelse .idle;
        employee.room = enum_field(crew_model.Room, item, "facility") orelse .bullpen;
        employee.from_room = employee.room;
        employee.tool = enum_field(crew_model.ToolFamily, item, "tool") orelse .none;
        employee.task.set(string(field(item, "task")) orelse "");
        employee.activity.set(string(field(item, "activity")) orelse "");
        employee.latest.set(string(field(item, "latest")) orelse "");
        employee.started_ms = signed(field(item, "started_ms")) orelse 0;
        employee.ended_ms = signed(field(item, "ended_ms")) orelse 0;
        employee.steps = @intCast(@min(unsigned(field(item, "steps")) orelse 0, std.math.maxInt(u32)));
        employee.failed_steps = @intCast(@min(unsigned(field(item, "failed_steps")) orelse 0, std.math.maxInt(u32)));
        employee.tokens = unsigned(field(item, "tokens")) orelse 0;
        picture.roster.append(employee);
    }
    picture.roster.hidden +|= @intCast(@min(unsigned(field(value, "hidden_employees")) orelse 0, std.math.maxInt(u16)));
    const mission = field(value, "mission") orelse .null;
    picture.mission.active = boolean(field(mission, "active")) orelse false;
    picture.mission.goal.set(string(field(mission, "goal")) orelse "");
    for (array(field(mission, "stages")) orelse &.{}) |stage| {
        if (picture.mission.stage_count == crew_model.max_stages) break;
        var decoded: crew_model.Stage = .{};
        decoded.key.set(string(field(stage, "id")) orelse "");
        decoded.label.set(string(field(stage, "label")) orelse "");
        decoded.state = enum_field(crew_model.StageState, stage, "state") orelse .pending;
        picture.mission.stages[picture.mission.stage_count] = decoded;
        picture.mission.stage_count += 1;
    }
    picture.mission.started_ms = signed(field(mission, "started_ms")) orelse 0;
    inline for (.{ "xp", "tool_calls", "failed_tools", "tests_fixed", "stages_cleared", "files_committed", "approvals" }) |name| {
        @field(picture.mission, name) = @intCast(@min(unsigned(field(mission, name)) orelse 0, std.math.maxInt(u32)));
    }
    const services = field(value, "services") orelse .null;
    picture.services = .{
        .turn_running = boolean(field(services, "turn_running")) orelse false,
        .planner = enum_field(crew_model.State, services, "planner") orelse .off,
    };
    const standing = &picture.standing;
    standing.xp = unsigned(field(value, "xp")) orelse 0;
    standing.streak = @intCast(@min(unsigned(field(value, "streak")) orelse 0, std.math.maxInt(u32)));
    const counters = field(value, "counters") orelse .null;
    inline for (std.meta.fields(crew_rules.Counters)) |counter| {
        @field(standing.counters, counter.name) = unsigned(field(counters, counter.name)) orelse 0;
    }
    for (array(field(value, "achievements")) orelse &.{}) |achievement| {
        const id = crew_rules.achievementByKey(string(field(achievement, "id")) orelse continue) orelse continue;
        standing.unlocked[@intFromEnum(id)] = signed(field(achievement, "unlocked_at_ms")) orelse 0;
    }
    for (array(field(value, "recent_awards")) orelse &.{}) |award| {
        if (standing.award_count == crew_model.max_awards) break;
        const kind = enum_field(crew_rules.FactKind, award, "kind") orelse continue;
        var decoded: crew_model.Award = .{ .kind = kind, .xp = @intCast(@min(unsigned(field(award, "xp")) orelse 0, std.math.maxInt(u32))) };
        decoded.label.set(string(field(award, "label")) orelse "");
        decoded.at_ms = signed(field(award, "at_ms")) orelse 0;
        standing.awards[standing.award_count] = decoded;
        standing.award_count += 1;
    }
}

fn decode_memorial(record: Value) crew_memorial.Entry {
    var entry: crew_memorial.Entry = .{ .outcome = enum_field(crew_memorial.Outcome, record, "outcome") orelse .interrupted };
    entry.parent_id.set(string(field(record, "parent_id")) orelse "");
    entry.child_id.set(string(field(record, "child_id")) orelse "");
    entry.name.set(string(field(record, "name")) orelse "");
    entry.root_turn_id = unsigned(field(record, "root_turn_id")) orelse 0;
    entry.work_id.set(string(field(record, "work_id")) orelse "");
    entry.work_generation = unsigned(field(record, "work_generation")) orelse 0;
    entry.ended_at_ms = signed(field(record, "ended_at_ms"));
    if (field(record, "memorial")) |memorial| {
        if (memorial == .object) {
            var report: crew_memorial.Report = .{};
            report.cause.set(string(field(memorial, "cause")) orelse "");
            report.bio.set(string(field(memorial, "bio")) orelse "");
            report.last_words.set(string(field(memorial, "last_words")) orelse "");
            entry.report = report;
        }
    }
    return entry;
}

// ---------------------------------------------------------------------------
// Interaction text helpers

/// `{title}  {step}` then the description on its own line. Labels are
/// semantic wire text; all layout is composed here. Hosts may repeat the
/// title as the step prompt (admission skip, single-question batches), so an
/// identical step is shown once.
fn wizard_text(a: Allocator, title: []const u8, step: []const u8, description: ?[]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, title);
    if (step.len > 0 and !std.mem.eql(u8, step, title)) {
        if (out.items.len > 0) try out.appendSlice(a, "  ");
        try out.appendSlice(a, step);
    }
    if (description) |text| {
        if (text.len > 0) {
            if (out.items.len > 0) try out.append(a, '\n');
            try out.appendSlice(a, text);
        }
    }
    return out.items;
}

fn append_line(a: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    if (text.len == 0) return;
    if (out.items.len > 0) try out.append(a, '\n');
    try out.appendSlice(a, text);
}

fn origin_label(interaction: Value) ?[]const u8 {
    const origin = field(interaction, "origin") orelse return null;
    return string(field(origin, "label"));
}

fn option_list(a: Allocator, options: []const Value, multi: bool, extra: ?[]const u8, locale: i18n.Locale) ![]const types.QuestionOption {
    var out: std.ArrayList(types.QuestionOption) = .empty;
    for (options) |option| {
        const label = string(field(option, "label")) orelse string(field(option, "id")) orelse "";
        try out.append(a, .{
            .label = if (multi) try std.fmt.allocPrint(a, "[ ] {s}", .{label}) else label,
            .description = string(field(option, "description")),
        });
    }
    if (multi) try out.append(a, .{ .label = localized(locale, .done) });
    if (extra) |label| try out.append(a, .{ .label = label });
    return out.items;
}

fn field_entry(a: Allocator, prompt_text: []const u8, kind: FieldType, options: ?Value, locale: i18n.Locale) !types.QuestionBatchEntry {
    return switch (kind) {
        .text, .number => .{ .question = prompt_text, .options = &.{}, .submission = .input },
        .password => .{ .question = prompt_text, .options = &.{}, .submission = .input, .masked = true },
        .bool => blk: {
            const choices = try a.alloc(types.QuestionOption, 2);
            choices[0] = .{ .label = localized(locale, .on) };
            choices[1] = .{ .label = localized(locale, .off) };
            break :blk .{ .question = prompt_text, .options = choices, .submission = .choice };
        },
        .select => blk: {
            const list = if (options) |value| switch (value) {
                .array => |items| items.items,
                else => &.{},
            } else &.{};
            var choices: std.ArrayList(types.QuestionOption) = .empty;
            for (list) |option| {
                const label = string(option) orelse string(field(option, "label")) orelse string(field(option, "title")) orelse string(field(option, "value")) orelse string(field(option, "id")) orelse string(field(option, "const")) orelse "";
                try choices.append(a, .{ .label = label, .description = string(field(option, "description")) });
            }
            break :blk .{ .question = prompt_text, .options = choices.items, .submission = .choice };
        },
    };
}

fn field_options(source: Value) []const Value {
    return array(field(source, "options")) orelse array(field(source, "enum")) orelse array(field(source, "oneOf")) orelse &.{};
}

/// One `label  value` row per review row with values aligned at the widest
/// label, the same shape as the /login panel.
fn review_description(a: Allocator, value: Value) !?[]const u8 {
    const description = string(field(value, "description"));
    const rows = array(field(value, "review_rows")) orelse return description;
    if (rows.len == 0) return description;
    var label_width: usize = 0;
    for (rows) |row| label_width = @max(label_width, display_width.visibleWidth(string(field(row, "label")) orelse ""));
    var text: std.ArrayList(u8) = .empty;
    if (description) |body| try text.appendSlice(a, body);
    for (rows) |row| {
        const label = string(field(row, "label")) orelse "";
        if (text.items.len != 0) try text.append(a, '\n');
        try text.appendSlice(a, label);
        try text.appendNTimes(a, ' ', label_width - display_width.visibleWidth(label) + 2);
        try text.appendSlice(a, string(field(row, "value")) orelse "");
    }
    return text.items;
}

fn option_identity(option: Value) Value {
    return field(option, "value") orelse field(option, "id") orelse field(option, "const") orelse option;
}

fn option_value(a: Allocator, option: Value) !Value {
    _ = a;
    if (option == .string) return option;
    if (field(option, "value")) |value| return value;
    if (field(option, "id")) |value| return value;
    if (field(option, "const")) |value| return value;
    return option;
}

fn option_matches(option: Value, default: Value) bool {
    const expected = string(default) orelse return false;
    if (string(option)) |text| return std.mem.eql(u8, text, expected);
    inline for (.{ "value", "id", "const" }) |key| {
        if (string(field(option, key))) |text| return std.mem.eql(u8, text, expected);
    }
    return false;
}

fn any_toggled(toggles: []const bool) bool {
    for (toggles) |on| if (on) return true;
    return false;
}

const Text = enum { response_failed, response_deferred, crew_failed, amendment_kept, cancel, confirm, accept, decline, done, on, off, invalid_number, required_field, type_to_confirm, visual_none, visual_missing, visual_failed, visual_closed, visual_offline, visual_request_failed };

fn localized(locale: i18n.Locale, text: Text) []const u8 {
    return switch (text) {
        .amendment_kept => switch (locale) {
            .en => "Another window answered this approval. Your unsent feedback was moved to the composer.",
            .zh => "另一个窗口已答复此审批。你未发送的反馈已移到输入框。",
            .ja => "別のウィンドウがこの承認に回答しました。未送信のフィードバックは入力欄に移しました。",
        },
        .response_failed => switch (locale) {
            .en => "The answer was not accepted. Edit it and try again.",
            .zh => "答复未被接受，请修改后重试。",
            .ja => "回答は受け付けられませんでした。修正して再試行してください。",
        },
        .response_deferred => switch (locale) {
            .en => "Not connected to the daemon. Your answer is kept; submit it again after reconnecting.",
            .zh => "未连接到守护进程。答复已保留，重新连接后请再次提交。",
            .ja => "デーモンに接続されていません。回答は保持されています。再接続後にもう一度送信してください。",
        },
        .crew_failed => switch (locale) {
            .en => "The crew view could not be shown.",
            .zh => "无法显示团队视图。",
            .ja => "クルー表示を表示できませんでした。",
        },
        .cancel => switch (locale) {
            .en => "Cancel",
            .zh => "取消",
            .ja => "キャンセル",
        },
        .confirm => switch (locale) {
            .en => "Confirm",
            .zh => "确认",
            .ja => "確認",
        },
        .accept => switch (locale) {
            .en => "Accept",
            .zh => "接受",
            .ja => "承認",
        },
        .decline => switch (locale) {
            .en => "Decline",
            .zh => "拒绝",
            .ja => "拒否",
        },
        .done => switch (locale) {
            .en => "Done",
            .zh => "完成",
            .ja => "完了",
        },
        .on => switch (locale) {
            .en => "On",
            .zh => "开",
            .ja => "オン",
        },
        .off => switch (locale) {
            .en => "Off",
            .zh => "关",
            .ja => "オフ",
        },
        .invalid_number => switch (locale) {
            .en => "Enter a number.",
            .zh => "请输入数字。",
            .ja => "数値を入力してください。",
        },
        .required_field => switch (locale) {
            .en => "Enter a value for this required field.",
            .zh => "请输入此必填字段。",
            .ja => "必須項目を入力してください。",
        },
        .visual_none => switch (locale) {
            .en => "No views yet.",
            .zh => "还没有视图。",
            .ja => "まだビューがありません。",
        },
        .visual_missing => switch (locale) {
            .en => "View not found.",
            .zh => "找不到该视图。",
            .ja => "ビューが見つかりません。",
        },
        .visual_failed => switch (locale) {
            .en => "Could not open the view.",
            .zh => "无法打开视图。",
            .ja => "ビューを開けませんでした。",
        },
        .visual_closed => switch (locale) {
            .en => "This view is closed.",
            .zh => "此视图已关闭。",
            .ja => "このビューは閉じられています。",
        },
        .visual_offline => switch (locale) {
            .en => "Disconnected. Try again after reconnecting.",
            .zh => "连接已断开，请重新连接后重试。",
            .ja => "接続が切れました。再接続後にもう一度お試しください。",
        },
        .visual_request_failed => switch (locale) {
            .en => "Action failed.",
            .zh => "操作失败。",
            .ja => "操作に失敗しました。",
        },
        .type_to_confirm => switch (locale) {
            .en => "Type to confirm:",
            .zh => "输入以确认：",
            .ja => "確認のため入力：",
        },
    };
}

// ---------------------------------------------------------------------------
// JSON helpers

fn field(value: Value, key: []const u8) ?Value {
    return if (value == .object) value.object.get(key) else null;
}

fn string(value: ?Value) ?[]const u8 {
    const present = value orelse return null;
    return if (present == .string) present.string else null;
}

fn boolean(value: ?Value) ?bool {
    const present = value orelse return null;
    return if (present == .bool) present.bool else null;
}

fn array(value: ?Value) ?[]const Value {
    const present = value orelse return null;
    return if (present == .array) present.array.items else null;
}

fn unsigned(value: ?Value) ?u64 {
    const present = value orelse return null;
    return switch (present) {
        .integer => |number| std.math.cast(u64, number),
        .number_string => |number| std.fmt.parseInt(u64, number, 10) catch null,
        else => null,
    };
}

fn signed(value: ?Value) ?i64 {
    const present = value orelse return null;
    return switch (present) {
        .integer => |number| number,
        .number_string => |number| std.fmt.parseInt(i64, number, 10) catch null,
        else => null,
    };
}

fn enum_field(comptime E: type, value: Value, key: []const u8) ?E {
    return std.meta.stringToEnum(E, string(field(value, key)) orelse return null);
}

fn clone_value(alloc: Allocator, value: Value) !OwnedValue {
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    return std.json.parseFromSlice(Value, alloc, out.written(), .{ .allocate = .alloc_always });
}

test "wizard_text shows a step that repeats the title once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Checking intent…", try wizard_text(a, "Checking intent…", "Checking intent…", null));
    try std.testing.expectEqualStrings("Who uses it?\nDetails", try wizard_text(a, "Who uses it?", "Who uses it?", "Details"));
    try std.testing.expectEqualStrings("Gateway login  Log in or register", try wizard_text(a, "Gateway login", "Log in or register", null));
    try std.testing.expectEqualStrings("Step", try wizard_text(a, "", "Step", null));
}
