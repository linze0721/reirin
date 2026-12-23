//! Structured `/mcp` and `/skills` catalog queries for client menus.
//! Reads borrow the session's live MCP runtime and skills catalog. Every
//! mutation is the canonical `/mcp` command executed through
//! `command_extensions.execute`, so confirmation, trust, busy, and authority
//! rules are exactly those of the slash command; its notices become menu
//! feedback instead of transcript lines.
const std = @import("std");
const i18n = @import("../i18n/i18n.zig");
const io_mod = @import("../shared/io.zig");
const localized = @import("../i18n/localized_text.zig");
const jsonrpc = @import("../shared/jsonrpc.zig");
const text_utils = @import("../shared/text_utils.zig");
const mcp_health = @import("../mcp/health.zig");
const mcp_runtime = @import("../mcp/mcp_runtime.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const command_provider = @import("../mcp/command_provider.zig");
const completion_feature = @import("../mcp/features/completion.zig");
const resource_template = @import("../mcp/resource_template.zig");
const auth_messages = @import("../i18n/messages/app_auth.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const builtin_skills = @import("../../builtins/skills.zig");
const commands = @import("commands.zig");
const command_extensions = @import("command_extensions.zig");
const extension_state = @import("command_extension_state.zig");
const SessionHost = @import("session_host.zig").SessionHost;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Matches the in-process menu's bounded preview copy.
const max_preview_bytes: usize = 64 * 1024;
/// Long-poll ceiling for server health so a reply never stalls the dispatcher.
const max_wait_ms: u64 = 1000;
const wait_step_ms: u64 = 25;

pub const Section = enum { servers, tools, resources, prompts };

// ---------------------------------------------------------------------------
// Wire shapes

const WireServer = struct {
    name: []const u8,
    identity: ?[]const u8,
    source: []const u8,
    scope: []const u8,
    workspace_admission: ?[]const u8,
    required: bool,
    transport: []const u8,
    protocol_version: ?[]const u8,
    connection: []const u8,
    reloading: bool,
    authentication: []const u8,
    counts: mcp_health.CapabilityCounts,
    failure: ?[]const u8,
};

/// `{revision, servers, configuration_issues}`; `revision` changes whenever
/// any rendered server field changes, so clients can long-poll with `since`.
fn writeServers(alloc: Allocator, locale: i18n.Locale, snapshot: mcp_health.Snapshot) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try a.alloc(WireServer, snapshot.servers.len);
    for (snapshot.servers, rows) |server, *wire| {
        const failure: ?[]const u8 = if (server.failure != null or server.failure_kind != null) blk: {
            const text = try mcp_health.failureText(a, server.configured_name, server.failure_kind, server.failure);
            break :blk try text.render(a, locale);
        } else null;
        wire.* = .{
            .name = server.configured_name,
            .identity = server.identity_name,
            .source = @tagName(server.source),
            .scope = @tagName(server.scope),
            .workspace_admission = if (server.workspace_admission) |admission| @tagName(admission) else null,
            .required = server.required,
            .transport = @tagName(server.transport),
            .protocol_version = server.protocol_version,
            .connection = @tagName(server.connection),
            .reloading = server.reloading,
            .authentication = @tagName(server.authentication),
            .counts = server.counts,
            .failure = failure,
        };
    }
    const issues = try a.alloc([]const u8, snapshot.configuration_issues.len);
    for (snapshot.configuration_issues, issues) |issue, *text| text.* = try issue.displayMessage(a, locale);
    const body = try std.json.Stringify.valueAlloc(a, .{ .servers = rows, .configuration_issues = issues }, .{});
    var revision: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&revision, "{x:0>16}", .{std.hash.Wyhash.hash(0, body)}) catch unreachable;
    return std.json.Stringify.valueAlloc(alloc, .{ .revision = revision[0..], .servers = rows, .configuration_issues = issues }, .{});
}

const Lease = struct {
    runtime: *mcp_runtime.McpRuntime,

    fn deinit(self: Lease) void {
        self.runtime.releaseUse();
    }
};

fn acquire(host: *SessionHost) ?Lease {
    const active = host.state() orelse return null;
    host.runtime.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer host.runtime.subagent_authority_mutex.unlock(io_mod.getIo());
    const runtime = active.mcp orelse return null;
    if (!runtime.acquireUse()) return null;
    return .{ .runtime = runtime };
}

fn healthSnapshot(host: *SessionHost, alloc: Allocator) !mcp_health.Snapshot {
    const now: u64 = @intCast(@max(io_mod.milliTimestamp(), 0));
    const lease = acquire(host) orelse return .{ .captured_at_ms = now, .servers = try alloc.alloc(mcp_health.ServerSnapshot, 0) };
    defer lease.deinit();
    return lease.runtime.snapshotHealth(alloc, now);
}

fn servers(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, since: ?[]const u8, wait_ms: u64) ![]u8 {
    const deadline = io_mod.milliTimestamp() +| @as(i64, @intCast(@min(wait_ms, max_wait_ms)));
    while (true) {
        var snapshot = try healthSnapshot(host, alloc);
        defer snapshot.deinit(alloc);
        const json = try writeServers(alloc, locale, snapshot);
        const unchanged = if (since) |previous| revisionEquals(json, previous) else false;
        if (!unchanged or io_mod.milliTimestamp() >= deadline or host.query_cancel.load(.acquire)) return json;
        alloc.free(json);
        io_mod.sleep(wait_step_ms * std.time.ns_per_ms) catch return writeServers(alloc, locale, snapshot);
    }
}

fn revisionEquals(json: []const u8, revision: []const u8) bool {
    const prefix = "{\"revision\":\"";
    if (!std.mem.startsWith(u8, json, prefix) or json.len < prefix.len + revision.len + 1) return false;
    return std.mem.eql(u8, json[prefix.len..][0..revision.len], revision) and json[prefix.len + revision.len] == '"';
}

// ---------------------------------------------------------------------------
// Catalogs

/// Caller owns the returned JSON. `server` is required for resources/prompts.
pub fn catalog(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, params: Value) ![]u8 {
    const section = std.meta.stringToEnum(Section, try string(params, "section")) orelse return error.InvalidParams;
    if (section == .servers) return servers(host, alloc, locale, optionalString(params, "since"), optionalInteger(params, "wait_ms") orelse 0);
    const active = host.state() orelse return error.SessionNotFound;
    const lease = acquire(host) orelse return switch (section) {
        .tools => alloc.dupe(u8, "{\"tools\":[]}"),
        .resources => alloc.dupe(u8, "{\"resources\":[],\"templates\":[]}"),
        .prompts => alloc.dupe(u8, "{\"prompts\":[]}"),
        .servers => unreachable,
    };
    defer lease.deinit();
    switch (section) {
        .servers => unreachable,
        .tools => {
            const names = try lease.runtime.snapshotToolNames(alloc, active.permission_rules);
            defer {
                for (names) |name| alloc.free(name);
                alloc.free(names);
            }
            return std.json.Stringify.valueAlloc(alloc, .{ .tools = names }, .{});
        },
        .resources => {
            const server = try string(params, "server");
            var resources = lease.runtime.listResources(alloc, server, false, &host.query_cancel, .unrestricted) catch |err| switch (err) {
                error.McpResourcesUnsupported => return alloc.dupe(u8, "{\"resources\":[],\"templates\":[]}"),
                else => return err,
            };
            defer resources.deinit(alloc);
            var templates = try lease.runtime.listResources(alloc, server, true, &host.query_cancel, .unrestricted);
            defer templates.deinit(alloc);
            return std.json.Stringify.valueAlloc(alloc, .{ .resources = resources.items, .templates = templates.items }, .{});
        },
        .prompts => {
            const server = try string(params, "server");
            var prompts = lease.runtime.listPrompts(alloc, server, &host.query_cancel, .unrestricted) catch |err| switch (err) {
                error.McpPromptsUnsupported => return alloc.dupe(u8, "{\"prompts\":[]}"),
                else => return err,
            };
            defer prompts.deinit(alloc);
            return std.json.Stringify.valueAlloc(alloc, .{ .prompts = prompts.items }, .{});
        },
    }
}

// ---------------------------------------------------------------------------
// Previews and completion

const Argument = struct { name: []const u8, value: []const u8 };

fn arguments(a: Allocator, value: ?Value) ![]Argument {
    const list = array(value) orelse return &.{};
    const out = try a.alloc(Argument, list.len);
    for (list, out) |entry, *argument| argument.* = .{
        .name = optionalString(entry, "name") orelse return error.InvalidParams,
        .value = optionalString(entry, "value") orelse "",
    };
    return out;
}

/// `{display, insert}`: `insert` is the bounded original content inserted on
/// request; `display` adds the untrusted heading and is terminal-safe.
pub fn preview(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, params: Value) ![]u8 {
    const section = std.meta.stringToEnum(Section, try string(params, "section")) orelse return error.InvalidParams;
    const active = host.state() orelse return error.SessionNotFound;
    const identity = try string(params, "identity");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const lease = acquire(host) orelse return error.McpRuntimeUnavailable;
    defer lease.deinit();
    const raw: []const u8, const heading: []const u8 = switch (section) {
        .servers => return error.InvalidParams,
        .tools => blk: {
            var schema = (try lease.runtime.toolSchemaJsonByNameWithAccess(a, identity, active.permission_rules, host.runtime.context_limits, .unrestricted, &host.query_cancel, .{})) orelse return error.McpToolNotFound;
            const payload = switch (schema) {
                .selected => |value| value,
                .rejected => {
                    schema.deinit(a);
                    return error.McpAccessDenied;
                },
            };
            break :blk .{ payload.model_output, auth_messages.text(locale, .mcp_tool_heading) };
        },
        .resources => blk: {
            const server = try string(params, "server");
            const template_value = field(params, "template") orelse Value{ .bool = false };
            const template = template_value == .bool and template_value.bool;
            const uri = if (template) uri: {
                const supplied = try arguments(a, field(params, "arguments"));
                const expanded = try a.alloc(resource_template.Argument, supplied.len);
                for (supplied, expanded) |argument, *copy| copy.* = .{ .name = argument.name, .value = argument.value };
                break :uri try resource_template.expand(a, identity, expanded);
            } else identity;
            var result = try lease.runtime.readResource(a, server, uri, .{ .cancel_flag = &host.query_cancel, .access = .unrestricted });
            defer result.deinit(a);
            var out: std.Io.Writer.Allocating = .init(a);
            for (result.contents, 0..) |content, index| {
                if (index > 0) try out.writer.writeAll("\n\n");
                switch (content.data) {
                    .text => |value| try out.writer.writeAll(value),
                    // Inserted into the model prompt verbatim; keep it English.
                    .blob => try out.writer.writeAll("[binary MCP resource content omitted]"),
                }
            }
            break :blk .{ out.written(), auth_messages.text(locale, .mcp_resource_heading) };
        },
        .prompts => blk: {
            const server = try string(params, "server");
            const supplied = try arguments(a, field(params, "arguments"));
            var object: std.json.ObjectMap = .empty;
            for (supplied) |argument| {
                if (argument.value.len > 0) try object.put(a, argument.name, .{ .string = argument.value });
            }
            const json = try std.json.Stringify.valueAlloc(a, Value{ .object = object }, .{});
            var result = try lease.runtime.getPrompt(a, server, identity, json, .{ .cancel_flag = &host.query_cancel, .access = .unrestricted });
            defer result.deinit(a);
            var out: std.Io.Writer.Allocating = .init(a);
            for (result.messages, 0..) |message, index| {
                if (index > 0) try out.writer.writeAll("\n\n");
                try out.writer.print("{s}: {s}", .{ @tagName(message.role), message.content_json });
            }
            break :blk .{ out.written(), auth_messages.text(locale, .mcp_prompt_heading) };
        },
    };
    const insert = text_utils.utf8PrefixByBytes(raw, @min(raw.len, max_preview_bytes));
    var encoded = try text_utils.encodeTerminalSafeInline(a, insert, max_preview_bytes);
    defer encoded.deinit(a);
    const display = try std.mem.concat(a, u8, &.{ heading, encoded.bytes });
    return std.json.Stringify.valueAlloc(alloc, .{ .display = display, .insert = insert }, .{});
}

/// `{values:[string]}` for one prompt or resource-template argument.
pub fn complete(host: *SessionHost, alloc: Allocator, params: Value) ![]u8 {
    const section = std.meta.stringToEnum(Section, try string(params, "section")) orelse return error.InvalidParams;
    const server = try string(params, "server");
    const identity = try string(params, "identity");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const current = field(params, "argument") orelse return error.InvalidParams;
    const argument: completion_feature.Argument = .{
        .name = optionalString(current, "name") orelse return error.InvalidParams,
        .value = optionalString(current, "value") orelse "",
    };
    const supplied = try arguments(a, field(params, "context"));
    const context = try a.alloc(completion_feature.Argument, supplied.len);
    for (supplied, context) |item, *copy| copy.* = .{ .name = item.name, .value = item.value };
    const lease = acquire(host) orelse return error.McpRuntimeUnavailable;
    defer lease.deinit();
    var result = switch (section) {
        .prompts => try lease.runtime.completePromptArgument(a, server, identity, argument, context, &host.query_cancel, .unrestricted),
        .resources => try lease.runtime.completeResourceTemplateArgument(a, server, identity, argument, context, &host.query_cancel, .unrestricted),
        .servers, .tools => return error.InvalidParams,
    };
    defer result.deinit(a);
    return std.json.Stringify.valueAlloc(alloc, .{ .values = result.values }, .{});
}

// ---------------------------------------------------------------------------
// Actions

pub const Action = enum { reload, add, remove, authenticate, logout, trust_approve, trust_reject, trust_approve_all, trust_reset };

/// Exactly the actions main's `/mcp` menu confirmed before running. The host,
/// not the client, owns that confirmation: these open a broker interaction
/// and change nothing until `_reirin/mcp/confirm` answers it.
pub fn requiresConfirmation(requested: Action) bool {
    return switch (requested) {
        .remove, .logout, .trust_reject, .trust_approve_all, .trust_reset => true,
        .reload, .add, .authenticate, .trust_approve => false,
    };
}

const ConfirmText = struct { title: []const u8, prompt: []const u8, danger: bool };

/// Title catalog id and the menu's own confirmation prompt.
fn confirmText(requested: Action) ConfirmText {
    return switch (requested) {
        .remove => .{ .title = "mcp_server_title", .prompt = "remove_this_profile_mcp_server_press_enter_to_confirm", .danger = true },
        .logout => .{ .title = "mcp_server_title", .prompt = "log_out_of_this_mcp_server_press_enter_to_confirm", .danger = true },
        .trust_reject => .{ .title = "mcp_trust_title", .prompt = "reject_this_project_mcp_server_press_enter_to_confirm", .danger = true },
        .trust_approve_all => .{ .title = "mcp_trust_title", .prompt = "approve_all_pending_project_mcp_servers_press_enter_to_confirm", .danger = false },
        .trust_reset => .{ .title = "mcp_trust_title", .prompt = "reset_all_project_mcp_choices_press_enter_to_confirm", .danger = true },
        .reload, .add, .authenticate, .trust_approve => unreachable,
    };
}

/// The exact `/mcp` argument line a menu action stands for.
pub fn commandLine(alloc: Allocator, params: Value) ![]u8 {
    const requested = std.meta.stringToEnum(Action, try string(params, "action")) orelse return error.InvalidParams;
    const server = optionalString(params, "server");
    try checkToken(server);
    return switch (requested) {
        .reload => alloc.dupe(u8, "reload"),
        .trust_approve_all => alloc.dupe(u8, "trust approve-all"),
        .trust_reset => alloc.dupe(u8, "trust reset"),
        .remove => std.fmt.allocPrint(alloc, "remove {s}", .{server orelse return error.InvalidParams}),
        .logout => std.fmt.allocPrint(alloc, "logout {s}", .{server orelse return error.InvalidParams}),
        // The menu row is itself the confirmation; `--open` skips the
        // command's second browser prompt exactly as main's menu did.
        .authenticate => std.fmt.allocPrint(alloc, "auth {s} --open", .{server orelse return error.InvalidParams}),
        .trust_approve => std.fmt.allocPrint(alloc, "trust approve {s}", .{server orelse return error.InvalidParams}),
        .trust_reject => std.fmt.allocPrint(alloc, "trust reject {s}", .{server orelse return error.InvalidParams}),
        .add => blk: {
            const name = try string(params, "name");
            const target = try string(params, "target");
            try checkToken(name);
            try checkToken(target);
            const transport = try string(params, "transport");
            if (std.mem.eql(u8, transport, "http")) break :blk std.fmt.allocPrint(alloc, "add --transport http {s} {s}", .{ name, target });
            if (!std.mem.eql(u8, transport, "local")) return error.InvalidParams;
            const rest = std.mem.trim(u8, optionalString(params, "arguments") orelse "", " \t");
            if (std.mem.findAny(u8, rest, "\r\n") != null) return error.InvalidParams;
            break :blk if (rest.len == 0)
                std.fmt.allocPrint(alloc, "add {s} {s}", .{ name, target })
            else
                std.fmt.allocPrint(alloc, "add {s} {s} {s}", .{ name, target, rest });
        },
    };
}

/// Names and targets are single command tokens.
fn checkToken(value: ?[]const u8) !void {
    const text = value orelse return;
    if (text.len == 0 or std.mem.findAny(u8, text, " \t\r\n") != null) return error.InvalidParams;
}

/// A local `add`'s `env` object, borrowed from `params`. Only string values
/// are accepted here; names and values are checked by the shared add command,
/// whose failure is the action's feedback exactly as `/mcp add` reports it.
fn addEnvironment(alloc: Allocator, params: Value) ![]const command_provider.EnvEntry {
    const value = field(params, "env") orelse return &.{};
    if (value == .null) return &.{};
    const local = std.mem.eql(u8, optionalString(params, "action") orelse "", "add") and std.mem.eql(u8, optionalString(params, "transport") orelse "", "local");
    if (value != .object or !local) return error.InvalidParams;
    const env = try alloc.alloc(command_provider.EnvEntry, value.object.count());
    errdefer alloc.free(env);
    var entries = value.object.iterator();
    for (env) |*slot| {
        const entry = entries.next().?;
        if (entry.value_ptr.* != .string) return error.InvalidParams;
        slot.* = .{ .key = entry.key_ptr.*, .value = entry.value_ptr.string };
    }
    return env;
}

fn actionIntentId(params: Value) !?[]const u8 {
    const value = field(params, "intent_id") orelse return null;
    if (value == .null) return null;
    if (value != .string or value.string.len == 0 or value.string.len > 64) return error.InvalidParams;
    for (value.string) |byte| if (!std.ascii.isHex(byte)) return error.InvalidParams;
    return value.string;
}

/// A direct single-server approval names one server that is pending trust
/// now; bulk approval always goes through confirmation.
fn checkPendingTrust(host: *SessionHost, alloc: Allocator, server: []const u8) !void {
    var snapshot = try healthSnapshot(host, alloc);
    defer snapshot.deinit(alloc);
    for (snapshot.servers) |entry| {
        if (!std.mem.eql(u8, entry.identity(), server)) continue;
        if (entry.source == .workspace and entry.workspace_admission == .pending) return;
    }
    return error.McpServerNotPendingTrust;
}

/// Runs a menu action through the canonical `/mcp` command path on the
/// dispatch thread, like `_reirin/command/execute`. Confirmed actions reply
/// `{kind:"interaction", interaction_id}` and change nothing. Otherwise the
/// reply is the action result, or null when a scheduled configuration
/// reload will answer `ticket`.
pub fn action(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, params: Value, ticket: extension_state.MenuTicket) !?[]u8 {
    var owned_ticket: ?extension_state.MenuTicket = ticket;
    defer if (owned_ticket) |*value| value.deinit(host.alloc);
    const requested = std.meta.stringToEnum(Action, try string(params, "action")) orelse return error.InvalidParams;
    const intent_id = try actionIntentId(params);
    const args = try commandLine(alloc, params);
    defer alloc.free(args);
    const add_env = try addEnvironment(alloc, params);
    defer alloc.free(add_env);
    if (requiresConfirmation(requested)) {
        const text = confirmText(requested);
        const detail: localized.LocalizedText = if (optionalString(params, "server")) |server| .{ .literal = server } else localized.text(.ui_picker_menus, text.prompt);
        const id = try command_extensions.openMenuConfirmation(host, alloc, locale, args, localized.text(.app_auth, text.title), detail, text.danger, intent_id);
        defer alloc.free(id);
        return try std.json.Stringify.valueAlloc(alloc, .{ .kind = "interaction", .interaction_id = id }, .{});
    }
    if (requested == .trust_approve) try checkPendingTrust(host, alloc, optionalString(params, "server").?);
    var capture: extension_state.Capture = .{ .alloc = alloc, .locale = locale };
    defer capture.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const outcome = try command_extensions.executeMenu(host, arena.allocator(), locale, args, add_env, &capture, &owned_ticket);
    return finishAction(host, alloc, locale, outcome, &capture, owned_ticket == null);
}

/// Answers the confirmation a menu action opened; `confirmed:false` cancels.
pub fn confirm(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, connection_id: u64, params: Value, ticket: extension_state.MenuTicket) !?[]u8 {
    var owned_ticket: ?extension_state.MenuTicket = ticket;
    defer if (owned_ticket) |*value| value.deinit(host.alloc);
    const id = try string(params, "interaction_id");
    const accepted = (field(params, "confirmed") orelse return error.InvalidParams);
    if (accepted != .bool) return error.InvalidParams;
    var capture: extension_state.Capture = .{ .alloc = alloc, .locale = locale };
    defer capture.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const outcome = try command_extensions.answerMenuConfirmation(host, arena.allocator(), locale, connection_id, id, accepted.bool, &capture, &owned_ticket);
    return finishAction(host, alloc, locale, outcome, &capture, owned_ticket == null);
}

fn finishAction(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, outcome: commands.Outcome, capture: *extension_state.Capture, reloading: bool) !?[]u8 {
    const text: ?[]const u8 = switch (outcome) {
        .text => |text| text,
        .notice => |notice| notice.text,
        .interaction, .none, .open, .snapshot => null,
    };
    if (text) |value| {
        if (capture.text.items.len > 0) try capture.text.append(capture.alloc, '\n');
        try capture.text.appendSlice(capture.alloc, value);
    }
    if (reloading) return null;
    return try actionReply(host, alloc, locale, if (capture.text.items.len == 0) null else capture.text.items, false);
}

/// Writes one response frame to an attached connection; a closed connection
/// drops it, as for any other reply.
pub fn reply(host: *SessionHost, connection_id: u64, request_id: jsonrpc.RequestId, result: []const u8) void {
    const Sink = struct {
        host: *SessionHost,
        connection_id: u64,

        fn send(raw: ?*anyopaque, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.host.mutex.lockUncancelable(io_mod.getIo());
            defer self.host.mutex.unlock(io_mod.getIo());
            const connection = self.host.connections.get(self.connection_id) orelse return;
            try connection.send_fn(connection.ctx, std.mem.trimEnd(u8, bytes, "\r\n"));
        }
    };
    var sink: Sink = .{ .host = host, .connection_id = connection_id };
    var writer = jsonrpc.Writer.initCallback(&sink, Sink.send);
    writer.writeResponse(host.alloc, request_id, result) catch {};
}

pub const Query = enum { catalog, preview, complete, skills };

pub fn queryFor(method: []const u8) ?Query {
    inline for (.{ .{ "_reirin/mcp/catalog", Query.catalog }, .{ "_reirin/mcp/preview", Query.preview }, .{ "_reirin/mcp/complete", Query.complete }, .{ "_reirin/skills/list", Query.skills } }) |entry| {
        if (std.mem.eql(u8, method, entry[0])) return entry[1];
    }
    return null;
}

/// Read-only menu queries. They run off the dispatch thread because MCP
/// catalogs and previews perform server I/O.
pub fn query(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, kind: Query, params: Value) ![]u8 {
    return switch (kind) {
        .catalog => catalog(host, alloc, locale, params),
        .preview => preview(host, alloc, locale, params),
        .complete => complete(host, alloc, params),
        .skills => skills(host, alloc),
    };
}

/// `{feedback, failed, revision, servers, configuration_issues}`: the
/// server list after the action, so the menu repaints from one reply.
pub fn actionReply(host: *SessionHost, alloc: Allocator, locale: i18n.Locale, feedback: ?[]const u8, failed: bool) ![]u8 {
    const listed = try servers(host, alloc, locale, null, 0);
    defer alloc.free(listed);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"feedback\":");
    try std.json.Stringify.value(feedback, .{}, &out.writer);
    try out.writer.print(",\"failed\":{},", .{failed});
    // Splice the server object's members after the action fields.
    try out.writer.writeAll(listed[1..]);
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Skills

/// `{skills:[{name, description, path, source}]}` from the session catalog,
/// rediscovered first so `/skills` sees files added since the last listing.
pub fn skills(host: *SessionHost, alloc: Allocator) ![]u8 {
    try command_extensions.refreshSkillsCatalog(host);
    var lease = host.runtime.skills.acquireCatalog();
    defer lease.deinit();
    const Entry = struct { name: []const u8, description: []const u8, path: []const u8, source: []const u8 };
    const entries = try alloc.alloc(Entry, lease.items.len);
    defer alloc.free(entries);
    for (lease.items, entries) |skill, *entry| entry.* = .{
        .name = skill.name,
        .description = skill.description,
        .path = skill.path,
        .source = @tagName(skill.source),
    };
    return std.json.Stringify.valueAlloc(alloc, .{ .skills = entries }, .{});
}

// ---------------------------------------------------------------------------
// JSON helpers

fn field(value: Value, key: []const u8) ?Value {
    return if (value == .object) value.object.get(key) else null;
}

fn optionalString(value: Value, key: []const u8) ?[]const u8 {
    const entry = field(value, key) orelse return null;
    return if (entry == .string) entry.string else null;
}

fn string(value: Value, key: []const u8) ![]const u8 {
    return optionalString(value, key) orelse error.InvalidParams;
}

fn optionalInteger(value: Value, key: []const u8) ?u64 {
    const entry = field(value, key) orelse return null;
    return if (entry == .integer and entry.integer >= 0) @intCast(entry.integer) else null;
}

fn array(value: ?Value) ?[]const Value {
    const entry = value orelse return null;
    return if (entry == .array) entry.array.items else null;
}

// ---------------------------------------------------------------------------
// Tests

fn parseParams(alloc: Allocator, json: []const u8) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, alloc, json, .{});
}

test "mcp menu actions map to the canonical slash command arguments" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { params: []const u8, line: []const u8 }{
        .{ .params = "{\"action\":\"reload\"}", .line = "reload" },
        .{ .params = "{\"action\":\"trust_approve_all\"}", .line = "trust approve-all" },
        .{ .params = "{\"action\":\"trust_reset\"}", .line = "trust reset" },
        .{ .params = "{\"action\":\"trust_approve\",\"server\":\"fixture\"}", .line = "trust approve fixture" },
        .{ .params = "{\"action\":\"trust_reject\",\"server\":\"fixture\"}", .line = "trust reject fixture" },
        .{ .params = "{\"action\":\"remove\",\"server\":\"fixture\"}", .line = "remove fixture" },
        .{ .params = "{\"action\":\"logout\",\"server\":\"fixture\"}", .line = "logout fixture" },
        .{ .params = "{\"action\":\"authenticate\",\"server\":\"fixture\"}", .line = "auth fixture --open" },
        .{ .params = "{\"action\":\"add\",\"transport\":\"http\",\"name\":\"remote\",\"target\":\"http://127.0.0.1/mcp\"}", .line = "add --transport http remote http://127.0.0.1/mcp" },
        .{ .params = "{\"action\":\"add\",\"transport\":\"local\",\"name\":\"local\",\"target\":\"/bin/node\",\"arguments\":\" server.js --flag \"}", .line = "add local /bin/node server.js --flag" },
        .{ .params = "{\"action\":\"add\",\"transport\":\"local\",\"name\":\"bare\",\"target\":\"/bin/node\"}", .line = "add bare /bin/node" },
    };
    for (cases) |case| {
        var parsed = try parseParams(alloc, case.params);
        defer parsed.deinit();
        const line = try commandLine(alloc, parsed.value);
        defer alloc.free(line);
        try std.testing.expectEqualStrings(case.line, line);
    }
    const rejected = [_][]const u8{
        "{\"action\":\"remove\"}",
        "{\"action\":\"remove\",\"server\":\"two words\"}",
        "{\"action\":\"add\",\"transport\":\"http\",\"name\":\"x\",\"target\":\"a b\"}",
        "{\"action\":\"add\",\"transport\":\"ftp\",\"name\":\"x\",\"target\":\"y\"}",
        "{\"action\":\"add\",\"transport\":\"local\",\"name\":\"x\",\"target\":\"y\",\"arguments\":\"a\\nb\"}",
        "{\"action\":\"refresh\"}",
    };
    for (rejected) |params| {
        var parsed = try parseParams(alloc, params);
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidParams, commandLine(alloc, parsed.value));
    }
}

test "mcp add action environment is a local add's string map" {
    const alloc = std.testing.allocator;
    var parsed = try parseParams(alloc, "{\"action\":\"add\",\"transport\":\"local\",\"name\":\"fs\",\"target\":\"node\",\"env\":{\"API_TOKEN\":\"a b\",\"DEBUG\":\"\"}}");
    defer parsed.deinit();
    const env = try addEnvironment(alloc, parsed.value);
    defer alloc.free(env);
    try std.testing.expectEqual(@as(usize, 2), env.len);
    try std.testing.expectEqualStrings("API_TOKEN", env[0].key);
    try std.testing.expectEqualStrings("a b", env[0].value);
    // The command line stays the same canonical `/mcp add`; the environment rides beside it.
    const line = try commandLine(alloc, parsed.value);
    defer alloc.free(line);
    try std.testing.expectEqualStrings("add fs node", line);
    for ([_][]const u8{
        "{\"action\":\"add\",\"transport\":\"local\",\"name\":\"fs\",\"target\":\"node\",\"env\":{\"TOKEN\":1}}",
        "{\"action\":\"add\",\"transport\":\"local\",\"name\":\"fs\",\"target\":\"node\",\"env\":[\"TOKEN\"]}",
        "{\"action\":\"add\",\"transport\":\"http\",\"name\":\"fs\",\"target\":\"https://x.test/mcp\",\"env\":{\"TOKEN\":\"x\"}}",
        "{\"action\":\"reload\",\"env\":{}}",
    }) |params| {
        var rejected = try parseParams(alloc, params);
        defer rejected.deinit();
        try std.testing.expectError(error.InvalidParams, addEnvironment(alloc, rejected.value));
    }
}

test "mcp server catalog encodes health rows with a content revision" {
    const alloc = std.testing.allocator;
    const names = [_][]u8{ try alloc.dupe(u8, "pending"), try alloc.dupe(u8, "bad config") };
    defer for (names) |name| alloc.free(name);
    var servers_list = [_]mcp_health.ServerSnapshot{.{
        .configured_name = names[0],
        .negotiated_name = null,
        .negotiated_version = null,
        .source = .profile,
        .scope = .profile,
        .required = false,
        .transport = .http,
        .protocol_version = null,
        .connection = .connecting,
        .authentication = .none,
        .counts = .{ .tools = 3 },
        .cache_freshness = .unavailable,
        .subscription = .unavailable,
        .runtime_generation = 1,
        .catalog_generation = 1,
        .retry_attempt = 0,
        .retry_in_ms = null,
        .last_successful_discovery_ms = null,
        .failure = null,
    }};
    var issues = [_]mcp_health.ConfigurationIssue{.{ .message = names[1] }};
    const snapshot: mcp_health.Snapshot = .{ .captured_at_ms = 1, .servers = &servers_list, .configuration_issues = &issues };
    const first = try writeServers(alloc, .en, snapshot);
    defer alloc.free(first);
    var parsed = try parseParams(alloc, first);
    defer parsed.deinit();
    const server = parsed.value.object.get("servers").?.array.items[0];
    try std.testing.expectEqualStrings("pending", server.object.get("name").?.string);
    try std.testing.expectEqualStrings("connecting", server.object.get("connection").?.string);
    try std.testing.expectEqualStrings("http", server.object.get("transport").?.string);
    try std.testing.expectEqual(@as(i64, 3), server.object.get("counts").?.object.get("tools").?.integer);
    try std.testing.expectEqualStrings("bad config", parsed.value.object.get("configuration_issues").?.array.items[0].string);
    const revision = parsed.value.object.get("revision").?.string;
    try std.testing.expect(revisionEquals(first, revision));
    servers_list[0].connection = .ready;
    const second = try writeServers(alloc, .en, snapshot);
    defer alloc.free(second);
    try std.testing.expect(!revisionEquals(second, revision));
}
