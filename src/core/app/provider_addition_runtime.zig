const app_state = @import("app_state.zig");
const std = @import("std");
const app_locale = @import("app_locale.zig");
const messages = @import("../i18n/messages/app_settings.zig");
const config_runtime = @import("../config/config_runtime.zig");
const types = @import("../shared/types.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const input_limit_rejection = @import("../input/input_limit_rejection.zig");
const i18n = @import("../i18n/i18n.zig");
const display_width = @import("../shared/display_width.zig");

const interactions = @import("../host/interactions.zig");
const localized = @import("../i18n/localized_text.zig");
const LocalizedText = localized.LocalizedText;
const provider_addition = @import("../config/provider_addition.zig");

pub const StepPresentation = struct { title: LocalizedText, label: LocalizedText, description: ?LocalizedText, review_rows: ?[]const interactions.ReviewRow = null };

fn stepLabel(step: provider_addition.Step) messages.Msg {
    return switch (step) {
        .name => .provider_name,
        .protocol => .provider_protocol,
        .base_url => .provider_base_url,
        .auth => .provider_auth,
        .api_key => .provider_api_key,
        .confirm => .provider_confirm,
    };
}

fn authName(auth: @FieldType(provider_addition.Draft, "auth")) []const u8 {
    return switch (auth) {
        .none => "none",
        .bearer => "bearer",
        .x_api_key => "x-api-key",
    };
}

fn nativeMessage(locale: i18n.Locale, id: messages.Msg) []const u8 {
    return switch (id) {
        inline else => |msg| messages.text(locale, msg),
    };
}

fn stepDescription(draft: *const provider_addition.Draft) ?messages.Msg {
    return switch (draft.step.?) {
        .name => .provider_name_description,
        .protocol => .provider_protocol_description,
        .auth => .provider_auth_description,
        .base_url => if (draft.protocol == .@"anthropic-messages") .provider_anthropic_url_description else .provider_base_url_description,
        .api_key => .provider_api_key_description,
        else => null,
    };
}

/// Semantic wizard metadata owns its values in alloc, independently of the draft.
pub fn stepPresentation(alloc: std.mem.Allocator, draft: *const provider_addition.Draft) !StepPresentation {
    const description = if (stepDescription(draft)) |id| localized.text(.app_settings, @tagName(id)) else null;
    return .{ .title = localized.text(.app_settings, "provider_title"), .label = localized.text(.app_settings, @tagName(stepLabel(draft.step.?))), .description = description, .review_rows = if (draft.step == .confirm) try reviewRows(alloc, draft) else null };
}

pub fn reviewRows(alloc: std.mem.Allocator, draft: *const provider_addition.Draft) ![]const interactions.ReviewRow {
    const addition = draft.addition();
    var auth_value: LocalizedText = .{ .literal = authName(draft.auth) };
    if (draft.apiKey() != null) {
        var buffer: [32]u8 = undefined;
        const hint = try alloc.dupe(u8, draft.keyHint(&buffer));
        auth_value = try localized.formatTuple(alloc, .app_settings, "provider_auth_key_summary", .{ authName(draft.auth), hint });
    }
    const rows = try alloc.alloc(interactions.ReviewRow, 4);
    rows[0] = .{ .label = localized.text(.app_settings, "confirm_name"), .value = .{ .literal = try alloc.dupe(u8, addition.id) } };
    rows[1] = .{ .label = localized.text(.app_settings, "confirm_protocol"), .value = .{ .literal = @tagName(addition.protocol) } };
    rows[2] = .{ .label = localized.text(.app_settings, "confirm_base_url"), .value = .{ .literal = try alloc.dupe(u8, addition.base_url) } };
    rows[3] = .{ .label = localized.text(.app_settings, "confirm_auth"), .value = auth_value };
    return rows;
}

/// Footer-only layout and key chrome. Never put this composed text on the wire.
pub fn nativeStepText(alloc: std.mem.Allocator, locale: i18n.Locale, draft: *const provider_addition.Draft) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const writer = &out.writer;
    try writer.print("{s}  {s}", .{ messages.text(locale, .provider_title), nativeMessage(locale, stepLabel(draft.step.?)) });
    if (draft.step == .confirm) {
        try confirmRows(writer, locale, draft);
    } else if (stepDescription(draft)) |id| {
        try writer.writeByte('\n');
        try writer.writeAll(nativeMessage(locale, id));
    }
    return out.toOwnedSlice();
}

/// One `label  value` row per field with values aligned at the widest
/// localized label, the same shape as the /login panel.
fn confirmRows(writer: *std.Io.Writer, locale: i18n.Locale, draft: *const provider_addition.Draft) !void {
    const addition = draft.addition();
    var hint_buf: [32]u8 = undefined;
    const Row = struct { label: []const u8, value: []const u8 };
    const rows = [_]Row{
        .{ .label = messages.text(locale, .confirm_name), .value = addition.id },
        .{ .label = messages.text(locale, .confirm_protocol), .value = @tagName(addition.protocol) },
        .{ .label = messages.text(locale, .confirm_base_url), .value = addition.base_url },
        .{ .label = messages.text(locale, .confirm_auth), .value = authName(draft.auth) },
    };
    var label_width: usize = 0;
    for (rows) |row| label_width = @max(label_width, display_width.visibleWidth(row.label));
    for (rows, 0..) |row, index| {
        try writer.writeByte('\n');
        try writer.writeAll(row.label);
        try writer.splatByteAll(' ', label_width - display_width.visibleWidth(row.label) + 2);
        try writer.writeAll(row.value);
        if (index != 3) continue;
        if (draft.apiKey() != null) {
            try messages.format(writer, locale, .key_hint, .{draft.keyHint(&hint_buf)});
        }
    }
}

/// The localized reason the wizard and the desktop form show for a rejected
/// provider field or save.
pub fn errorText(err: anyerror) LocalizedText {
    if (messages.modelDiscoveryError(err)) |id| return localized.text(.app_settings, @tagName(id));
    const id: messages.Msg = switch (err) {
        error.InvalidProviderId => .invalid_provider_id,
        error.ReservedProviderId => .reserved_provider_id,
        error.ProviderAlreadyExists => .provider_exists,
        error.InvalidBaseUrl => .invalid_base_url,
        error.InsecureBaseUrl => .insecure_base_url,
        error.MissingApiKey => .missing_api_key,
        error.InvalidApiKey => .invalid_api_key,
        error.PrivateStatePermissionsUnsupported, error.DurablePathUnsafe => .private_key_directory,
        error.LockBusy, error.ProviderKeyStoreTooLarge, error.InvalidProviderKeyStore => .key_store_failed,
        error.InvalidModelId => .invalid_model_id,
        error.LimitExceeded => .provider_limit,
        else => .provider_add_failed,
    };
    return localized.text(.app_settings, @tagName(id));
}

pub fn isActive(app: anytype) bool {
    if (comptime !@hasField(app_state.Type(@TypeOf(app.*)), "provider_selection")) return false;
    if (comptime !@hasField(@TypeOf(app_state.state(&app).provider_selection), "addition_draft")) return false;
    return app_state.state(&app).provider_selection.addition_draft.step != null;
}

pub fn Runtime(comptime App: type) type {
    return struct {
        pub fn start(app: *App) !void {
            if (comptime !runtime_profile.allows(App, .native_auth)) return;
            if (busy(app)) {
                try notice(app, .warning, localized.text(.app_settings, "provider_finish_work"));
                return;
            }
            app_state.state(&app).provider_selection.addition_draft.open();
            errdefer close(app);
            if (comptime @hasField(App, "input_runtime")) app.input_runtime.inputResetState().clearCurrent(app.alloc);
            try show(app);
        }

        pub fn cancel(app: *App) !void {
            close(app);
            try notice(app, .neutral, localized.text(.app_settings, "provider_cancelled"));
        }

        fn close(app: *App) void {
            app_state.state(&app).provider_selection.addition_interaction.cancel();
            app_state.state(&app).provider_selection.addition_draft.close();
            if (comptime @hasField(App, "question_prompt")) app.question_prompt.discard(app.alloc, "provider_addition_closed");
            if (comptime @hasField(App, "input_runtime")) app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
            render(app);
        }

        pub fn submit(app: *App) !void {
            const entry = &app.question_prompt.entries.items[0];
            const index = entry.confirmed_choice_index orelse return;
            const option = entry.options.items[index];
            const value = if (option.is_freeform_slot) entry.confirmed_freeform_buffer.items else option.label;
            try advance(app, index, value, option.is_freeform_slot, null);
        }

        fn advance(app: *App, index: usize, value: []const u8, freeform: bool, retry_of: ?[]const u8) !void {
            const draft = &app_state.state(&app).provider_selection.addition_draft;
            // Navigation uses the shown option's position, never a label that
            // may belong to the locale active before a live language change.
            if (!freeform) {
                const step = draft.step.?;
                if (step == .confirm and index == 2) return cancel(app);
                const back = switch (step) {
                    .name => false,
                    .protocol, .auth => index == 3,
                    .confirm => index == 1,
                    .base_url, .api_key => index == 0,
                };
                if (back) {
                    draft.back();
                    try show(app);
                    return;
                }
            }
            if (draft.step == .confirm) {
                var prepared = config_runtime.prepareProviderAddition(app.alloc, draft.addition(), draft.apiKey()) catch |err| {
                    try reportError(app, err);
                    try show(app);
                    return;
                };
                defer prepared.deinit(app.alloc);
                var candidate = app_state.state(&app).provider_selection.prepareAddition(prepared.addition) catch |err| {
                    try reportError(app, err);
                    try show(app);
                    return;
                };
                defer candidate.deinit();
                prepared.save(app.alloc, draft.apiKey()) catch |err| {
                    if (err == error.SettingsCommitIndeterminate) {
                        close(app);
                        try notice(app, .warning, localized.text(.app_settings, "provider_save_uncertain"));
                        return;
                    }
                    try reportError(app, err);
                    try show(app);
                    return;
                };
                app_state.state(&app).provider_selection.adoptAddition(&candidate);
                var arena = std.heap.ArenaAllocator.init(app.alloc);
                defer arena.deinit();
                const addition = prepared.addition;
                const success = localized.formatTuple(arena.allocator(), .app_settings, "provider_added", .{ addition.id, addition.model.?, addition.id });
                close(app);
                try notice(app, .neutral, try success);
                return;
            }
            draft.accept(value, app_state.state(&app).provider_selection.registrySnapshot()) catch |err| {
                if (broker(app)) |owner| {
                    var arena = std.heap.ArenaAllocator.init(app.alloc);
                    defer arena.deinit();
                    const presentation = try stepPresentation(arena.allocator(), draft);
                    return showInput(app, owner, presentation, draft.step == .api_key, draft.step != .name, draft.value(), retry_of, errorText(err));
                }
                // Preserve the rejected draft for editing without submitting it to a worker.
                if (comptime @hasField(App, "question_prompt")) {
                    if (broker(app) == null) {
                        const entry = &app.question_prompt.entries.items[0];
                        entry.answer = null;
                        entry.confirmed_choice_index = null;
                        app.question_prompt.current_index = 0;
                    }
                }
                try reportError(app, err);
                render(app);
                return;
            };
            try show(app);
        }

        fn reportError(app: *App, err: anyerror) !void {
            try notice(app, .@"error", errorText(err));
        }

        fn notice(app: *App, tone: types.NoticeTone, text: LocalizedText) !void {
            try app.writeDomainNotice(.{ .topic = "provider", .tone = tone, .body = text }, true);
        }

        fn show(app: *App) !void {
            const draft = &app_state.state(&app).provider_selection.addition_draft;
            const step = draft.step.?;
            const locale = app_locale.locale(app);
            if (broker(app)) |owner| return showBroker(app, owner);
            const back = [_]types.QuestionOption{.{ .label = messages.text(locale, .back), .description = messages.text(locale, .back_description) }};
            const protocols = [_]types.QuestionOption{
                .{ .label = "openai-chat-completions", .description = messages.text(locale, .chat_completions_description) },
                .{ .label = "openai-responses", .description = messages.text(locale, .responses_description) },
                .{ .label = "anthropic-messages", .description = messages.text(locale, .messages_description) },
                .{ .label = messages.text(locale, .back) },
            };
            const auth = [_]types.QuestionOption{
                .{ .label = "bearer", .description = messages.text(locale, .bearer_description) },
                .{ .label = "x-api-key", .description = messages.text(locale, .api_key_description) },
                .{ .label = "none", .description = messages.text(locale, .no_auth_description) },
                .{ .label = messages.text(locale, .back) },
            };
            const confirm = [_]types.QuestionOption{
                .{ .label = messages.text(locale, .save_provider), .description = messages.text(locale, .save_provider_description) },
                .{ .label = messages.text(locale, .back), .description = messages.text(locale, .review_fields) },
                .{ .label = messages.text(locale, .cancel), .description = messages.text(locale, .discard_draft) },
            };
            const text = try nativeStepText(app.alloc, locale, draft);
            defer app.alloc.free(text);
            const input = switch (step) {
                .name, .base_url, .api_key => true,
                else => false,
            };
            if (comptime @hasField(App, "question_prompt")) {
                app.question_prompt.resetAfterSubmission(app.alloc);
                try app.question_prompt.syncChoicesFrom(app.alloc, &.{.{
                    .question = text,
                    .options = switch (step) {
                        .name => &.{},
                        .protocol => &protocols,
                        .auth => &auth,
                        .confirm => &confirm,
                        else => &back,
                    },
                    .submission = if (input) .input else .none,
                    .masked = step == .api_key,
                }});
                if (input and draft.value().len > 0) _ = try app.question_prompt.insertFreeformSlice(app.alloc, draft.value(), 2048);
                app.input_runtime.input_limit_rejection = input_limit_rejection.clear();
                render(app);
            }
        }

        fn broker(app: *App) ?*interactions.Broker {
            if (comptime @hasDecl(App, "interactionBroker")) return app.interactionBroker();
            return null;
        }

        fn busy(app: *App) bool {
            if (comptime @hasField(App, "stream")) if (app.stream.active) return true;
            if (comptime @hasField(app_state.Type(App), "worker")) if (app_state.state(&app).worker.queuedPromptCount() != 0) return true;
            if (comptime @hasField(app_state.Type(App), "auth")) if (app_state.state(&app).auth.providerPreparationPending()) return true;
            if (comptime @hasField(App, "question_prompt")) if (app.question_prompt.isActive()) return true;
            if (comptime @hasField(App, "approval_prompt")) if (app.approval_prompt.isActive()) return true;
            if (broker(app)) |owner| if (owner.pendingCount() != 0) return true;
            return isActive(app);
        }

        fn render(app: *App) void {
            if (comptime @hasField(App, "shell")) app.shell.render_requests.request(.modal);
        }

        fn open(app: *App, owner: *interactions.Broker, kind: interactions.Kind, presentation: StepPresentation, payload: anytype) !void {
            const json = try std.json.Stringify.valueAlloc(app.alloc, payload, .{ .emit_null_optional_fields = false });
            defer app.alloc.free(json);
            var parsed = try std.json.parseFromSlice(std.json.Value, app.alloc, json, .{});
            defer parsed.deinit();
            try app_state.state(&app).provider_selection.addition_interaction.open(owner, .{ .kind = kind, .scope = .{ .app = .provider_addition }, .title = presentation.title, .description = presentation.description, .review_rows = presentation.review_rows, .payload = parsed.value });
        }

        fn showInput(app: *App, owner: *interactions.Broker, presentation: StepPresentation, masked: bool, back: bool, value: []const u8, retry_of: ?[]const u8, error_text: ?LocalizedText) !void {
            const Field = struct { id: []const u8, label: LocalizedText, type: []const u8, required: bool, default: ?[]const u8 = null, @"error": ?LocalizedText = null };
            const submit_label = localized.text(.mcp, "submit");
            const actions = [_]interactions.FormAction{
                .{ .id = "next", .label = submit_label, .role = .submit },
                .{ .id = "back", .label = localized.text(.app_settings, "back"), .role = .back },
            };
            const fields = [_]Field{
                .{ .id = "value", .label = presentation.label, .type = if (masked) "password" else "text", .required = false, .default = if (masked) null else value, .@"error" = error_text },
            };
            const available_actions: []const interactions.FormAction = if (back) &actions else actions[0..1];
            try open(app, owner, .form, presentation, .{ .fields = fields, .actions = available_actions, .submit_label = submit_label, .retry_of = retry_of });
        }

        fn showBroker(app: *App, owner: *interactions.Broker) !void {
            const draft = &app_state.state(&app).provider_selection.addition_draft;
            const step = draft.step.?;
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            const alloc = arena.allocator();
            const presentation = try stepPresentation(alloc, draft);
            switch (step) {
                .name, .base_url, .api_key => return showInput(app, owner, presentation, step == .api_key, step != .name, draft.value(), null, null),
                else => {},
            }
            const Option = struct { id: []const u8, label: LocalizedText, description: ?LocalizedText = null };
            const options: []const Option = switch (step) {
                .protocol => &.{
                    .{ .id = "0", .label = .{ .literal = "openai-chat-completions" }, .description = localized.text(.app_settings, "chat_completions_description") },
                    .{ .id = "1", .label = .{ .literal = "openai-responses" }, .description = localized.text(.app_settings, "responses_description") },
                    .{ .id = "2", .label = .{ .literal = "anthropic-messages" }, .description = localized.text(.app_settings, "messages_description") },
                    .{ .id = "3", .label = localized.text(.app_settings, "back") },
                },
                .auth => &.{
                    .{ .id = "0", .label = .{ .literal = "bearer" }, .description = localized.text(.app_settings, "bearer_description") },
                    .{ .id = "1", .label = .{ .literal = "x-api-key" }, .description = localized.text(.app_settings, "api_key_description") },
                    .{ .id = "2", .label = .{ .literal = "none" }, .description = localized.text(.app_settings, "no_auth_description") },
                    .{ .id = "3", .label = localized.text(.app_settings, "back") },
                },
                .confirm => &.{
                    .{ .id = "0", .label = localized.text(.app_settings, "save_provider"), .description = localized.text(.app_settings, "save_provider_description") },
                    .{ .id = "1", .label = localized.text(.app_settings, "back"), .description = localized.text(.app_settings, "review_fields") },
                    .{ .id = "2", .label = localized.text(.app_settings, "cancel"), .description = localized.text(.app_settings, "discard_draft") },
                },
                else => unreachable,
            };
            try open(app, owner, .choice, presentation, .{ .prompt = presentation.label, .options = options, .multi = false });
        }

        /// Poll from the host tick or immediately after a broker response; never waits.
        pub fn collect(app: *App) !void {
            const pending = &app_state.state(&app).provider_selection.addition_interaction;
            const retry_of = pending.id;
            var response = (pending.take(app.alloc) catch |err| switch (err) {
                error.Canceled, error.InteractionClosed => return cancel(app),
                else => return err,
            }) orelse return;
            defer response.deinit();
            const value = response.value.value.object;
            if (value.get("values")) |fields| {
                const action = value.get("action").?.string;
                if (std.mem.eql(u8, action, "back")) return advance(app, 0, "", false, retry_of);
                const text = if (fields.object.get("value")) |field| field.string else "";
                return advance(app, 0, text, true, retry_of);
            }
            const selected = value.get("selected").?.array.items;
            if (selected.len != 1) return show(app);
            const index = try std.fmt.parseInt(usize, selected[0].string, 10);
            const text: []const u8 = switch (app_state.state(&app).provider_selection.addition_draft.step.?) {
                .protocol => switch (index) {
                    0 => "openai-chat-completions",
                    1 => "openai-responses",
                    2 => "anthropic-messages",
                    else => "",
                },
                .auth => switch (index) {
                    0 => "bearer",
                    1 => "x-api-key",
                    2 => "none",
                    else => "",
                },
                else => "",
            };
            try advance(app, index, text, false, retry_of);
        }
    };
}

const BrokerTestApp = struct {
    alloc: std.mem.Allocator,
    provider_selection: @import("provider_runtime.zig").Runtime,
    broker: *interactions.Broker,
    notices: usize = 0,

    pub fn interactionBroker(self: *@This()) ?*interactions.Broker {
        return self.broker;
    }
    pub fn writeDomainNotice(self: *@This(), _: types.SemanticNotice, _: bool) !void {
        self.notices += 1;
    }

    fn answer(self: *@This(), json: []const u8) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, json, .{});
        defer parsed.deinit();
        try self.broker.respond(7, self.provider_selection.addition_interaction.id.?, parsed.value);
        try Runtime(@This()).collect(self);
    }
};

test "provider broker preserves pending drafts, explicit confirmation, back and secret wiping" {
    const alloc = std.testing.allocator;
    var broker = interactions.Broker.init(alloc, "provider-wizard");
    defer broker.deinit();
    var app = BrokerTestApp{ .alloc = alloc, .provider_selection = @import("provider_runtime.zig").Runtime.init(alloc), .broker = &broker };
    defer app_state.state(&app).provider_selection.deinit();
    try Runtime(BrokerTestApp).start(&app);
    const opening = try broker.pendingJson(alloc);
    defer alloc.free(opening);
    var opening_payload = try std.json.parseFromSlice(std.json.Value, alloc, opening, .{});
    defer opening_payload.deinit();
    const chinese = (try localized.renderJson(alloc, opening_payload.value.array.items[0].object.get("title").?, .zh)).?;
    defer alloc.free(chinese);
    try std.testing.expect(std.mem.find(u8, chinese, "添加提供商") != null);
    try std.testing.expect(std.mem.find(u8, opening, "_reirin_localized") != null);
    const interaction = opening_payload.value.array.items[0].object;
    const title = (try localized.renderJson(alloc, interaction.get("title").?, .en)).?;
    defer alloc.free(title);
    const name = (try localized.renderJson(alloc, interaction.get("fields").?.array.items[0].object.get("label").?, .en)).?;
    defer alloc.free(name);
    const description = (try localized.renderJson(alloc, interaction.get("description").?, .en)).?;
    defer alloc.free(description);
    try std.testing.expectEqualStrings("Add provider", title);
    try std.testing.expectEqualStrings("Name", name);
    try std.testing.expectEqualStrings("A short name for this connection, such as openrouter. Letters, digits, - and _.", description);
    const pending = app_state.state(&app).provider_selection.addition_interaction.id.?;
    try Runtime(BrokerTestApp).collect(&app);
    try std.testing.expectEqualStrings(pending, app_state.state(&app).provider_selection.addition_interaction.id.?);
    try app.answer("{\"values\":{\"value\":\"bad/name\"},\"action\":\"next\"}");
    try std.testing.expectEqual(@import("../config/provider_addition.zig").Step.name, app_state.state(&app).provider_selection.addition_draft.step.?);
    try std.testing.expectEqual(@as(usize, 1), broker.pendingCount());
    try app.answer("{\"values\":{\"value\":\"secondary\"},\"action\":\"next\"}");
    try app.answer("{\"selected\":[\"1\"]}");
    try app.answer("{\"values\":{\"value\":\"https://example.com/v1\"},\"action\":\"next\"}");
    try app.answer("{\"selected\":[\"0\"]}");
    const secret_request = try broker.pendingJson(alloc);
    defer alloc.free(secret_request);
    var secret_payload = try std.json.parseFromSlice(std.json.Value, alloc, secret_request, .{});
    defer secret_payload.deinit();
    const secret_field = secret_payload.value.array.items[0].object.get("fields").?.array.items[0].object;
    try std.testing.expectEqualStrings("password", secret_field.get("type").?.string);
    try std.testing.expect(!secret_field.contains("default"));
    try app.answer("{\"values\":{\"value\":\"sk-live-1234567890abcd\"},\"action\":\"next\"}");
    try std.testing.expectEqual(@import("../config/provider_addition.zig").Step.confirm, app_state.state(&app).provider_selection.addition_draft.step.?);
    try std.testing.expect(app_state.state(&app).provider_selection.registrySnapshot().get("secondary") == null);
    const confirmation = try broker.pendingJson(alloc);
    defer alloc.free(confirmation);
    try std.testing.expect(std.mem.find(u8, confirmation, "1234567890abcd") == null);
    // The review shows the same masked hint as the terminal, never the key.
    try std.testing.expect(std.mem.find(u8, confirmation, "••••abcd") != null);
    try app.answer("{\"selected\":[\"1\"]}");
    try std.testing.expect(app_state.state(&app).provider_selection.addition_draft.apiKey() == null);
    try app.answer("{\"values\":{},\"action\":\"back\"}");
    try std.testing.expect(app_state.state(&app).provider_selection.addition_draft.apiKey() == null);
    try std.testing.expect(std.mem.find(u8, &app_state.state(&app).provider_selection.addition_draft.key_buf, "sk-live-") == null);
    try broker.cancel(7, app_state.state(&app).provider_selection.addition_interaction.id.?);
    try Runtime(BrokerTestApp).collect(&app);
    try std.testing.expect(!isActive(&app));
    try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
}

test "provider step metadata separates wire fields and preserves native text in every locale" {
    const alloc = std.testing.allocator;
    const locales = [_]i18n.Locale{ .en, .zh, .ja };
    const Case = struct { step: provider_addition.Step, anthropic: bool = false, expected: [3][]const u8, canonical_description: ?LocalizedText = null };
    const cases = [_]Case{
        .{ .step = .name, .expected = .{ "Add provider  Name\nA short name for this connection, such as openrouter. Letters, digits, - and _.", "添加提供商  名称\n为此连接起一个简短的名称，可用字母、数字、- 和 _，例如 openrouter。", "プロバイダーを追加  名前\nこの接続の短い名前。英字・数字・-・_ が使えます（例: openrouter）。" } },
        .{ .step = .protocol, .expected = .{ "Add provider  Protocol\nThe API format this server speaks.", "添加提供商  协议\n该服务器使用的 API 格式。", "プロバイダーを追加  プロトコル\nこのサーバーが使う API 形式。" } },
        .{ .step = .base_url, .expected = .{ "Add provider  Base URL\nAPI prefix, for example https://api.openai.com/v1 or http://localhost:11434/v1.", "添加提供商  基础 URL\nAPI 前缀，例如 https://api.openai.com/v1 或 http://localhost:11434/v1。", "プロバイダーを追加  ベース URL\nAPI のプレフィックス。例: https://api.openai.com/v1 または http://localhost:11434/v1。" } },
        .{ .step = .base_url, .anthropic = true, .expected = .{ "Add provider  Base URL\nFor example https://api.anthropic.com (without /v1/messages).", "添加提供商  基础 URL\n例如 https://api.anthropic.com（不含 /v1/messages）。", "プロバイダーを追加  ベース URL\n例: https://api.anthropic.com（/v1/messages は含めない）。" } },
        .{ .step = .auth, .expected = .{ "Add provider  Authentication\nHow requests to this server are authenticated.", "添加提供商  认证\n向该服务器发送请求时的认证方式。", "プロバイダーを追加  認証\nこのサーバーへのリクエストの認証方法。" } },
        .{ .step = .api_key, .expected = .{ "Add provider  API key", "添加提供商  API 密钥", "プロバイダーを追加  API キー" }, .canonical_description = localized.text(.app_settings, "provider_api_key_description") },
    };
    for (cases) |case| {
        var draft = provider_addition.Draft.initial(case.step);
        defer draft.close();
        if (case.anthropic) draft.protocol = .@"anthropic-messages";
        for (locales, 0..) |locale, index| {
            const text = try nativeStepText(alloc, locale, &draft);
            defer alloc.free(text);
            if (case.canonical_description) |description| {
                const prose = try description.render(alloc, locale);
                defer alloc.free(prose);
                const expected = try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ case.expected[index], prose });
                defer alloc.free(expected);
                try std.testing.expectEqualStrings(expected, text);
            } else {
                try std.testing.expectEqualStrings(case.expected[index], text);
            }
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const presentation = try stepPresentation(arena.allocator(), &draft);
            const label = try presentation.label.render(arena.allocator(), locale);
            const title = try presentation.title.render(arena.allocator(), locale);
            try std.testing.expect(std.mem.find(u8, label, "\n") == null);
            try std.testing.expect(std.mem.find(u8, label, "  ") == null);
            try std.testing.expect(std.mem.find(u8, title, "\n") == null);
            if (presentation.description) |description| {
                const prose = try description.render(arena.allocator(), locale);
                try std.testing.expect(std.mem.find(u8, prose, "Esc") == null);
            }
        }
    }
    var draft: provider_addition.Draft = .{};
    defer draft.close();
    draft.open();
    try draft.accept("documentation", .{});
    try draft.accept("anthropic-messages", .{});
    try draft.accept("https://api.anthropic.com", .{});
    try draft.accept("x-api-key", .{});
    try draft.accept("documentation-key-1234", .{});
    const confirmations = [_][]const u8{
        "Add provider  Confirm\nname      documentation\nprotocol  anthropic-messages\nbase URL  https://api.anthropic.com\nauth      x-api-key  key ••••1234",
        "添加提供商  确认\n名称      documentation\n协议      anthropic-messages\n基础 URL  https://api.anthropic.com\n认证      x-api-key  密钥 ••••1234",
        "プロバイダーを追加  確認\n名前        documentation\nプロトコル  anthropic-messages\nベース URL  https://api.anthropic.com\n認証        x-api-key  キー ••••1234",
    };
    for (locales, confirmations) |locale, expected| {
        const text = try nativeStepText(alloc, locale, &draft);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(expected, text);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const presentation = try stepPresentation(arena.allocator(), &draft);
        try std.testing.expect(presentation.description == null);
        for (presentation.review_rows.?) |row| {
            const label = try row.label.render(arena.allocator(), locale);
            try std.testing.expect(std.mem.find(u8, label, "  ") == null);
        }
    }
}
