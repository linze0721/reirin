//! Hosted /mcp and /skills adapters. Product parsing and durable mutations stay
//! in the builtin providers; session-owned runtimes remain the execution source.
const std = @import("std");
const builtin_mcp = @import("../../builtins/mcp.zig");
const builtin_skills = @import("../../builtins/skills.zig");
const SlashKind = @import("../slash_commands/command_specs.zig").SlashKind;
const i18n = @import("../i18n/i18n.zig");
const io_mod = @import("../shared/io.zig");
const config_runtime = @import("../config/config_runtime.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const mcp_provider = @import("../mcp/command_provider.zig");
const mcp_runtime = @import("../mcp/mcp_runtime.zig");
const mcp_health = @import("../mcp/health.zig");
const project_config = @import("../mcp/project_config.zig");
const builtin_tools = @import("../../builtins/tools.zig");
const skill_commands = @import("../skills/skill_commands.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const skill_presentation = @import("../skills/skill_presentation.zig");
const runtime_setup = @import("../app/app_runtime_setup.zig");
const SessionHost = @import("session_host.zig").SessionHost;
const ClientKind = @FieldType(@import("host.zig").ClientInfo, "kind");
const commands = @import("commands.zig");
const extension_state = @import("command_extension_state.zig");
const localized = @import("../i18n/localized_text.zig");
const resource_template = @import("../mcp/resource_template.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const Allocator = std.mem.Allocator;

/// Called after SessionHost installs its broker, under the session environment.
/// ACP startup admits workspace configuration only; the hosted native runtime
/// also owns profile servers and supports broker form/URL elicitation.
pub fn initialize(host: *SessionHost) !void {
    if (host.runtime.cfg.minimal_kernel or !host.runtime.cfg.allow_native_tools) return;
    const active = host.state() orelse return error.SessionNotFound;
    // ACP's supplied server list is authoritative, including an empty list.
    if (active.mcp_source == .acp_supplied) return;
    host.command_extensions.auto_trust = true;
    try scheduleReload(host, false);
    host.command_extensions.reload.?.startup = true;
    try startScheduledReload(host);
}

/// Outcome strings belong to alloc. Persistent continuations use host.alloc.
/// The host serializes execute/poll with other session command mutations.
pub fn execute(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, kind: SlashKind, args: []const u8, client_kind: ClientKind) !commands.Outcome {
    if (kind == .mcp and (host.runtime.cfg.minimal_kernel or !host.runtime.cfg.allow_native_tools)) return error.McpRuntimeUnavailable;
    // Like bare `/mcp`, `/mcp list` opens the interactive catalog.
    if (kind == .mcp and std.mem.eql(u8, std.mem.trim(u8, args, " \t"), "list")) return .{ .open = .{ .surface = .mcp } };
    host.command_extensions.operation_mutex.lockUncancelable(io_mod.getIo());
    defer host.command_extensions.operation_mutex.unlock(io_mod.getIo());
    var binding = host.environment.bind();
    defer binding.deinit();
    if (kind == .mcp and replacesConfiguration(args)) {
        {
            host.dispatch_mutex.lockUncancelable(io_mod.getIo());
            defer host.dispatch_mutex.unlock(io_mod.getIo());
            if (host.running.load(.acquire) or host.backgrounds.liveness().active()) return error.SessionBusy;
            if (host.command_extensions.pending != null) return error.InteractionPending;
            retractProjectTrust(host);
        }
        stopConfigurationJobs(host);
    }
    const outcome = result: {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        break :result try switch (kind) {
            .mcp => executeMcp(host, alloc, locale, args, &.{}, false),
            .skills => executeSkills(host, alloc, locale, args, client_kind),
            else => error.InvalidParams,
        };
    };
    try startScheduledReload(host);
    return outcome;
}

/// Menu actions main's `/mcp` menu runs without confirmation: reload, add,
/// single-server trust approval, and authentication (`auth <name> --open`).
/// Same busy and authority gates as the slash command. Notices become menu
/// feedback in `capture`. A reload scheduled here takes `ticket` and answers
/// that request on completion; otherwise the caller keeps the ticket.
/// `add_env` is a local `add`'s environment, which `args` cannot spell.
pub fn executeMenu(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, args: []const u8, add_env: []const mcp_provider.EnvEntry, capture: *extension_state.Capture, ticket: *?extension_state.MenuTicket) !commands.Outcome {
    if (host.runtime.cfg.minimal_kernel or !host.runtime.cfg.allow_native_tools) return error.McpRuntimeUnavailable;
    host.command_extensions.operation_mutex.lockUncancelable(io_mod.getIo());
    defer host.command_extensions.operation_mutex.unlock(io_mod.getIo());
    var binding = host.environment.bind();
    defer binding.deinit();
    return runMenuCommand(host, alloc, locale, args, add_env, capture, ticket);
}

/// Caller holds operation_mutex and the environment binding.
fn runMenuCommand(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, args: []const u8, add_env: []const mcp_provider.EnvEntry, capture: *extension_state.Capture, ticket: *?extension_state.MenuTicket) !commands.Outcome {
    if (replacesConfiguration(args)) {
        {
            host.dispatch_mutex.lockUncancelable(io_mod.getIo());
            defer host.dispatch_mutex.unlock(io_mod.getIo());
            if (host.running.load(.acquire) or host.backgrounds.liveness().active()) return error.SessionBusy;
            if (host.command_extensions.pending != null) return error.InteractionPending;
            retractProjectTrust(host);
        }
        stopConfigurationJobs(host);
    }
    const authentication_before = host.command_extensions.authentication;
    const outcome = result: {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        host.command_extensions.capture = capture;
        defer host.command_extensions.capture = null;
        break :result try executeMcp(host, alloc, locale, args, add_env, true);
    };
    // A reload or authentication this action started answers the menu request.
    if (host.command_extensions.reload) |task| {
        if (!task.started and task.menu == null) {
            task.menu = ticket.*;
            ticket.* = null;
        }
    }
    if (host.command_extensions.authentication) |task| {
        if (task != authentication_before and task.menu == null and ticket.* != null) {
            task.menu = ticket.*;
            ticket.* = null;
        }
    }
    try startScheduledReload(host);
    return outcome;
}

/// Opens the host confirmation for a destructive or bulk menu action and
/// changes nothing. Only a client holding the exact `menu_intent_id` may
/// render it inline; other clients see an ordinary confirm. Returns the owned id.
pub fn openMenuConfirmation(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, args: []const u8, title: localized.LocalizedText, detail: localized.LocalizedText, danger: bool, intent_id: ?[]const u8) ![]u8 {
    if (host.runtime.cfg.minimal_kernel or !host.runtime.cfg.allow_native_tools) return error.McpRuntimeUnavailable;
    host.command_extensions.operation_mutex.lockUncancelable(io_mod.getIo());
    defer host.command_extensions.operation_mutex.unlock(io_mod.getIo());
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    retractProjectTrust(host);
    if (host.running.load(.acquire) or host.backgrounds.liveness().active()) return error.SessionBusy;
    return alloc.dupe(u8, try openConfirmation(host, locale, args, title, detail, danger, true, intent_id));
}

/// Answers a menu-opened confirmation. The broker's first valid response
/// wins: an interaction already answered elsewhere fails with
/// `InteractionClosed` and its continuation stays with `poll`. Declining
/// cancels it; accepting runs the stored command exactly as `poll` would.
pub fn answerMenuConfirmation(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, connection_id: u64, interaction_id: []const u8, confirmed: bool, capture: *extension_state.Capture, ticket: *?extension_state.MenuTicket) !commands.Outcome {
    host.command_extensions.operation_mutex.lockUncancelable(io_mod.getIo());
    defer host.command_extensions.operation_mutex.unlock(io_mod.getIo());
    var binding = host.environment.bind();
    defer binding.deinit();
    var completed = taken: {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        const state = &host.command_extensions;
        const pending = if (state.pending) |*value| value else return error.InteractionClosed;
        if (!std.mem.eql(u8, pending.interaction.id orelse return error.InteractionClosed, interaction_id)) return error.InteractionClosed;
        if (!confirmed) {
            try host.interactions.cancel(connection_id, interaction_id);
            pending.deinit(host.alloc);
            state.pending = null;
            return .none;
        }
        var arena = std.heap.ArenaAllocator.init(host.alloc);
        defer arena.deinit();
        var answer: std.json.ObjectMap = .empty;
        try answer.put(arena.allocator(), "confirmed", .{ .bool = true });
        try host.interactions.respond(connection_id, interaction_id, .{ .object = answer });
        var response = (try pending.interaction.take(host.alloc)) orelse return error.InteractionClosed;
        response.deinit();
        const owned = state.pending.?;
        state.pending = null;
        break :taken owned;
    };
    defer completed.deinit(host.alloc);
    return runMenuCommand(host, alloc, locale, completed.command, &.{}, capture, ticket);
}

pub fn poll(host: *SessionHost) !void {
    host.command_extensions.operation_mutex.lockUncancelable(io_mod.getIo());
    defer host.command_extensions.operation_mutex.unlock(io_mod.getIo());
    var binding = host.environment.bind();
    defer binding.deinit();
    try collectReload(host);
    try collectAuthentication(host);
    try collectResourceRead(host);
    {
        host.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer host.dispatch_mutex.unlock(io_mod.getIo());
        try pollLocked(host);
    }
    try startScheduledReload(host);
}

fn collectAuthentication(host: *SessionHost) !void {
    const state = &host.command_extensions;
    const task = state.authentication orelse return;
    if (!task.started) {
        task.started = true;
        task.run();
    }
    if (!task.done.load(.acquire)) return;
    state.authentication = null;
    defer task.deinit();
    var arena = std.heap.ArenaAllocator.init(host.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    if (task.menu) |ticket| return replyMenuAuthentication(host, a, task, ticket);
    const name: localized.Arg = .{ .string = task.server_name };
    if (task.result.?) |result| switch (result) {
        .authenticated => |authenticated| {
            const success = switch (authenticated.repaired_entries) {
                0 => localized.format(.app_commands, "mcp_authenticated", try a.dupe(localized.Arg, &.{name})),
                1 => localized.format(.app_commands, "mcp_authenticated_repaired_one", try a.dupe(localized.Arg, &.{ name, .{ .unsigned = 1 } })),
                else => |count| localized.format(.app_commands, "mcp_authenticated_repaired_many", try a.dupe(localized.Arg, &.{ name, .{ .unsigned = count } })),
            };
            if (task.reconnect_error) |err| {
                try notice(host, localized.format(.app_commands, "mcp_reconnect_failed", &.{ .{ .text = success }, .{ .string = @errorName(err) } }), "warning");
            } else try notice(host, success, "neutral");
        },
        .issuer_mismatch => |mismatch| try notice(host, try issuerMismatchText(a, task.server_name, mismatch), "warning"),
    } else |err| try notice(host, if (err == error.Cancelled)
        localized.format(.app_commands, "mcp_auth_cancelled", &.{name})
    else
        localized.format(.app_commands, "mcp_auth_failed", &.{ name, .{ .string = @errorName(err) } }), "warning");
}

/// A menu sign-in's outcome is its request's reply; the menu stays on the
/// server's details, as in main.
fn replyMenuAuthentication(host: *SessionHost, a: Allocator, task: *extension_state.Authentication, ticket: extension_state.MenuTicket) !void {
    const name: localized.Arg = .{ .string = task.server_name };
    var failed = true;
    const feedback: localized.LocalizedText = if (task.result.?) |result| switch (result) {
        .authenticated => |authenticated| feedback: {
            const success = if (authenticated.repaired_entries == 0)
                localized.format(.app_auth, "mcp_authenticated", &.{name})
            else
                localized.format(.app_auth, "mcp_authenticated_repaired", try a.dupe(localized.Arg, &.{ name, .{ .unsigned = authenticated.repaired_entries } }));
            const err = task.reconnect_error orelse {
                failed = false;
                break :feedback success;
            };
            break :feedback localized.format(.app_auth, "mcp_reconnect_failed", try a.dupe(localized.Arg, &.{ .{ .text = success }, .{ .string = @errorName(err) } }));
        },
        .issuer_mismatch => localized.format(.app_auth, "mcp_issuer_mismatch", &.{name}),
    } else |err| localized.format(.app_auth, "mcp_auth_failed", try a.dupe(localized.Arg, &.{ name, .{ .string = @errorName(err) } }));
    const reply = try @import("mcp_menu.zig").actionReply(host, a, ticket.locale, try feedback.render(a, ticket.locale), failed);
    @import("mcp_menu.zig").reply(host, ticket.connection_id, ticket.request_id, reply);
}

/// Main's issuer-mismatch guidance; both issuers are terminal-safe JSON strings.
fn issuerMismatchText(a: Allocator, server_name: []const u8, mismatch: @import("../mcp/mcp_auth.zig").IssuerMismatch) !localized.LocalizedText {
    const text_utils = @import("../shared/text_utils.zig");
    const expected = try std.json.Stringify.valueAlloc(a, (try text_utils.encodeTerminalSafe(a, mismatch.expected, 1024)).bytes, .{});
    const returned = try std.json.Stringify.valueAlloc(a, (try text_utils.encodeTerminalSafe(a, mismatch.returned, 1024)).bytes, .{});
    const head = localized.format(.app_commands, "mcp_issuer_expected", try a.dupe(localized.Arg, &.{.{ .string = server_name }}));
    return .{ .concat = try a.dupe(localized.LocalizedText, switch (mismatch.source) {
        .authorization_metadata => &.{ head, .{ .literal = expected }, localized.text(.app_commands, "mcp_metadata_returned"), .{ .literal = returned }, localized.text(.app_commands, "mcp_issuer_add"), .{ .literal = returned }, localized.text(.app_commands, "mcp_issuer_retry") },
        .authorization_response => &.{ head, .{ .literal = expected }, localized.text(.app_commands, "mcp_response_issuer"), .{ .literal = returned }, localized.text(.app_commands, "mcp_exchange_stopped") },
    }) };
}

fn pollLocked(host: *SessionHost) !void {
    const state = &host.command_extensions;
    if (host.running.load(.acquire) or host.backgrounds.liveness().active()) return;
    if (try collectResourceTemplate(host)) return;
    if (try collectProjectTrust(host)) return;
    try offerProjectTrust(host);
    if (state.pending) |*pending| {
        var response = pending.interaction.take(host.alloc) catch |err| switch (err) {
            error.Canceled, error.InteractionClosed => {
                pending.deinit(host.alloc);
                state.pending = null;
                return;
            },
            else => return err,
        };
        if (response) |*answer| {
            defer answer.deinit();
            var completed = state.pending.?;
            state.pending = null;
            defer completed.deinit(host.alloc);
            if (answer.value.value.object.get("confirmed").?.bool) {
                var arena = std.heap.ArenaAllocator.init(host.alloc);
                defer arena.deinit();
                _ = executeMcp(host, arena.allocator(), completed.locale, completed.command, &.{}, true) catch |err| {
                    try notice(host, localized.format(.app_auth, "mcp_operation_failed", &.{.{ .string = @errorName(err) }}), "warning");
                    return;
                };
            }
        }
    }
    if (host.state()) |active| {
        _ = try host.runtime.skills.pollRefresh(host.alloc, active.workspace_root, builtin_skills.root_policy);
    }
}

/// MCP notices carry main's `mcp` topic; `level` is its tone.
fn notice(host: *SessionHost, text: localized.LocalizedText, level: []const u8) !void {
    if (host.command_extensions.capture) |capture| return capture.append(text);
    try host.appNotice(text, level, "mcp", .compact_and_full);
}

const Adapter = struct {
    host: *SessionHost,
    locale: i18n.Locale,
    interaction_id: ?[]const u8 = null,

    fn from(raw: *anyopaque) *Adapter {
        return @ptrCast(@alignCast(raw));
    }

    fn runtime(self: *Adapter) !*mcp_runtime.McpRuntime {
        const active = self.host.state() orelse return error.SessionNotFound;
        return active.mcp orelse error.McpRuntimeUnavailable;
    }

    fn list(raw: *anyopaque, alloc: Allocator) !localized.LocalizedText {
        const self = from(raw);
        const mcp = self.runtime() catch return mcp_health.healthText(alloc, .{ .captured_at_ms = 0, .servers = &.{} });
        return mcp.listServersAndToolsText(alloc);
    }

    fn summary(raw: *anyopaque, alloc: Allocator) !localized.LocalizedText {
        const self = from(raw);
        const mcp = self.runtime() catch return mcp_health.summaryText(alloc, .{ .captured_at_ms = 0, .servers = &.{} });
        var snapshot = try mcp.snapshotHealth(alloc, @intCast(@max(io_mod.milliTimestamp(), 0)));
        defer snapshot.deinit(alloc);
        return mcp_health.summaryText(alloc, snapshot);
    }

    fn validateAuthentication(raw: *anyopaque, name: []const u8) !void {
        try (try from(raw).runtime()).validateAuthenticationServer(name);
    }

    /// The provider asks for `--open` before calling this, so the command is
    /// the user's consent; sign-in starts at once, as in main.
    fn authenticate(raw: *anyopaque, name: []const u8) !mcp_provider.AuthenticationStart {
        const self = from(raw);
        if (self.host.command_extensions.authentication != null or self.host.command_extensions.reload != null) return .busy;
        self.host.command_extensions.authentication = try extension_state.Authentication.start(self.host, try self.runtime(), self.locale, name);
        return .started;
    }

    fn logout(raw: *anyopaque, name: []const u8) !mcp_provider.LogoutResult {
        const self = from(raw);
        if (self.host.command_extensions.authentication != null or self.host.command_extensions.reload != null) return .{ .busy = true };
        const result = try (try self.runtime()).logoutServer(name);
        return .{ .removed = result.removed, .revocation_failed = result.revocation_failed, .repaired_entries = result.repaired_entries, .local_only = result.local_only };
    }

    fn listResources(raw: *anyopaque, alloc: Allocator, server: []const u8, templates: bool) !localized.LocalizedText {
        const self = from(raw);
        var result = try (try self.runtime()).listResources(alloc, server, templates, null, .unrestricted);
        defer result.deinit(alloc);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        for (result.items) |item| try out.writer.print("  {s} :: {s} — {s}\n", .{ item.server_name, item.uri, item.title orelse item.name });
        return finishText(alloc, localized.format(.app_commands, "mcp_resources", &.{ .{ .text = localized.text(.app_commands, if (templates) "resource_templates" else "resources") }, .{ .string = server }, .{ .unsigned = result.items.len } }), &out);
    }

    fn readResource(raw: *anyopaque, alloc: Allocator, server: []const u8, uri: []const u8) !localized.LocalizedText {
        const self = from(raw);
        if (std.mem.findScalar(u8, uri, '{') != null) {
            self.interaction_id = try beginResourceTemplate(self.host, server, uri);
            return .{ .literal = "" }; // The outcome is the pending interaction.
        }
        var diagnostic: ?[]u8 = null;
        defer if (diagnostic) |bytes| alloc.free(bytes);
        var result = (try self.runtime()).readResource(alloc, server, uri, .{ .protocol_diagnostic = &diagnostic }) catch |err|
            return protocolDiagnostic(alloc, err, &diagnostic);
        defer result.deinit(alloc);
        var parts: std.ArrayList(localized.LocalizedText) = .empty;
        errdefer freeTextParts(alloc, &parts);
        try appendOwnedText(alloc, &parts, try localized.formatTuple(alloc, .app_commands, "mcp_resource_content", .{ result.server_name, result.uri }));
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        for (result.contents) |content| {
            try out.writer.print("\n{s}", .{content.uri});
            if (content.mime_type) |mime| try out.writer.print(" ({s})", .{mime});
            try out.writer.writeByte('\n');
            switch (content.data) {
                .text => |text| try out.writer.writeAll(text),
                .blob => |blob| {
                    try appendOwnedText(alloc, &parts, .{ .literal = try out.toOwnedSlice() });
                    try appendOwnedText(alloc, &parts, try localized.formatTuple(alloc, .app_commands, "mcp_blob", .{blob.len}));
                },
            }
            try out.writer.writeByte('\n');
        }
        try appendOwnedText(alloc, &parts, .{ .literal = try out.toOwnedSlice() });
        return .{ .concat = try parts.toOwnedSlice(alloc) };
    }

    fn listPrompts(raw: *anyopaque, alloc: Allocator, server: []const u8) !localized.LocalizedText {
        const self = from(raw);
        var result = try (try self.runtime()).listPrompts(alloc, server, null, .unrestricted);
        defer result.deinit(alloc);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        for (result.items) |item| {
            try out.writer.print("  {s} :: {s}", .{ item.server_name, item.name });
            if (item.title orelse item.description) |label| try out.writer.print(" — {s}", .{label});
            if (item.arguments.len > 0) {
                try out.writer.writeAll(" [");
                for (item.arguments, 0..) |argument, index| {
                    if (index > 0) try out.writer.writeAll(", ");
                    try out.writer.print("{s}{s}", .{ argument.name, if (argument.required) "*" else "" });
                }
                try out.writer.writeByte(']');
            }
            try out.writer.writeByte('\n');
        }
        return finishText(alloc, localized.format(.app_commands, "mcp_prompts", &.{ .{ .string = server }, .{ .unsigned = result.items.len } }), &out);
    }

    fn getPrompt(raw: *anyopaque, alloc: Allocator, server: []const u8, name: []const u8, arguments: []const u8) !localized.LocalizedText {
        const self = from(raw);
        var diagnostic: ?[]u8 = null;
        defer if (diagnostic) |bytes| alloc.free(bytes);
        var result = (try self.runtime()).getPrompt(alloc, server, name, arguments, .{ .protocol_diagnostic = &diagnostic }) catch |err|
            return protocolDiagnostic(alloc, err, &diagnostic);
        defer result.deinit(alloc);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        if (result.description) |description| try out.writer.print("{s}\n", .{description});
        for (result.messages) |message| try out.writer.print("\n{s} ({s}):\n{s}\n", .{ @tagName(message.role), @tagName(message.content_kind), message.content_json });
        return finishText(alloc, localized.format(.app_commands, "mcp_prompt_content", &.{ .{ .string = result.server_name }, .{ .string = result.name } }), &out);
    }

    /// A protocol error's server diagnostic is the command's text, masked for
    /// display as in main; any other failure stays an error.
    fn protocolDiagnostic(alloc: Allocator, err: anyerror, diagnostic: *?[]u8) !localized.LocalizedText {
        if (err != error.McpProtocolError) return err;
        const bytes = diagnostic.* orelse return err;
        return .{ .literal = try @import("../agent/execution_memory.zig").maskTextForDisplay(alloc, bytes) };
    }

    fn completePrompt(raw: *anyopaque, alloc: Allocator, server: []const u8, name: []const u8, argument: []const u8, value: []const u8) !localized.LocalizedText {
        const self = from(raw);
        var result = try (try self.runtime()).completePromptArgument(alloc, server, name, .{ .name = argument, .value = value }, &.{}, null, .unrestricted);
        defer result.deinit(alloc);
        return completions(alloc, result);
    }

    fn completeResource(raw: *anyopaque, alloc: Allocator, server: []const u8, uri: []const u8, variable: []const u8, value: []const u8) !localized.LocalizedText {
        const self = from(raw);
        var result = try (try self.runtime()).completeResourceTemplateArgument(alloc, server, uri, .{ .name = variable, .value = value }, &.{}, null, .unrestricted);
        defer result.deinit(alloc);
        return completions(alloc, result);
    }

    fn completions(alloc: Allocator, result: mcp_runtime.CompletionResult) !localized.LocalizedText {
        var parts: std.ArrayList(localized.LocalizedText) = .empty;
        errdefer freeTextParts(alloc, &parts);
        try appendOwnedText(alloc, &parts, try localized.formatTuple(alloc, .app_commands, "mcp_completions", .{ result.server_name, result.values.len }));
        if (result.total) |total| try appendOwnedText(alloc, &parts, try localized.formatTuple(alloc, .app_commands, "mcp_completion_total", .{total}));
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll("):\n");
        for (result.values) |value| try out.writer.print("  {s}\n", .{value});
        try appendOwnedText(alloc, &parts, .{ .literal = try out.toOwnedSlice() });
        if (result.has_more == true) try appendOwnedText(alloc, &parts, try localized.text(.app_commands, "mcp_more").clone(alloc));
        return .{ .concat = try parts.toOwnedSlice(alloc) };
    }
};

fn finishText(alloc: Allocator, heading: localized.LocalizedText, out: *std.Io.Writer.Allocating) !localized.LocalizedText {
    const parts = try alloc.alloc(localized.LocalizedText, 2);
    errdefer alloc.free(parts);
    const body = try out.toOwnedSlice();
    errdefer alloc.free(body);
    parts[0] = try heading.clone(alloc);
    parts[1] = .{ .literal = body };
    return .{ .concat = parts };
}

fn appendOwnedText(alloc: Allocator, parts: *std.ArrayList(localized.LocalizedText), value: localized.LocalizedText) !void {
    parts.append(alloc, value) catch |err| {
        value.deinit(alloc);
        return err;
    };
}

fn freeTextParts(alloc: Allocator, parts: *std.ArrayList(localized.LocalizedText)) void {
    for (parts.items) |part| part.deinit(alloc);
    parts.deinit(alloc);
}

/// `confirmed` marks an already confirmed or menu-run command: its feedback is
/// a notice (captured by a menu) instead of the command's text outcome.
fn executeMcp(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, args: []const u8, add_env: []const mcp_provider.EnvEntry, confirmed: bool) !commands.Outcome {
    _ = host.state() orelse return error.SessionNotFound;
    const command = std.mem.trim(u8, args, " \t");
    var tokens = std.mem.tokenizeAny(u8, command, " \t");
    const read_only = if (tokens.next()) |operation|
        std.mem.eql(u8, operation, "list") or std.mem.eql(u8, operation, "path") or
            std.mem.eql(u8, operation, "resource") or std.mem.eql(u8, operation, "prompt")
    else
        true;
    if (!read_only) {
        if (host.command_extensions.pending != null) return error.InteractionPending;
        if (host.running.load(.acquire) or host.backgrounds.liveness().active()) return error.SessionBusy;
    }
    var adapter = Adapter{ .host = host, .locale = locale };
    const result = try builtin_mcp.command_provider.handle(alloc, command, .{
        .home = io_mod.getenv("HOME"),
        .add_env = add_env,
        .list_ctx = &adapter,
        .summarize_servers = Adapter.summary,
        .list_servers_and_tools = Adapter.list,
        .auth_ctx = &adapter,
        .validate_authentication_server = Adapter.validateAuthentication,
        .authenticate_server = Adapter.authenticate,
        .logout_server = Adapter.logout,
        .feature_ctx = &adapter,
        .list_resources = Adapter.listResources,
        .read_resource = Adapter.readResource,
        .list_prompts = Adapter.listPrompts,
        .get_prompt = Adapter.getPrompt,
        .complete_prompt = Adapter.completePrompt,
        .complete_resource = Adapter.completeResource,
    });
    defer result.deinit(alloc);
    if (adapter.interaction_id) |id| return .{ .interaction = id };
    const body = switch (result.display) {
        .line => |text| text,
        .block => |text| text,
    };
    if (result.project_action) |action| {
        // Main applied trust commands directly; the command is the consent.
        try applyProjectAction(host, action, body);
        return .none;
    }
    const feedback: localized.LocalizedText = if (result.reload) feedback: {
        scheduleReload(host, false) catch {
            const retained: localized.LocalizedText = if (result.report_reload)
                localized.text(.app_commands, "mcp_reload_retained")
            else
                localized.format(.app_commands, "mcp_reload_retained_after", &.{.{ .text = body }});
            try notice(host, retained, "warning");
            return .none;
        };
        const started = localized.text(.app_commands, "mcp_reconnecting");
        if (result.report_reload) break :feedback started;
        break :feedback .{ .concat = try alloc.dupe(localized.LocalizedText, &.{ body, .{ .literal = "\n" }, started }) };
    } else body;
    if (confirmed) {
        try notice(host, feedback, "neutral");
        return .none;
    }
    return .{ .text = try feedback.render(alloc, locale) };
}

/// Include the opaque menu intent before Broker.open publishes the payload.
/// The menu marker alone does not identify the client that requested it.
fn openConfirmation(host: *SessionHost, locale: i18n.Locale, command: []const u8, title: localized.LocalizedText, detail: localized.LocalizedText, danger: bool, menu: bool, menu_intent_id: ?[]const u8) ![]const u8 {
    if (host.command_extensions.pending != null) return error.InteractionPending;
    var pending = extension_state.Pending{ .command = try host.alloc.dupe(u8, command), .locale = locale };
    errdefer pending.deinit(host.alloc);
    const json = try std.json.Stringify.valueAlloc(host.alloc, .{ .prompt = title, .detail = detail, .confirm_label = localized.text(.app_auth, "mcp_confirm"), .danger = danger, .menu = menu, .menu_intent_id = menu_intent_id }, .{ .emit_null_optional_fields = false });
    defer host.alloc.free(json);
    var payload = try std.json.parseFromSlice(std.json.Value, host.alloc, json, .{});
    defer payload.deinit();
    try pending.interaction.open(&host.interactions, .{ .kind = .confirm, .scope = .{ .app = .mcp_confirm }, .title = title, .payload = payload.value });
    const id = pending.interaction.id.?;
    host.command_extensions.pending = pending;
    return id;
}

/// Main's project-trust action: the success body is the notice; a committed
/// change reconnects, and a failed one warns and offers the prompt again.
fn applyProjectAction(host: *SessionHost, action: project_config.ProjectMcpAction, success: localized.LocalizedText) !void {
    const active = host.state() orelse return error.SessionNotFound;
    const reducing = switch (action) {
        .reject, .reset => true,
        .approve, .approve_all => false,
    };
    switch (config_runtime.attemptProjectMcpMutation(host.alloc, active.workspace_root, action)) {
        .outcome => |outcome| {
            try notice(host, success, "neutral");
            switch (outcome) {
                .unchanged => {},
                .committed => |committed| {
                    if (committed.authority_reduced) {
                        if (active.mcp) |runtime| _ = runtime.revokeWorkspaceExceptNames(&.{});
                    }
                    try scheduleReload(host, committed.authority_reduced);
                },
            }
        },
        .failure => |err| {
            // A possibly committed revocation cannot retain the previous live
            // authority, even if the profile store could not prove its commit.
            if (err == error.SettingsCommitIndeterminate and reducing) {
                if (active.mcp) |runtime| _ = runtime.revokeWorkspaceExceptNames(&.{});
                try notice(host, localized.text(.app_commands, "mcp_project_uncertain"), "warning");
            } else try notice(host, localized.format(.app_commands, "mcp_project_failed", &.{.{ .string = @errorName(err) }}), "warning");
        },
    }
}

fn replacesConfiguration(args: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, args, " \t");
    const operation = tokens.next() orelse return false;
    return std.mem.eql(u8, operation, "reload") or std.mem.eql(u8, operation, "add") or
        std.mem.eql(u8, operation, "remove") or std.mem.eql(u8, operation, "trust");
}

/// operation_mutex excludes another collector/mutation; dispatch_mutex never
/// covers cancellation joins, so in-flight I/O and broker completion can drain.
fn stopConfigurationJobs(host: *SessionHost) void {
    discardAuthentication(host, "reload");
    if (host.command_extensions.reload) |task| {
        task.deinit();
        host.command_extensions.reload = null;
    }
}

fn discardAuthentication(host: *SessionHost, reason: []const u8) void {
    const task = host.command_extensions.authentication orelse return;
    telemetry.log(.info, "mcp", .{}, "discarding pending authentication server={s} reason={s}", .{ task.server_name, reason });
    task.deinit();
    host.command_extensions.authentication = null;
}

/// The startup trust prompt yields to an explicit configuration command; it
/// is offered again once that command's reload settles.
fn retractProjectTrust(host: *SessionHost) void {
    if (host.command_extensions.project_trust) |*pending| pending.deinit(host.alloc);
    host.command_extensions.project_trust = null;
}

/// The last client left: end the jobs and prompts its commands started, as
/// main's process exit did, so they never retain the session. Escape's
/// prompt suppression lasted only for that process.
pub fn releaseClientJobs(host: *SessionHost) void {
    host.command_extensions.operation_mutex.lockUncancelable(io_mod.getIo());
    defer host.command_extensions.operation_mutex.unlock(io_mod.getIo());
    var binding = host.environment.bind();
    defer binding.deinit();
    const state = &host.command_extensions;
    discardAuthentication(host, "shutdown");
    if (state.reload) |task| {
        task.deinit();
        state.reload = null;
    }
    retractProjectTrust(host);
    if (state.pending) |*pending| pending.deinit(host.alloc);
    state.pending = null;
    if (state.resource_template) |*pending| pending.deinit(host.alloc);
    state.resource_template = null;
    state.trust_suppressed = false;
}

fn scheduleReload(host: *SessionHost, authority_reduced: bool) !void {
    if (host.command_extensions.reload != null) return error.SessionBusy;
    host.command_extensions.reload = try extension_state.Reload.prepare(host, authority_reduced);
}

fn startScheduledReload(host: *SessionHost) !void {
    const task = host.command_extensions.reload orelse return;
    if (task.started) return;
    task.start() catch |err| {
        if (task.authority_reduced) {
            // Revocation already committed. A missing worker must not retain
            // old authority; run the same reconciliation outside dispatch.
            task.started = true;
            task.run();
            return;
        }
        host.command_extensions.reload = null;
        task.deinit();
        return err;
    };
}

fn collectReload(host: *SessionHost) !void {
    const task = host.command_extensions.reload orelse return;
    if (!task.started) {
        task.started = true;
        task.run(); // Cooperative/restricted host poll owns real reconciliation.
    }
    if (!task.done.load(.acquire)) return;
    host.command_extensions.reload = null;
    defer task.deinit();
    if (task.menu) |ticket| return replyMenuReload(host, task, ticket);
    if (task.cancel.load(.acquire)) return;
    var arena = std.heap.ArenaAllocator.init(host.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    if (task.failure) |err| {
        if (err == error.Cancelled) return;
        telemetry.log(.warn, "mcp", .{}, "profile reload retained current runtime err={s}", .{@errorName(err)});
        return notice(host, localized.text(.app_commands, if (err == error.McpAuthorityReducedReloadFailed) "mcp_authority_unavailable" else "mcp_reload_retained"), "warning");
    }
    switch (task.result.?) {
        .retained => |failure| {
            // Startup has no prior runtime to retain; it reports the failure.
            if (task.startup) return notice(host, failure, "warning");
            try notice(host, localized.format(.app_commands, "mcp_reload_retained_detail", try a.dupe(localized.Arg, &.{.{ .text = failure }})), "warning");
        },
        .published => |published| {
            if (task.startup) {
                if (published.startup_notice) |text| try notice(host, text, "warning");
                return;
            }
            if (published.decision == .ready) {
                return notice(host, localized.text(.app_commands, if (published.configured == 0) "mcp_reload_empty" else "mcp_reload_ok"), "neutral");
            }
            const text: localized.LocalizedText = switch (published.unavailable.len) {
                0 => localized.text(.app_commands, "mcp_reload_unavailable"),
                1 => localized.format(.app_commands, "mcp_reload_one", try a.dupe(localized.Arg, &.{.{ .string = published.unavailable[0] }})),
                else => many: {
                    var names: std.Io.Writer.Allocating = .init(a);
                    for (published.unavailable, 0..) |name, index| try names.writer.print("{s}'{s}'", .{ if (index > 0) ", " else "", name });
                    break :many .{ .concat = try a.dupe(localized.LocalizedText, &.{
                        localized.format(.app_commands, "mcp_reload_many", try a.dupe(localized.Arg, &.{.{ .unsigned = published.unavailable.len }})),
                        .{ .literal = names.written() },
                        localized.text(.app_commands, "mcp_list_details"),
                    }) };
                },
            };
            try notice(host, text, "warning");
        },
    }
}

/// A menu reload's outcome is its request's reply, never a transcript line.
fn replyMenuReload(host: *SessionHost, task: *extension_state.Reload, ticket: extension_state.MenuTicket) !void {
    var arena = std.heap.ArenaAllocator.init(host.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var failed = true;
    const feedback: ?localized.LocalizedText = if (task.cancel.load(.acquire))
        null
    else if (task.failure) |err|
        if (err == error.Cancelled) null else localized.format(.app_auth, "mcp_reload_failed", try a.dupe(localized.Arg, &.{.{ .string = @errorName(err) }}))
    else switch (task.result.?) {
        .retained => localized.text(.app_auth, "mcp_reload_retained"),
        .published => |published| published: {
            if (published.decision == .ready) {
                failed = false;
                break :published localized.text(.app_auth, "mcp_reloaded");
            }
            failed = false;
            break :published localized.format(.app_auth, if (published.unavailable.len == 1) "mcp_reload_unavailable_one" else "mcp_reload_unavailable_many", try a.dupe(localized.Arg, &.{.{ .unsigned = published.unavailable.len }}));
        },
    };
    const rendered = if (feedback) |text| try text.render(a, ticket.locale) else null;
    const reply = try @import("mcp_menu.zig").actionReply(host, a, ticket.locale, rendered, failed);
    @import("mcp_menu.zig").reply(host, ticket.connection_id, ticket.request_id, reply);
}

/// Reconcile in place so every tool callback and child authority snapshot sees
/// the same live runtime. Trust is workspace admission, never tool permission.
pub fn runReload(task: *extension_state.Reload) !extension_state.ReloadOutcome {
    const host = task.host;
    const alloc = task.alloc;
    const active = host.state() orelse return error.SessionNotFound;
    if (active.mcp_source == .acp_supplied) return error.McpRuntimeUnavailable;
    const names = builtin_mcp.previewNativeWorkspaceAuthority(host.alloc, task.workspace_root) catch |err| {
        const revoked = if (active.mcp) |runtime| runtime.revokeWorkspaceExceptNames(&.{}) or task.authority_reduced else task.authority_reduced;
        if (revoked) return error.McpAuthorityReducedReloadFailed;
        return err;
    };
    defer mcp_contract.freeOwnedStrings(host.alloc, names);
    const reduced = if (active.mcp) |runtime| runtime.revokeWorkspaceExceptNames(names) or task.authority_reduced else task.authority_reduced;
    const candidate = builtin_mcp.loadRuntime(host.alloc, task.workspace_root, .{ .form = true, .url = true }) catch |err| {
        if (reduced) return error.McpAuthorityReducedReloadFailed;
        return err;
    };
    var owned = candidate != null;
    defer if (owned) {
        candidate.?.deinit();
        host.alloc.destroy(candidate.?);
    };
    if (task.cancel.load(.acquire)) return error.Cancelled;
    if (active.mcp) |runtime| {
        if (try runtime.reconcileText(candidate, &task.cancel, !reduced)) |failure| {
            defer failure.deinit(host.alloc);
            return .{ .retained = try failure.clone(alloc) };
        }
        try runtime.reloadCatalogs(&task.cancel);
    } else if (candidate) |runtime| {
        // Transfer ownership before any server I/O: menu queries can observe
        // connecting servers and each worker's independently published result.
        // Reload cancellation joins discovery before the host frees this runtime.
        host.runtime.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        active.mcp = runtime;
        host.runtime.subagent_authority_mutex.unlock(io_mod.getIo());
        owned = false;
        runtime.connectAllCancellable(builtin_tools.registry, &task.cancel);
        if (task.cancel.load(.acquire)) return error.Cancelled;
        if (!reduced) if (try runtime.requiredStartupFailureText(alloc, @intCast(@max(io_mod.milliTimestamp(), 0)))) |failure| return .{ .retained = failure };
    }
    var snapshot = if (active.mcp) |runtime|
        try runtime.snapshotHealth(alloc, @intCast(@max(io_mod.milliTimestamp(), 0)))
    else
        mcp_health.Snapshot{ .captured_at_ms = 0, .servers = &.{} };
    defer if (active.mcp != null) snapshot.deinit(alloc);
    return extension_state.ReloadOutcome.publish(alloc, snapshot, task.startup);
}

fn beginResourceTemplate(host: *SessionHost, server: []const u8, uri: []const u8) ![]const u8 {
    const state = &host.command_extensions;
    if (state.busy() or host.interactions.pendingCount() != 0) return error.InteractionPending;
    const name = try host.alloc.dupe(u8, server);
    errdefer host.alloc.free(name);
    const template = try host.alloc.dupe(u8, uri);
    errdefer host.alloc.free(template);
    const variables = try resource_template.variables(host.alloc, uri);
    errdefer resource_template.freeVariables(host.alloc, variables);
    if (variables.len == 0) return error.McpResourceTemplateInvalid;
    var arena = std.heap.ArenaAllocator.init(host.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();
    const Field = struct { id: []const u8, label: []const u8, type: []const u8 = "text", required: bool = true };
    const fields = try alloc.alloc(Field, variables.len);
    for (variables, fields) |variable, *field| field.* = .{ .id = variable, .label = (try @import("../shared/text_utils.zig").encodeTerminalSafeInline(alloc, variable, 256)).bytes };
    const json = try std.json.Stringify.valueAlloc(alloc, .{ .fields = fields, .submit_label = localized.text(.app_auth, "mcp_read_resource") }, .{});
    var payload = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer payload.deinit();
    var pending = extension_state.ResourceTemplate{ .host = host, .server_name = name, .uri_template = template, .variables = variables };
    try pending.interaction.open(&host.interactions, .{ .kind = .form, .scope = .{ .app = .mcp_resource }, .title = localized.text(.app_auth, "mcp_resource_title"), .description = localized.text(.app_auth, "mcp_untrusted_content"), .payload = payload.value });
    const id = pending.interaction.id.?;
    state.resource_template = pending;
    return id;
}

fn collectResourceRead(host: *SessionHost) !void {
    const pending = if (host.command_extensions.resource_template) |*value| value else return;
    if (pending.phase != .reading) return;
    var response = pending.interaction.take(host.alloc) catch |err| switch (err) {
        error.Canceled, error.InteractionClosed => result: {
            pending.cancel.store(true, .release);
            break :result null;
        },
        else => return err,
    };
    if (response) |*answer| {
        answer.deinit();
        pending.cancel.store(true, .release);
    }
    if (!pending.started) {
        if (pending.cancel.load(.acquire)) {
            pending.started = true;
            pending.done.store(true, .release);
        } else pending.startRead() catch |err| {
            pending.failure = err;
            pending.started = true;
            pending.done.store(true, .release);
        };
    }
    if (pending.done.load(.acquire)) pending.joinRead();
}

fn showResourceChoice(host: *SessionHost, pending: *extension_state.ResourceTemplate) !void {
    const Option = struct { id: []const u8, label: localized.LocalizedText };
    var options = [_]Option{
        .{ .id = "cancel", .label = localized.text(.app_auth, "mcp_close_preview") },
        .{ .id = "close", .label = localized.text(.app_auth, "mcp_close_preview") },
    };
    const previewing = pending.phase == .preview;
    if (previewing) options[0] = .{ .id = "insert", .label = localized.text(.app_auth, "mcp_insert_preview") };
    const prompt: localized.LocalizedText = if (previewing) .{ .literal = pending.preview.?.display } else localized.text(.app_auth, "mcp_reading_resource");
    const json = try std.json.Stringify.valueAlloc(host.alloc, .{ .prompt = prompt, .options = options[0..if (previewing) @as(usize, 2) else 1], .multi = false }, .{});
    defer host.alloc.free(json);
    var payload = try std.json.parseFromSlice(std.json.Value, host.alloc, json, .{});
    defer payload.deinit();
    try pending.interaction.open(&host.interactions, .{ .kind = .choice, .scope = .{ .app = .mcp_resource }, .title = localized.text(.app_auth, "mcp_resource_title"), .description = localized.text(.app_auth, "mcp_untrusted_content"), .payload = payload.value });
}

fn collectResourceTemplate(host: *SessionHost) !bool {
    const state = &host.command_extensions;
    const pending = if (state.resource_template) |*value| value else return false;
    if (pending.phase == .reading) {
        if (!pending.done.load(.acquire)) return true;
        const cancelled = pending.cancel.load(.acquire);
        if (pending.failure != null or cancelled) {
            const failure = pending.failure;
            pending.deinit(host.alloc);
            state.resource_template = null;
            if (!cancelled) if (failure) |err| if (err != error.Cancelled) try notice(host, localized.format(.app_auth, "mcp_preview_failed", &.{.{ .string = @errorName(err) }}), "warning");
            return true;
        }
        pending.interaction.cancel();
        pending.phase = .preview;
        showResourceChoice(host, pending) catch |err| {
            pending.deinit(host.alloc);
            state.resource_template = null;
            return err;
        };
        return true;
    }
    var response = pending.interaction.take(host.alloc) catch |err| switch (err) {
        error.Canceled, error.InteractionClosed => {
            pending.deinit(host.alloc);
            state.resource_template = null;
            return true;
        },
        else => return err,
    };
    if (response == null) return true;
    defer response.?.deinit();
    errdefer {
        pending.deinit(host.alloc);
        state.resource_template = null;
    }
    if (pending.preview) |preview| {
        const selected = response.?.value.value.object.get("selected").?.array.items[0].string;
        if (std.mem.eql(u8, selected, "insert")) {
            const store = if (host.drafts) |*drafts| drafts else return error.SessionNotFound;
            var draft = try store.snapshot(host.alloc);
            defer draft.deinit();
            const separator = if (draft.draft.text.len == 0) "" else "\n\n";
            const length = try std.math.add(usize, draft.draft.text.len, separator.len + preview.insert.len);
            if (length > @import("../input/paste_framing.zig").default_input_limits.composer_bytes) return error.InputLimitExceeded;
            const text = try std.mem.concat(host.alloc, u8, &.{ draft.draft.text, separator, preview.insert });
            defer host.alloc.free(text);
            _ = try store.update(draft.draft.revision, text, draft.draft.attachments, draft.draft.skills, draft.draft.skill_tokens, draft.draft.skill_paths);
            var updated = try store.snapshot(host.alloc);
            defer updated.deinit();
            try host.publish(.{ .type = "draft", .draft = updated.draft, .origin_connection_id = @as(u64, 0) });
        }
        pending.deinit(host.alloc);
        state.resource_template = null;
        return true;
    }
    const values = response.?.value.value.object.get("values").?.object;
    const arguments = try host.alloc.alloc(resource_template.Argument, pending.variables.len);
    defer host.alloc.free(arguments);
    for (pending.variables, arguments) |name, *argument| argument.* = .{ .name = name, .value = values.get(name).?.string };
    pending.resolved_uri = try resource_template.expand(host.alloc, pending.uri_template, arguments);
    pending.phase = .reading;
    try showResourceChoice(host, pending);
    host.requestMaintenance();
    return true;
}

/// Main's startup decision for one pending project server. The broker choice
/// carries `project_mcp_server` so a terminal can present it as main's inline
/// `[1] approve  [2] approve all  [3] reject  [esc]` prompt.
fn offerProjectTrust(host: *SessionHost) !void {
    const state = &host.command_extensions;
    if (!state.auto_trust or state.trust_suppressed or state.busy() or host.interactions.pendingCount() != 0) return;
    const active = host.state() orelse return;
    const runtime = active.mcp orelse return;
    if (!runtime.acquireUse()) return;
    defer runtime.releaseUse();
    const name = (try runtime.firstPendingWorkspaceName(host.alloc)) orelse return;
    errdefer host.alloc.free(name);
    var display = try @import("../shared/text_utils.zig").encodeTerminalSafeInline(host.alloc, name, 256);
    defer display.deinit(host.alloc);
    const json = try std.json.Stringify.valueAlloc(host.alloc, .{
        .prompt = localized.format(.app_auth, "project_mcp_broker_prompt", &.{.{ .string = display.bytes }}),
        .options = &.{
            .{ .id = "approve", .label = localized.text(.app_auth, "mcp_approve") },
            .{ .id = "approve_all", .label = localized.text(.app_auth, "mcp_approve_all") },
            .{ .id = "reject", .label = localized.text(.app_auth, "mcp_reject") },
        },
        .multi = false,
        .project_mcp_server = display.bytes,
    }, .{});
    defer host.alloc.free(json);
    var payload = try std.json.parseFromSlice(std.json.Value, host.alloc, json, .{});
    defer payload.deinit();
    var pending = extension_state.ProjectTrust{ .server_name = name };
    try pending.interaction.open(&host.interactions, .{ .kind = .choice, .scope = .{ .app = .mcp_trust }, .title = localized.text(.app_auth, "mcp_trust_title"), .payload = payload.value });
    state.project_trust = pending;
}

fn collectProjectTrust(host: *SessionHost) !bool {
    const state = &host.command_extensions;
    const pending = if (state.project_trust) |*value| value else return false;
    var response = pending.interaction.take(host.alloc) catch |err| switch (err) {
        error.Canceled, error.InteractionClosed => {
            pending.deinit(host.alloc);
            state.project_trust = null;
            state.trust_suppressed = true;
            telemetry.log(.info, "mcp", .{}, "project MCP approval prompts suppressed for process", .{});
            try notice(host, localized.text(.app_settings, "mcp_prompts_dismissed"), "neutral");
            return true;
        },
        else => return err,
    };
    if (response == null) return true;
    defer response.?.deinit();
    var completed = state.project_trust.?;
    state.project_trust = null;
    defer completed.deinit(host.alloc);
    var display = try @import("../shared/text_utils.zig").encodeTerminalSafeInline(host.alloc, completed.server_name, 256);
    defer display.deinit(host.alloc);
    const selected = response.?.value.value.object.get("selected").?.array.items[0].string;
    const name: []const localized.Arg = &.{.{ .string = display.bytes }};
    if (std.mem.eql(u8, selected, "approve_all")) {
        try applyProjectAction(host, .approve_all, localized.text(.app_auth, "mcp_approving_all"));
    } else if (std.mem.eql(u8, selected, "approve")) {
        try applyProjectAction(host, .{ .approve = completed.server_name }, localized.format(.app_auth, "mcp_approving", name));
    } else try applyProjectAction(host, .{ .reject = completed.server_name }, localized.format(.app_auth, "mcp_rejecting", name));
    return true;
}

fn refreshSkills(host: *SessionHost) !void {
    const active = host.state() orelse return error.SessionNotFound;
    var loaded = try runtime_setup.loadSkills(host.alloc, active.workspace_root, builtin_skills.root_policy);
    defer loaded.deinit(host.alloc);
    try host.runtime.skills.replaceLoaded(host.alloc, loaded.dir, loaded.skills, loaded.diagnostics);
    loaded = .{};
}

/// The `_reirin/skills/list` catalog query rediscovers at an idle boundary,
/// like `/skills list`; during a turn it keeps the borrowed inventory and only
/// adopts a finished refresh. Same locks as `execute`, so prompt preparation
/// never observes a catalog swap.
pub fn refreshSkillsCatalog(host: *SessionHost) !void {
    host.command_extensions.operation_mutex.lockUncancelable(io_mod.getIo());
    defer host.command_extensions.operation_mutex.unlock(io_mod.getIo());
    var binding = host.environment.bind();
    defer binding.deinit();
    host.dispatch_mutex.lockUncancelable(io_mod.getIo());
    defer host.dispatch_mutex.unlock(io_mod.getIo());
    const active = host.state() orelse return;
    if (host.running.load(.acquire) or host.backgrounds.liveness().active()) {
        _ = try host.runtime.skills.pollRefresh(host.alloc, active.workspace_root, builtin_skills.root_policy);
        return;
    }
    try refreshSkills(host);
}

fn executeSkills(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, args: []const u8, client_kind: ClientKind) !commands.Outcome {
    _ = host.state() orelse return error.SessionNotFound;
    const provider = builtin_skills.command_provider;
    const command = provider.parseCommand(args);
    // Reads retain the current inventory during a turn; only mutations require
    // an idle boundary, because the root borrows its skill generation.
    if (host.running.load(.acquire) or host.backgrounds.liveness().active()) {
        switch (command) {
            .install, .create, .remove => return error.SessionBusy,
            else => {},
        }
    } else switch (command) {
        .list, .show => try refreshSkills(host),
        .install, .create, .remove, .path, .usage => if (host.runtime.skills.dir.len == 0) try refreshSkills(host),
    }
    switch (command) {
        .install, .create, .remove => if (host.runtime.skills.dir.len == 0) return error.HomeNotSet,
        else => {},
    }
    var result = try provider.executeCommand(alloc, command, .{ .skills_dir = host.runtime.skills.dir, .find_ctx = &host.runtime.skills, .find_skill = findSkill });
    defer result.deinit(alloc);
    return switch (result) {
        .open_menu => result: {
            if (host.runtime.skills.diagnostics.len > 0) {
                const diagnostic = try skill_presentation.discoverySummary(alloc, host.runtime.skills.diagnostics, .{});
                defer diagnostic.deinit(alloc);
                try host.publish(.{ .type = "notice", .level = "info", .text = diagnostic });
            }
            break :result .{ .open = .{ .surface = .skills } };
        },
        // Like main, the TUI opens the menu on that skill; other clients
        // keep the skill file as text.
        .focus_menu => |name| if (client_kind == .tui)
            .{ .open = .{ .surface = .skills, .focus = try alloc.dupe(u8, name) } }
        else
            skillDetail(host, alloc, name),
        .notice => |value| result: {
            if (value.reload) try refreshSkills(host);
            break :result .{ .text = try withSkillDiagnostics(host, alloc, locale, value.text) };
        },
        .installed => |installed| result: {
            try refreshSkills(host);
            var parts: std.ArrayList(localized.LocalizedText) = .empty;
            defer freeTextParts(alloc, &parts);
            for (installed.installed.items) |name| try appendOwnedText(alloc, &parts, try localized.formatTuple(alloc, .app_commands, "skill_installed", .{name}));
            break :result .{ .text = try withSkillDiagnostics(host, alloc, locale, .{ .concat = parts.items }) };
        },
    };
}

fn findSkill(raw: *anyopaque, name: []const u8) ?skill_commands.SkillInfo {
    const runtime: *skill_runtime.Runtime = @ptrCast(@alignCast(raw));
    var fallback: ?skill_runtime.Skill = null;
    for (runtime.items) |skill| {
        if (!std.mem.eql(u8, skill.name, name)) continue;
        if (skill_runtime.isManagedInstallSkill(skill)) return skillInfo(skill);
        if (fallback == null) fallback = skill;
    }
    return if (fallback) |skill| skillInfo(skill) else null;
}

fn skillInfo(skill: skill_runtime.Skill) skill_commands.SkillInfo {
    return .{ .path = skill.path, .source_label = skill_runtime.skillSourceText(skill.source), .managed_install = skill_runtime.isManagedInstallSkill(skill) };
}

fn skillDetail(host: *SessionHost, alloc: Allocator, name: []const u8) !commands.Outcome {
    const skill = switch (skill_runtime.resolveSkill(host.runtime.skills.items, name, null)) {
        .found => |skill| skill,
        .ambiguous_name => return .{ .open = .{ .surface = .skills } },
        .not_found, .name_location_mismatch => return error.SkillNotFound,
    };
    switch (try skill_runtime.openValidatedSkillCandidate(alloc, skill.*)) {
        .current => |value| {
            var candidate = value;
            defer candidate.deinit();
            return .{ .text = try io_mod.readFileToEnd(alloc, candidate.skillFile(), host.state().?.max_tool_result_bytes) };
        },
        .missing, .name_mismatch, .skipped => return error.SkillUnavailable,
    }
}

fn withSkillDiagnostics(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, body: localized.LocalizedText) ![]u8 {
    if (host.runtime.skills.diagnostics.len == 0) return body.render(alloc, locale);
    const diagnostic = try skill_presentation.discoverySummary(alloc, host.runtime.skills.diagnostics, .{});
    defer diagnostic.deinit(alloc);
    return (localized.LocalizedText{ .concat = &.{ body, .{ .literal = "\n" }, diagnostic } }).render(alloc, locale);
}

const TestHost = struct {
    fn discard(_: ?*anyopaque, _: []const u8) !void {}

    fn init(alloc: Allocator, home: []const u8, workspace: []const u8) !SessionHost {
        const acp = @import("engine/runtime.zig");
        const jsonrpc = @import("../shared/jsonrpc.zig");
        var source: std.process.Environ.Map = .init(alloc);
        defer source.deinit();
        try source.put("HOME", home);
        var host: SessionHost = .{
            .alloc = alloc,
            .runtime = acp.runtimeState(alloc, @import("host.zig").defaultConfig(), jsonrpc.Writer.initCallback(null, discard)),
            .environment = try @import("environment.zig").Environment.init(alloc, &source),
            .events = @import("event_log.zig").EventLog.init(alloc),
            .transcript = @import("transcript.zig").TranscriptModel.init(alloc),
            .interactions = @import("interactions.zig").Broker.init(alloc, "extensions-session"),
        };
        errdefer host.deinit();
        host.runtime.cfg.cooperative = true;
        host.runtime.workspace_root = try alloc.dupe(u8, workspace);
        const session_id = try alloc.dupe(u8, "extensions-session");
        errdefer alloc.free(session_id);
        host.runtime.active_session = .{
            .session_id = session_id,
            .model = try alloc.dupe(u8, "test-model"),
            .mode = "code",
            .workspace_root = host.runtime.workspace_root,
            .api_key = "",
            .agent_step_limit = 4,
            .max_tool_result_bytes = 65536,
            .fast_mode = false,
            .effort = .auto,
            .permission_mode = .ask,
            .permission_rules = .{},
            .session_rt = .{},
            .cancel_flag = .init(false),
            .pending_prompt_id = null,
        };
        return host;
    }

    fn finishReload(host: *SessionHost) !void {
        if (host.command_extensions.reload) |task| {
            if (comptime !@import("builtin").single_threaded) {
                if (task.thread) |thread| {
                    thread.join();
                    task.thread = null;
                }
            }
            try poll(host);
        }
    }

    fn answer(host: *SessionHost, id: []const u8, confirmed: bool) !void {
        var object: std.json.ObjectMap = .empty;
        defer object.deinit(host.alloc);
        try object.put(host.alloc, "confirmed", .{ .bool = confirmed });
        try host.interactions.respond(7, id, .{ .object = object });
        try poll(host);
        try finishReload(host);
    }
};

test "host MCP initialization preserves supplied ACP authority and reloads native profiles" {
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try test_env.writeTempFile(&home.tmp, ".reirin/mcp.json", "{\"mcp\":{\"profile\":{\"type\":\"local\",\"command\":[\"unused\"],\"enabled\":false}}}");
    for ([_]bool{ false, true }) |native| {
        var host = try TestHost.init(alloc, home.home, home.root);
        defer host.deinit();
        const active = host.state().?;
        active.mcp_source = if (native) .native else .acp_supplied;
        const supplied = try alloc.create(mcp_runtime.McpRuntime);
        supplied.* = mcp_runtime.McpRuntime.init(alloc);
        active.mcp = supplied;
        try supplied.addServer(.{ .name = try alloc.dupe(u8, "client"), .command = try alloc.dupe(u8, "unused"), .enabled = false });
        try initialize(&host);
        if (native) {
            try std.testing.expect(host.command_extensions.reload != null);
            try TestHost.finishReload(&host);
            try std.testing.expectEqual(@as(usize, 1), active.mcp.?.servers.items.len);
            try std.testing.expectEqualStrings("profile", active.mcp.?.servers.items[0].config.name);
        } else {
            try poll(&host);
            try std.testing.expect(host.command_extensions.reload == null);
            try std.testing.expect(active.mcp == supplied);
            try std.testing.expectEqual(@as(usize, 1), supplied.servers.items.len);
            try std.testing.expectEqualStrings("client", supplied.servers.items[0].config.name);
        }
    }
}

test "host skills commands create show install and remove through persistent catalog" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const created = try execute(&host, a, .en, .skills, "create review", .acp);
    try std.testing.expect(created == .text);
    try std.testing.expect(std.mem.startsWith(u8, created.text, "Created "));
    try std.testing.expectEqual(@as(usize, 1), host.runtime.skills.items.len);
    try std.testing.expectEqualStrings("review", host.runtime.skills.items[0].name);
    const detail = try execute(&host, a, .en, .skills, "show review", .acp);
    try std.testing.expect(detail == .text);
    try std.testing.expect(std.mem.find(u8, detail.text, "name: review") != null);
    const focused = try execute(&host, a, .en, .skills, "show review", .tui);
    try std.testing.expectEqual(commands.Surface.skills, focused.open.surface);
    try std.testing.expectEqualStrings("review", focused.open.focus.?);
    try std.testing.expectEqualStrings("{\"kind\":\"open\",\"open\":\"skills\",\"focus\":\"review\"}", try commands.encode(a, focused));
    const missing = try execute(&host, a, .en, .skills, "show missing", .tui);
    try std.testing.expectEqualStrings("Skill 'missing' not found.", missing.text);
    try std.testing.expectEqual(commands.Surface.skills, (try execute(&host, a, .ja, .skills, "list", .acp)).open.surface);
    _ = try execute(&host, a, .en, .skills, "remove review", .acp);
    try std.testing.expectEqual(@as(usize, 0), host.runtime.skills.items.len);

    try @import("../shared/test_env.zig").writeTempFile(&home.tmp, "source/SKILL.md", "---\nname: imported\ndescription: Real local source\n---\nImported instructions.\n");
    const source = try std.fs.path.join(a, &.{ home.home, "source" });
    const installed = try execute(&host, a, .en, .skills, try std.fmt.allocPrint(a, "install {s}", .{source}), .acp);
    try std.testing.expect(installed == .text);
    try std.testing.expect(std.mem.find(u8, installed.text, "Installed: imported") != null);
    try std.testing.expectEqualStrings("imported", host.runtime.skills.items[0].name);
}

test "host skills list reports a bounded discovery warning with an escaped candidate path" {
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try test_env.writeTempFile(&home.tmp, "workspace/skills/hostile\npath/SKILL.md", "---\ndescription: Invalid metadata\n---\nbody-sentinel\n");
    for ([_][]const u8{ "one", "two", "three", "four" }) |name| {
        const path = try std.fmt.allocPrint(alloc, ".reirin/skills/{s}/SKILL.md", .{name});
        defer alloc.free(path);
        try test_env.writeTempFile(&home.tmp, path, "---\ndescription: Invalid metadata\n---\nbody-sentinel\n");
    }
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const listed = try execute(&host, a, .en, .skills, "list", .acp);

    try std.testing.expectEqual(commands.Surface.skills, listed.open.surface);
    try std.testing.expectEqual(@as(usize, 5), host.runtime.skills.diagnostics.len);
    const events = host.events.replay(0).events;
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("notice", events[0].event.object.get("type").?.string);
    const warning = (try localized.renderJson(a, events[0].event.object.get("text").?, .en)).?;
    try std.testing.expect(std.mem.startsWith(u8, warning, "skill discovery warning: "));
    try std.testing.expect(std.mem.find(u8, warning, "hostile&#x0a;path") != null);
    try std.testing.expect(std.mem.findScalar(u8, warning, '\n') == null);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, warning, "candidate \""));
    try std.testing.expect(std.mem.find(u8, warning, "1 additional diagnostic omitted") != null);
    try std.testing.expect(std.mem.find(u8, warning, "body-sentinel") == null);
}

test "host skills remove prefers a managed match after a workspace duplicate and refreshes once" {
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try test_env.writeTempFile(&home.tmp, ".reirin/skills/review/SKILL.md", "---\nname: review\n---\nmanaged body\n");
    const workspace_body = "---\nname: review\n---\nworkspace body\n";
    try test_env.writeTempFile(&home.tmp, "workspace/.agents/skills/review/SKILL.md", workspace_body);
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try execute(&host, a, .en, .skills, "list", .acp);
    try std.testing.expectEqual(@as(usize, 2), host.runtime.skills.items.len);
    try std.testing.expectEqual(skill_runtime.SkillSource.workspace_agents, host.runtime.skills.items[0].source);
    try std.testing.expectEqual(skill_runtime.SkillSource.global_reirin, host.runtime.skills.items[1].source);
    const generation = host.runtime.skills.next_refresh_generation;

    const removed = try execute(&host, a, .en, .skills, "remove review", .acp);

    try std.testing.expect(removed == .text);
    try std.testing.expectEqualStrings("Removed skill 'review'.", removed.text);
    try std.testing.expectEqual(generation + 1, host.runtime.skills.next_refresh_generation);
    try std.testing.expectEqual(generation + 1, host.runtime.skills.fresh_through_generation);
    try std.testing.expectEqual(@as(usize, 1), host.runtime.skills.items.len);
    try std.testing.expectEqual(skill_runtime.SkillSource.workspace_agents, host.runtime.skills.items[0].source);
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.access(io_mod.getIo(), ".reirin/skills/review", .{}));
    try home.tmp.dir.access(io_mod.getIo(), "workspace/.agents/skills/review/SKILL.md", .{});
    const workspace_path = try std.fs.path.join(a, &.{ home.root, ".agents", "skills", "review", "SKILL.md" });
    const remaining_body = try test_env.readAbsoluteFile(a, workspace_path, 1024);
    try std.testing.expectEqualStrings(workspace_body, remaining_body);
}

test "host skills catalog query rediscovers when idle and adopts only a finished refresh during a turn" {
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    const mcp_menu = @import("mcp_menu.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    const before = try mcp_menu.skills(&host, alloc);
    defer alloc.free(before);
    try std.testing.expect(std.mem.find(u8, before, "\"added\"") == null);

    try test_env.writeTempFile(&home.tmp, "workspace/.agents/skills/added/SKILL.md", "---\nname: added\ndescription: Added after startup\n---\nbody\n");
    const idle = try mcp_menu.skills(&host, alloc);
    defer alloc.free(idle);
    try std.testing.expect(std.mem.find(u8, idle, "\"added\"") != null);

    host.running.store(true, .release);
    defer host.running.store(false, .release);
    try test_env.writeTempFile(&home.tmp, "workspace/.agents/skills/late/SKILL.md", "---\nname: late\ndescription: Added during a turn\n---\nbody\n");
    const busy = try mcp_menu.skills(&host, alloc);
    defer alloc.free(busy);
    try std.testing.expect(std.mem.find(u8, busy, "\"late\"") == null);
    try std.testing.expect(host.runtime.skills.refresh_task == null);

    _ = try host.runtime.skills.requestRefresh(alloc, home.root, home.home, builtin_skills.root_policy);
    const task = host.runtime.skills.refresh_task.?;
    if (task.thread) |thread| {
        thread.join();
        task.thread = null;
    }
    const adopted = try mcp_menu.skills(&host, alloc);
    defer alloc.free(adopted);
    try std.testing.expect(std.mem.find(u8, adopted, "\"late\"") != null);
    try std.testing.expect(std.mem.find(u8, adopted, "\"added\"") != null);
}

const app_commands_messages = @import("../i18n/messages/app_commands.zig");

test "host MCP reload reconciles real runtime and trust commands apply directly without changing permission mode" {
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const test_env = @import("../shared/test_env.zig");
    try test_env.writeTempFile(&home.tmp, ".reirin/mcp.json", "{\"mcp\":{\"profile\":{\"type\":\"local\",\"command\":[\"unused\"],\"enabled\":false}}}");
    try test_env.writeTempFile(&home.tmp, "workspace/.mcp.json", "{\"mcpServers\":{\"project\":{\"command\":\"unused\",\"enabled\":false}}}");
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const reloading = try execute(&host, a, .en, .mcp, "reload", .acp);
    try std.testing.expectEqualStrings(app_commands_messages.text(.en, .mcp_reconnecting), reloading.text);
    try TestHost.finishReload(&host);
    const runtime = host.state().?.mcp.?;
    try std.testing.expectEqual(@as(usize, 2), runtime.servers.items.len);
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(alloc);
    defer capture.deinit();
    try host.attach(capture.sessionConnection(.en));
    defer _ = host.detach(7);
    const before_events = host.events.last_seq;
    try std.testing.expect(try execute(&host, a, .en, .mcp, "trust approve project", .acp) == .none);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try TestHost.finishReload(&host);
    try std.testing.expect(host.state().?.mcp.? == runtime);
    try std.testing.expectEqual(@import("../shared/types.zig").PermissionMode.ask, host.state().?.permission_mode);
    var after = try config_runtime.loadProjectMcpChoicesFromHome(alloc, home.home, home.root);
    defer after.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), after.choices.approved.len);
    try std.testing.expectEqualStrings("project", after.choices.approved[0]);
    // Direct MCP actions report feedback without writing session events.
    try std.testing.expectEqual(before_events, host.events.last_seq);
    for ([_][]const u8{ "Approving project MCP server 'project'.", app_commands_messages.text(.en, .mcp_reload_ok) }) |expected| {
        var frame = (try capture.nextNotification(alloc, "_reirin/interaction/notice")).?;
        defer frame.deinit();
        const params = frame.value.object.get("params").?.object;
        try std.testing.expectEqualStrings("mcp", params.get("code").?.string);
        try std.testing.expectEqualStrings(expected, params.get("text").?.string);
    }
    try std.testing.expect((try capture.nextNotification(alloc, "_reirin/interaction/notice")) == null);
    try std.testing.expect(try execute(&host, a, .en, .mcp, "trust reset", .acp) == .none);
    try TestHost.finishReload(&host);
    var cleared = try config_runtime.loadProjectMcpChoicesFromHome(alloc, home.home, home.root);
    defer cleared.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), cleared.choices.approved.len);
    _ = try execute(&host, a, .en, .mcp, "remove profile", .acp);
    try TestHost.finishReload(&host);
    try std.testing.expect(host.state().?.mcp.? == runtime);
    try std.testing.expectEqual(@as(usize, 1), runtime.servers.items.len);
    try std.testing.expectEqualStrings("project", runtime.servers.items[0].config.name);
}

test "host MCP authentication validates real server before durable broker continuation" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try @import("../shared/test_env.zig").writeTempFile(&home.tmp, ".reirin/mcp.json", "{\"mcp\":{\"remote\":{\"type\":\"http\",\"url\":\"https://example.test/mcp\",\"enabled\":false}}}");
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try execute(&host, a, .en, .mcp, "reload", .acp);
    try TestHost.finishReload(&host);
    const invalid = try execute(&host, a, .en, .mcp, "auth missing", .acp);
    try std.testing.expect(invalid == .text);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    // Without --open the command only asks for consent, as in main.
    const consent = try execute(&host, a, .en, .mcp, "auth remote", .acp);
    try std.testing.expectEqualStrings("Run /mcp auth remote --open to confirm opening your browser.", consent.text);
    try std.testing.expect(host.command_extensions.authentication == null);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    // `--open` starts directly with no further broker confirmation.
    const started = try execute(&host, a, .en, .mcp, "auth remote --open", .acp);
    try std.testing.expect(started == .text);
    try std.testing.expect(host.command_extensions.authentication != null);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    releaseClientJobs(&host);
    try std.testing.expect(!host.command_extensions.busy());
}

test "host extension mutations and broker continuations wait for queued roots" {
    const alloc = std.testing.allocator;
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try @import("../shared/test_env.zig").writeTempFile(&home.tmp, "workspace/.mcp.json", "{\"mcpServers\":{\"project\":{\"command\":\"unused\",\"enabled\":false}}}");
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try execute(&host, a, .en, .mcp, "reload", .acp);
    try TestHost.finishReload(&host);
    const active = host.state().?;
    host.backgrounds = try @import("background.zig").Runtime.init(alloc, .{
        .session_id = active.session_id,
        .session = &active.session_rt,
        .writable = null,
        .write_mutex = &active.session_write_mutex,
    });
    try host.backgrounds.enqueueFollowUp(.{ .blocks = "[]" });
    try std.testing.expectError(error.SessionBusy, execute(&host, a, .en, .mcp, "reload", .acp));
    try std.testing.expectError(error.SessionBusy, execute(&host, a, .en, .skills, "create blocked", .acp));
    try std.testing.expectEqual(commands.Surface.skills, (try execute(&host, a, .en, .skills, "list", .acp)).open.surface);
    var queued = (try host.backgrounds.takeFollowUp(alloc)).?;
    queued.deinit(alloc);

    // Trust commands are mutations: a queued root blocks them before any write.
    try host.backgrounds.enqueueFollowUp(.{ .blocks = "[]" });
    try std.testing.expectError(error.SessionBusy, execute(&host, a, .en, .mcp, "trust approve project", .acp));
    var before = try config_runtime.loadProjectMcpChoicesFromHome(alloc, home.home, home.root);
    defer before.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), before.choices.approved.len);
    queued = (try host.backgrounds.takeFollowUp(alloc)).?;
    queued.deinit(alloc);
    _ = try execute(&host, a, .en, .mcp, "trust approve project", .acp);
    var after = try config_runtime.loadProjectMcpChoicesFromHome(alloc, home.home, home.root);
    defer after.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), after.choices.approved.len);
}

test "host MCP reload remains pending until collection and publishes completion once" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const test_env = @import("../shared/test_env.zig");
    try test_env.writeTempFile(&home.tmp, ".reirin/mcp.json", "{\"mcp\":{\"current\":{\"type\":\"http\",\"url\":\"https://example.invalid/mcp\",\"enabled\":false}}}");
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try execute(&host, a, .en, .mcp, "reload", .acp);
    try std.testing.expect(host.command_extensions.busy());
    try std.testing.expect(!host.command_extensions.reload.?.started);
    try TestHost.finishReload(&host);
    const original = host.state().?.mcp.?;
    const generation = original.generation;
    try test_env.writeTempFile(&home.tmp, ".reirin/mcp.json", "{\"mcp\":{}}");
    _ = try execute(&host, a, .en, .mcp, "reload", .acp);
    try std.testing.expect(host.state().?.mcp.? == original);
    try std.testing.expectEqual(@as(usize, 1), original.servers.items.len);
    const auth = try execute(&host, a, .en, .mcp, "auth current --open", .acp);
    try std.testing.expect(auth == .text);
    try std.testing.expect(std.mem.find(u8, auth.text, "reloading") != null);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
    try TestHost.finishReload(&host);
    try std.testing.expect(!host.command_extensions.busy());
    try std.testing.expectEqual(generation, original.generation);
    try std.testing.expectEqual(@as(usize, 0), original.servers.items.len);
    const completed_sequence = host.events.last_seq;
    try poll(&host);
    try std.testing.expectEqual(completed_sequence, host.events.last_seq);
}

test "host MCP reload retains current authority on invalid and required-failed candidates" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const test_env = @import("../shared/test_env.zig");
    try test_env.writeTempFile(&home.tmp, ".reirin/mcp.json", "{\"mcp\":{\"current\":{\"type\":\"local\",\"command\":[\"unused\"],\"enabled\":false}}}");
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try execute(&host, a, .en, .mcp, "reload", .acp);
    try TestHost.finishReload(&host);
    const runtime = host.state().?.mcp.?;
    const server = runtime.servers.items[0];
    for ([_][]const u8{
        "{",
        "{\"mcp\":{\"required\":{\"type\":\"local\",\"command\":[\"unused\"],\"enabled\":false,\"required\":true}}}",
    }) |candidate| {
        try test_env.writeTempFile(&home.tmp, ".reirin/mcp.json", candidate);
        _ = try execute(&host, a, .en, .mcp, "reload", .acp);
        try TestHost.finishReload(&host);
        try std.testing.expect(host.state().?.mcp.? == runtime);
        try std.testing.expectEqual(@as(usize, 1), runtime.servers.items.len);
        try std.testing.expect(runtime.servers.items[0] == server);
        try std.testing.expect(!server.lifetime.retiring.load(.acquire));
    }
}

test "host MCP preflight revokes workspace authority before strict failure without waiting for unrelated leases" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    const runtime = try alloc.create(mcp_runtime.McpRuntime);
    runtime.* = mcp_runtime.McpRuntime.init(alloc);
    host.state().?.mcp = runtime;
    try runtime.addServer(.{ .name = try alloc.dupe(u8, "workspace"), .command = try alloc.dupe(u8, "unused"), .source = .workspace, .scope = .workspace, .enabled = false, .workspace_admission = .approved });
    try std.testing.expect(runtime.acquireUse());
    defer runtime.releaseUse();
    try @import("../shared/test_env.zig").writeTempFile(&home.tmp, ".reirin/mcp.json", "{");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    _ = try execute(&host, arena.allocator(), .en, .mcp, "reload", .acp);
    const task = host.command_extensions.reload.?;
    task.started = true;
    task.run();
    try std.testing.expectEqual(error.McpAuthorityReducedReloadFailed, task.failure.?);
    try TestHost.finishReload(&host);
    var snapshot = try runtime.snapshotHealth(alloc, 0);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), snapshot.servers.len);
    try std.testing.expect(!runtime.retiring.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), runtime.active_users);
}

test "host MCP startup trust is broker owned terminal safe and Escape dismisses remaining prompts" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    const runtime = try alloc.create(mcp_runtime.McpRuntime);
    runtime.* = mcp_runtime.McpRuntime.init(alloc);
    host.state().?.mcp = runtime;
    try runtime.addServer(.{ .name = try alloc.dupe(u8, "bad\n\x1b]0;owned\x07"), .command = try alloc.dupe(u8, "unused"), .source = .workspace, .scope = .workspace, .enabled = true, .workspace_admission = .pending });
    host.command_extensions.auto_trust = true;
    try poll(&host);
    try std.testing.expectEqual(@as(usize, 0), runtime.active_users);
    try std.testing.expectEqual(@as(usize, 1), host.interactions.pendingCount());
    const json = try host.interactions.pendingJson(alloc);
    defer alloc.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const prompt = (try localized.renderJson(alloc, parsed.value.array.items[0].object.get("prompt").?, .en)).?;
    defer alloc.free(prompt);
    try std.testing.expect(@import("../shared/text_utils.zig").isTerminalSafe(prompt));
    try std.testing.expect(std.mem.findScalar(u8, prompt, '\n') == null);
    try std.testing.expect(std.mem.findScalar(u8, prompt, 0x1b) == null);
    const interaction_id = try alloc.dupe(u8, host.command_extensions.project_trust.?.interaction.id.?);
    defer alloc.free(interaction_id);
    const Capture = @import("connection_capture.zig").Capture;
    const locales = [_]i18n.Locale{ .en, .zh, .ja };
    var captures: [locales.len]Capture = undefined;
    for (&captures) |*capture| capture.* = Capture.init(alloc);
    defer for (&captures) |*capture| capture.deinit();
    defer for (0..locales.len) |index| {
        _ = host.detach(7 + index);
    };
    for (&captures, locales, 0..) |*capture, locale, index| {
        var connection = capture.sessionConnection(locale);
        connection.id += index;
        try host.attach(connection);
    }
    const before = host.events.last_seq;
    try host.interactions.cancel(7, interaction_id);
    try poll(&host);
    for (&captures, locales) |*capture, locale| {
        var notice_wire = (try capture.nextNotification(alloc, "_reirin/interaction/notice")).?;
        defer notice_wire.deinit();
        const params = notice_wire.value.object.get("params").?.object;
        try std.testing.expectEqualStrings("mcp", params.get("code").?.string);
        try std.testing.expectEqualStrings("neutral", params.get("level").?.string);
        try std.testing.expectEqualStrings(@import("../i18n/messages/app_settings.zig").text(locale, .mcp_prompts_dismissed), params.get("text").?.string);
    }
    const dismissed_seq = host.events.last_seq;
    try std.testing.expectError(error.InteractionClosed, host.interactions.cancel(7, interaction_id));
    try poll(&host);
    try std.testing.expectEqual(dismissed_seq, host.events.last_seq);
    try std.testing.expectEqual(before, dismissed_seq);
    for (&captures) |*capture| try std.testing.expect((try capture.nextNotification(alloc, "_reirin/interaction/notice")) == null);
    try std.testing.expect(host.command_extensions.project_trust == null);
    try std.testing.expect(host.command_extensions.trust_suppressed);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
}

test "host MCP project trust allocation failure releases its runtime lease" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    const runtime = try alloc.create(mcp_runtime.McpRuntime);
    runtime.* = mcp_runtime.McpRuntime.init(alloc);
    host.state().?.mcp = runtime;
    try runtime.addServer(.{ .name = try alloc.dupe(u8, "pending"), .command = try alloc.dupe(u8, "unused"), .source = .workspace, .scope = .workspace, .enabled = true, .workspace_admission = .pending });
    host.command_extensions.auto_trust = true;
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    host.alloc = failing.allocator();
    defer host.alloc = alloc;
    try std.testing.expectError(error.OutOfMemory, poll(&host));
    try std.testing.expectEqual(@as(usize, 0), runtime.active_users);
    try std.testing.expect(host.command_extensions.project_trust == null);
}

test "host MCP authentication completion releases its lease and publishes once" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    const runtime = try alloc.create(mcp_runtime.McpRuntime);
    runtime.* = mcp_runtime.McpRuntime.init(alloc);
    host.state().?.mcp = runtime;
    host.command_extensions.authentication = try extension_state.Authentication.start(&host, runtime, .en, "missing");
    try std.testing.expectEqual(@as(usize, 1), runtime.active_users);
    try poll(&host);
    try std.testing.expect(host.command_extensions.authentication == null);
    try std.testing.expectEqual(@as(usize, 0), runtime.active_users);
    const sequence = host.events.last_seq;
    try poll(&host);
    try std.testing.expectEqual(sequence, host.events.last_seq);
}

fn checkReloadPreparationFailures(alloc: Allocator, host: *SessionHost) !void {
    const original = host.alloc;
    host.alloc = alloc;
    defer host.alloc = original;
    const task = try extension_state.Reload.prepare(host, false);
    task.deinit();
}

test "host MCP reload preparation releases every partial allocation" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    try std.testing.checkAllAllocationFailures(alloc, checkReloadPreparationFailures, .{&host});
    try std.testing.expect(host.command_extensions.reload == null);
}

fn failReloadSpawn(_: *extension_state.Reload) anyerror!std.Thread {
    return error.TestSpawnFailed;
}

test "host MCP reload spawn failure retains caller ownership and reduced authority reconciles synchronously" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    const task = try extension_state.Reload.prepare(&host, true);
    defer task.deinit();
    try std.testing.expectError(error.TestSpawnFailed, task.startWithSpawner(failReloadSpawn));
    try std.testing.expect(!task.started);
    try std.testing.expect(task.thread == null);
    try std.testing.expectEqualStrings(home.root, task.workspace_root);
    task.started = true;
    task.run();
    try std.testing.expect(task.done.load(.acquire));
    try std.testing.expect(task.failure == null);
    try std.testing.expect(task.result != null);
}

const TestMcpWriteSignal = struct {
    base: std.Io,
    vtable: std.Io.VTable,
    committed: std.Io.Event = .unset,
    frame_mutex: std.Io.Mutex = .init,
    frame_file: ?std.Io.File = null,
    var installed: ?*TestMcpWriteSignal = null;

    fn install(self: *TestMcpWriteSignal) void {
        const base = io_mod.getIo();
        self.* = .{ .base = base, .vtable = base.vtable.* };
        self.vtable.operate = operate;
        std.debug.assert(installed == null);
        installed = self;
        io_mod.setIo(.{ .userdata = base.userdata, .vtable = &self.vtable });
    }

    fn deinit(self: *TestMcpWriteSignal) void {
        io_mod.setIo(self.base);
        installed = null;
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const self = installed.?;
        const matches = switch (operation) {
            .file_write_streaming => |write| found: {
                if (std.mem.find(u8, write.header, "\"method\":\"initialize\"") != null) break :found true;
                for (write.data) |part| if (std.mem.find(u8, part, "\"method\":\"initialize\"") != null) break :found true;
                break :found false;
            },
            else => false,
        };
        const result = try self.base.vtable.operate(userdata, operation);
        if (operation == .file_write_streaming) {
            _ = result.file_write_streaming catch return result;
            const write = operation.file_write_streaming;
            self.frame_mutex.lockUncancelable(self.base);
            if (matches) self.frame_file = write.file;
            const same_file = if (self.frame_file) |file| file.handle == write.file.handle else false;
            var delimiter = std.mem.find(u8, write.header, "\n") != null;
            for (write.data) |part| delimiter = delimiter or std.mem.find(u8, part, "\n") != null;
            const committed = same_file and delimiter;
            if (committed) self.frame_file = null;
            self.frame_mutex.unlock(self.base);
            if (committed) self.committed.set(self.base);
        }
        return result;
    }
};

test "host MCP startup publishes connecting and resolved servers before stalled discovery joins" {
    try @import("test_tier").requireSlow();
    if (comptime @import("builtin").single_threaded) return @import("test_tier").skip(.platform_unsupported, "startup publication requires native workers");
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return @import("test_tier").skip(.platform_unsupported, "requires POSIX shell fixture");
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try test_env.writeTempFile(&home.tmp, ".reirin/mcp.json",
        \\{"mcp":{"stalled":{"type":"local","command":["sh","-c","while IFS= read -r line; do :; done"],"startup_timeout_ms":60000},"broken":{"type":"local","command":["/reirin-missing-startup-publication-server"]}}}
    );
    var host = try TestHost.init(alloc, home.home, home.root);
    host.runtime.cfg.cooperative = false;
    var signal: TestMcpWriteSignal = undefined;
    signal.install();
    defer signal.deinit();
    defer host.deinit();
    try std.testing.expect(host.state().?.mcp == null);
    try initialize(&host);
    try signal.committed.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });

    const Query = struct {
        host: *SessionHost,
        done: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            defer self.done.set(io_mod.getIo());
            self.check() catch |err| {
                self.failure = err;
            };
        }

        fn check(self: *@This()) !void {
            var attempts: usize = 0;
            while (true) : (attempts += 1) {
                var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena.deinit();
                const a = arena.allocator();
                const params = try std.json.parseFromSlice(std.json.Value, a, "{\"section\":\"servers\"}", .{});
                const json = try @import("mcp_menu.zig").catalog(self.host, a, .en, params.value);
                const result = try std.json.parseFromSlice(std.json.Value, a, json, .{});
                const rows = result.value.object.get("servers").?.array.items;
                // Even the first query must see every configured server while
                // initialize is blocked, rather than an empty startup catalog.
                try std.testing.expectEqual(@as(usize, 2), rows.len);
                var connecting = false;
                var failed = false;
                for (rows) |row| {
                    const name = row.object.get("name").?.string;
                    const connection = row.object.get("connection").?.string;
                    if (std.mem.eql(u8, name, "stalled")) {
                        try std.testing.expectEqualStrings("connecting", connection);
                        connecting = true;
                    } else if (std.mem.eql(u8, name, "broken")) {
                        failed = std.mem.eql(u8, connection, "failed");
                    }
                }
                try std.testing.expect(connecting);
                if (failed) return;
                try std.testing.expect(attempts < 1000);
                try io_mod.getIo().sleep(.fromMilliseconds(1), .awake);
            }
        }
    };
    var query: Query = .{ .host = &host };
    const query_thread = try io_mod.spawnThread(.{}, Query.run, .{&query});
    defer query_thread.join();
    // On a failed bounded query, cancel discovery before joining the reader.
    defer host.command_extensions.deinit(host.alloc);
    try query.done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
    if (query.failure) |err| return err;
    try std.testing.expect(!host.command_extensions.reload.?.done.load(.acquire));
    const runtime = host.state().?.mcp.?;
    try std.testing.expect(runtime.isDiscovering());

    const Shutdown = struct {
        host: *SessionHost,
        done: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.host.command_extensions.deinit(self.host.alloc);
            self.done.set(io_mod.getIo());
        }
    };
    var shutdown: Shutdown = .{ .host = &host };
    const shutdown_thread = try io_mod.spawnThread(.{}, Shutdown.run, .{&shutdown});
    defer shutdown_thread.join();
    try shutdown.done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } });
    try std.testing.expect(host.command_extensions.reload == null);
    try std.testing.expect(host.state().?.mcp.? == runtime);
    try std.testing.expect(!runtime.isDiscovering());
}

test "host MCP superseding and shutdown cancel stalled reload before joining" {
    try @import("test_tier").requireSlow();
    if (comptime @import("builtin").single_threaded) return @import("test_tier").skip(.platform_unsupported, "reload cancellation requires native workers");
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return @import("test_tier").skip(.platform_unsupported, "requires POSIX shell fixture");
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var host = try TestHost.init(alloc, home.home, home.root);
    host.runtime.cfg.cooperative = false;
    var signal: TestMcpWriteSignal = undefined;
    signal.install();
    defer signal.deinit();
    defer host.deinit();
    const original = try alloc.create(mcp_runtime.McpRuntime);
    original.* = mcp_runtime.McpRuntime.init(alloc);
    host.state().?.mcp = original;
    try std.testing.expect(original.acquireUse());
    defer original.releaseUse();
    const test_env = @import("../shared/test_env.zig");
    const stalled = "{\"mcp\":{\"stalled\":{\"type\":\"local\",\"command\":[\"sh\",\"-c\",\"while IFS= read -r line; do :; done\"],\"startup_timeout_ms\":60000}}}";
    const Transition = struct {
        host: *SessionHost,
        shutdown: bool,
        done: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            defer self.done.set(io_mod.getIo());
            if (self.shutdown) {
                self.host.command_extensions.deinit(self.host.alloc);
            } else {
                var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena.deinit();
                _ = execute(self.host, arena.allocator(), .en, .mcp, "reload", .acp) catch |err| {
                    self.failure = err;
                    return;
                };
            }
        }
    };
    for ([_]bool{ false, true }) |shutdown| {
        signal.committed = .unset;
        try test_env.writeTempFile(&home.tmp, ".reirin/mcp.json", stalled);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        _ = try execute(&host, arena.allocator(), .en, .mcp, "reload", .acp);
        try signal.committed.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        try std.testing.expect(host.command_extensions.reload != null);
        try std.testing.expect(!host.command_extensions.reload.?.done.load(.acquire));
        try std.testing.expect(host.state().?.mcp.? == original);
        try test_env.writeTempFile(&home.tmp, ".reirin/mcp.json", "{\"mcp\":{}}");
        var transition: Transition = .{ .host = &host, .shutdown = shutdown };
        const thread = try io_mod.spawnThread(.{}, Transition.run, .{&transition});
        defer thread.join();
        try transition.done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } });
        if (transition.failure) |err| return err;
        if (!shutdown) {
            try TestHost.finishReload(&host);
            const sequence = host.events.last_seq;
            try poll(&host);
            try std.testing.expectEqual(sequence, host.events.last_seq);
        }
        try std.testing.expect(!original.retiring.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), original.active_users);
    }
}

test "host MCP resource template form expands every argument and inserts the confirmed untrusted preview" {
    try @import("test_tier").requireSlow();
    if (@import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return @import("test_tier").skip(.platform_unsupported, "requires POSIX shell fixture");
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const script =
        \\while IFS= read -r line; do
        \\  id="${line#*\"id\":}"
        \\  id="${id%%,*}"
        \\  id="${id%%\}*}"
        \\  case "$line" in
        \\    *'"method":"server/discover"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found"}}\n' "$id" ;;
        \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-11-25","capabilities":{"tools":{},"resources":{}},"serverInfo":{"name":"fixture","version":"1"}}}\n' "$id" ;;
        \\    *'"method":"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[]}}\n' "$id" ;;
        \\    *'"method":"resources/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"resources":[]}}\n' "$id" ;;
        \\    *'"method":"resources/templates/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"resourceTemplates":[{"uriTemplate":"custom://project/{project}/{path}?lang={lang}&mode={mode}","name":"project"}]}}\n' "$id" ;;
        \\    *'"method":"resources/read"'*)
        \\      case "$line" in
        \\        *'custom://project/alpha%20team/src%2Flib?lang=en&mode=fast'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"contents":[{"uri":"custom://project/alpha%%20team/src%%2Flib?lang=en&mode=fast","mimeType":"text/plain","text":"line one\\n\\nline two\\u001b]0;owned\\u0007"}]}}\n' "$id" ;;
        \\        *) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32602,"message":"incorrect expanded URI"}}\n' "$id" ;;
        \\      esac ;;
        \\  esac
        \\done
    ;
    const configuration = try std.json.Stringify.valueAlloc(alloc, .{ .mcp = .{ .fixture = .{ .type = "local", .command = &[_][]const u8{ "sh", "-c", script } } } }, .{});
    defer alloc.free(configuration);
    try @import("../shared/test_env.zig").writeTempFile(&home.tmp, ".reirin/mcp.json", configuration);
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    host.drafts = try @import("drafts.zig").Store.open(alloc, home.root);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try execute(&host, a, .en, .mcp, "reload", .acp);
    try TestHost.finishReload(&host);
    const form = try execute(&host, a, .en, .mcp, "resource read fixture custom://project/{project}/{path}?lang={lang}&mode={mode}", .acp);
    try std.testing.expect(form == .interaction);
    const request = try host.interactions.pendingJson(a);
    var request_value = try std.json.parseFromSlice(std.json.Value, a, request, .{});
    defer request_value.deinit();
    const fields = request_value.value.array.items[0].object.get("fields").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), fields.len);
    for (fields, [_][]const u8{ "project", "path", "lang", "mode" }) |field, name| try std.testing.expectEqualStrings(name, field.object.get("id").?.string);
    var answer = try std.json.parseFromSlice(std.json.Value, a, "{\"values\":{\"project\":\"alpha team\",\"path\":\"src/lib\",\"lang\":\"en\",\"mode\":\"fast\"}}", .{});
    defer answer.deinit();
    try host.interactions.respond(7, form.interaction, answer.value);
    try poll(&host);
    try std.testing.expectEqual(.reading, host.command_extensions.resource_template.?.phase);
    try poll(&host);
    const preview = &host.command_extensions.resource_template.?.preview.?;
    try std.testing.expect(@import("../shared/text_utils.zig").isTerminalSafe(preview.display));
    try std.testing.expect(std.mem.find(u8, preview.insert, "alpha%20team/src%2Flib?lang=en&mode=fast") != null);
    var before = try host.drafts.?.snapshot(a);
    defer before.deinit();
    try std.testing.expectEqual(@as(u64, 0), before.draft.revision);
    try std.testing.expectEqualStrings("", before.draft.text);
    var insert = try std.json.parseFromSlice(std.json.Value, a, "{\"selected\":[\"insert\"]}", .{});
    defer insert.deinit();
    try host.interactions.respond(7, host.command_extensions.resource_template.?.interaction.id.?, insert.value);
    try poll(&host);
    try std.testing.expect(host.command_extensions.resource_template == null);
    var after = try host.drafts.?.snapshot(a);
    defer after.deinit();
    try std.testing.expectEqual(@as(u64, 1), after.draft.revision);
    try std.testing.expect(std.mem.find(u8, after.draft.text, "line one") != null);
    try std.testing.expect(std.mem.find(u8, after.draft.text, "untrusted") != null);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
}

test "host restricted profile never starts native MCP command workers" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    host.runtime.cfg.minimal_kernel = true;
    host.runtime.cfg.allow_native_tools = false;
    try initialize(&host);
    try std.testing.expect(!host.command_extensions.busy());
    try std.testing.expectError(error.McpRuntimeUnavailable, execute(&host, alloc, .en, .mcp, "reload", .acp));
    try std.testing.expect(host.command_extensions.reload == null);
    try std.testing.expect(host.state().?.mcp == null);
    try std.testing.expectEqual(@as(usize, 0), host.interactions.pendingCount());
}

test "host MCP resource Escape before read preserves the shared draft without publishing a late failure" {
    const sync = io_mod.suppressDurableSyncForTest();
    defer sync.restore();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var host = try TestHost.init(alloc, home.home, home.root);
    defer host.deinit();
    const runtime = try alloc.create(mcp_runtime.McpRuntime);
    runtime.* = mcp_runtime.McpRuntime.init(alloc);
    host.state().?.mcp = runtime;
    host.drafts = try @import("drafts.zig").Store.open(alloc, home.root);
    const revision = try host.drafts.?.update(0, "keep this draft", &.{}, &.{}, null, null);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const form = try execute(&host, a, .en, .mcp, "resource read missing memory://{name}", .acp);
    var values = try std.json.parseFromSlice(std.json.Value, a, "{\"values\":{\"name\":\"value\"}}", .{});
    defer values.deinit();
    try host.interactions.respond(7, form.interaction, values.value);
    try poll(&host);
    try std.testing.expectEqual(.reading, host.command_extensions.resource_template.?.phase);
    try std.testing.expect(!host.command_extensions.resource_template.?.started);
    const sequence = host.events.last_seq;
    try host.interactions.cancel(7, host.command_extensions.resource_template.?.interaction.id.?);
    try poll(&host);
    try std.testing.expect(host.command_extensions.resource_template == null);
    try std.testing.expectEqual(@as(usize, 0), runtime.active_users);
    try std.testing.expectEqual(sequence, host.events.last_seq);
    var draft = try host.drafts.?.snapshot(a);
    defer draft.deinit();
    try std.testing.expectEqual(revision, draft.draft.revision);
    try std.testing.expectEqualStrings("keep this draft", draft.draft.text);
}
