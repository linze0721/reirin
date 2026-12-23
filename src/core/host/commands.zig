const std = @import("std");
const builtins = @import("../../builtins/commands.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const i18n = @import("../i18n/i18n.zig");
const messages = @import("../i18n/messages/app_commands.zig");

pub const Surface = enum { model_picker, session_picker, settings, crew, whiteboard, tree, help, provider_add, mcp, skills, retro, usage };
/// `focus` names the row a list surface selects on open (`/skills show <name>`).
pub const Open = struct { surface: Surface, focus: ?[]const u8 = null };
pub const Kind = enum { text, snapshot, open, interaction, none };
pub const Snapshot = struct {
    snapshot_type: []const u8,
    json: []const u8,
    /// Optional canonical human presentation; absent for JSON-only snapshots.
    text: ?[]const u8 = null,
    /// A second notice in the same domain, shown after `text`.
    follow_up_text: ?[]const u8 = null,
};
/// Text with main's notice severity, for warnings and failures; plain `text`
/// outcomes stay neutral. It encodes as a `text` outcome with a `level`.
pub const Notice = struct {
    text: []const u8,
    level: enum { warning, @"error" },
};

/// Outcome strings borrow the command backend's request arena. Encoding consumes
/// them synchronously; a backend must never return a stack-backed slice.
pub const Outcome = union(enum) {
    text: []const u8,
    notice: Notice,
    snapshot: Snapshot,
    open: Open,
    interaction: []const u8,
    none,
};

pub const Backend = struct {
    ctx: *anyopaque,
    run_fn: *const fn (*anyopaque, std.mem.Allocator, i18n.Locale, command_specs.SlashKind, []const u8) anyerror!Outcome,
};

pub const Invocation = struct { kind: command_specs.SlashKind, args: []const u8 };

/// The same registry resolves aliases in the TUI, host, and completion service.
pub fn parse(registry: command_specs.SlashRegistry, line: []const u8) !Invocation {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    const end = std.mem.findAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
    const token = trimmed[0..end];
    const matched = registry.matchExact(token) orelse return error.UnknownCommand;
    const spec = matched.command;
    const args = std.mem.trim(u8, trimmed[end..], " \t\r\n");
    if (args.len != 0 and !spec.has_args) return error.InvalidParams;
    return .{ .kind = spec.kind orelse return error.UnknownCommand, .args = args };
}

/// Nominal no-argument outcomes; session lifecycle commands return snapshots.
pub fn defaultKind(kind: command_specs.SlashKind) Kind {
    return switch (kind) {
        .help, .resume_session, .fork_session, .session_tree, .provider, .crew, .whiteboard, .model, .mcp, .skills, .settings => .open,
        .new_session, .usage, .status, .permissions, .allowlist, .computer, .workspace, .trace => .snapshot,
        .quit, .copy, .compact => .none,
        .rename_session, .update, .image, .undo, .fast, .notifications, .version => .text,
    };
}

fn localOutcome(invocation: Invocation) ?Outcome {
    if (invocation.kind == .copy or invocation.kind == .quit) return .none;
    if (invocation.args.len != 0) return null;
    return switch (invocation.kind) {
        .help => .{ .open = .{ .surface = .help } },
        .resume_session => .{ .open = .{ .surface = .session_picker } },
        .fork_session, .session_tree => .{ .open = .{ .surface = .tree } },
        .provider => .{ .open = .{ .surface = .provider_add } },
        .crew => .{ .open = .{ .surface = .crew } },
        .whiteboard => .{ .open = .{ .surface = .whiteboard } },
        .model => .{ .open = .{ .surface = .model_picker } },
        .mcp => .{ .open = .{ .surface = .mcp } },
        .skills => .{ .open = .{ .surface = .skills } },
        .settings => .{ .open = .{ .surface = .settings } },
        else => null,
    };
}

/// Caller owns the returned single-line JSON CommandOutcome, without a newline.
pub fn execute(alloc: std.mem.Allocator, locale: i18n.Locale, line: []const u8, backend: Backend) ![]u8 {
    return executeWithRegistry(alloc, locale, builtins.slash_registry, line, backend);
}

pub fn executeWithRegistry(alloc: std.mem.Allocator, locale: i18n.Locale, registry: command_specs.SlashRegistry, line: []const u8, backend: Backend) ![]u8 {
    const invocation = parse(registry, line) catch |err| switch (err) {
        error.UnknownCommand => return encode(alloc, .{ .notice = .{ .text = messages.text(locale, .unknown_command), .level = .@"error" } }),
        else => return err,
    };
    var outcome = localOutcome(invocation) orelse try backend.run_fn(backend.ctx, alloc, locale, invocation.kind, invocation.args);
    // `--json` asks for the canonical JSON, as the CLI prints it; the human
    // text is shown otherwise.
    if (outcome == .snapshot and outcome.snapshot.text != null and requestsJson(invocation.args)) {
        outcome.snapshot.text = outcome.snapshot.json;
        outcome.snapshot.follow_up_text = null;
    }
    return encode(alloc, outcome);
}

fn requestsJson(args: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, args, " \t\r\n");
    while (words.next()) |word| if (std.mem.eql(u8, word, "--json")) return true;
    return false;
}

/// Serialize exactly one union member. Snapshot bytes must be a real JSON value,
/// normally generated by a writer from output_contracts.zig.
pub fn encode(alloc: std.mem.Allocator, outcome: Outcome) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    // The allocating writer fails only when its allocator does.
    writeOutcome(alloc, &out.writer, outcome) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |other| return other,
    };
    return out.toOwnedSlice();
}

fn writeOutcome(alloc: std.mem.Allocator, writer: *std.Io.Writer, outcome: Outcome) !void {
    switch (outcome) {
        .text => |text| try std.json.Stringify.value(.{ .kind = "text", .text = text }, .{}, writer),
        .notice => |notice| try std.json.Stringify.value(.{ .kind = "text", .text = notice.text, .level = @tagName(notice.level) }, .{}, writer),
        .open => |open| try std.json.Stringify.value(.{ .kind = "open", .open = @tagName(open.surface), .focus = open.focus }, .{ .emit_null_optional_fields = false }, writer),
        .interaction => |id| {
            if (id.len == 0) return error.InvalidInteraction;
            try std.json.Stringify.value(.{ .kind = "interaction", .interaction_id = id }, .{}, writer);
        },
        .none => try writer.writeAll("{\"kind\":\"none\"}"),
        .snapshot => |snapshot| {
            if (std.mem.findAny(u8, snapshot.json, "\r\n") != null) return error.InvalidSnapshotLine;
            if (!try std.json.validate(alloc, snapshot.json)) return error.InvalidSnapshot;
            try writer.writeAll("{\"kind\":\"snapshot\",\"snapshot_type\":");
            try std.json.Stringify.value(snapshot.snapshot_type, .{}, writer);
            try writer.writeAll(",\"snapshot\":");
            try writer.writeAll(snapshot.json);
            if (snapshot.text) |text| {
                try writer.writeAll(",\"text\":");
                try std.json.Stringify.value(text, .{}, writer);
            }
            if (snapshot.follow_up_text) |text| {
                try writer.writeAll(",\"follow_up_text\":");
                try std.json.Stringify.value(text, .{}, writer);
            }
            try writer.writeByte('}');
        },
    }
}

/// Caller owns the JSON list. Metadata is localized per connection rather than
/// changing process-global language or storing translated command identifiers.
pub fn list(alloc: std.mem.Allocator, locale: i18n.Locale, registry: command_specs.SlashRegistry) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"commands\":[");
    for (registry.commands, 0..) |spec, index| {
        if (index != 0) try out.writer.writeByte(',');
        const help = spec.help_entry_text(locale) orelse spec.command;
        const argument_start = std.mem.findScalar(u8, help, ' ');
        const args = if (spec.has_args and argument_start != null) help[argument_start.? + 1 ..] else "";
        try std.json.Stringify.value(.{
            .name = spec.command,
            .aliases = spec.aliases,
            .args = args,
            .description = spec.description_text(locale) orelse "",
            .category = if (spec.presentation_category) |category| @tagName(category) else "general",
        }, .{}, &out.writer);
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

/// Render canonical JSON and the existing interactive body when available.
/// Both returned buffers belong to alloc and may be held in a request arena.
/// JSON-only snapshots must construct Outcome.snapshot without this helper.
pub fn snapshotOutcome(alloc: std.mem.Allocator, snapshot_type: []const u8, snapshot: anytype) !Outcome {
    const json = try snapshot.renderJson(alloc);
    errdefer alloc.free(json);
    const text = if (@hasDecl(@TypeOf(snapshot), "renderInteractiveBody"))
        try snapshot.renderInteractiveBody(alloc)
    else
        try snapshot.renderText(alloc);
    return .{ .snapshot = .{ .snapshot_type = snapshot_type, .json = json, .text = text } };
}

test "host commands every registered command has exactly one outcome" {
    const TestBackend = struct {
        fn run(_: *anyopaque, _: std.mem.Allocator, _: i18n.Locale, kind: command_specs.SlashKind, _: []const u8) !Outcome {
            return switch (defaultKind(kind)) {
                .text => .{ .text = "command result" },
                .snapshot => .{ .snapshot = .{ .snapshot_type = "status", .json = "{\"state\":\"idle\"}" } },
                .open => .{ .open = .{ .surface = .tree } },
                .interaction => .{ .interaction = "interaction-1" },
                .none => .none,
            };
        }
    };
    var context: u8 = 0;
    for (builtins.slash_registry.commands) |spec| {
        const json = try execute(std.testing.allocator, .en, spec.command, .{ .ctx = &context, .run_fn = TestBackend.run });
        defer std.testing.allocator.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
        defer parsed.deinit();
        const expected_kind = defaultKind(spec.kind.?);
        try std.testing.expectEqualStrings(@tagName(expected_kind), parsed.value.object.get("kind").?.string);
        for (spec.aliases) |alias| try std.testing.expectEqual(spec.kind.?, (try parse(builtins.slash_registry, alias)).kind);
    }
}

test "host commands list localizes descriptions without altering identifiers" {
    const english = try list(std.testing.allocator, .en, builtins.slash_registry);
    defer std.testing.allocator.free(english);
    const japanese = try list(std.testing.allocator, .ja, builtins.slash_registry);
    defer std.testing.allocator.free(japanese);
    try std.testing.expect(!std.mem.eql(u8, english, japanese));
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, japanese, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(builtins.slash_registry.commands.len, parsed.value.object.get("commands").?.array.items.len);
    try std.testing.expectError(error.InvalidParams, parse(builtins.slash_registry, "/quit extra"));
    try std.testing.expectError(error.UnknownCommand, parse(builtins.slash_registry, "/missing"));
    for ([_][]const u8{ "/clear", "/reset", "/stats", "/alias", "/images", "/paste" }) |removed| {
        try std.testing.expectError(error.UnknownCommand, parse(builtins.slash_registry, removed));
    }
    const alias = try parse(builtins.slash_registry, " /img path with spaces.png ");
    try std.testing.expectEqual(.image, alias.kind);
    try std.testing.expectEqualStrings("path with spaces.png", alias.args);
}

test "host command outcomes preserve one-line framing and structured snapshots" {
    const alloc = std.testing.allocator;
    const text_json = try encode(alloc, .{ .text = "first\nsecond\r\"quoted\"" });
    defer alloc.free(text_json);
    try std.testing.expect(std.mem.findScalar(u8, text_json, '\n') == null);
    var text = try std.json.parseFromSlice(std.json.Value, alloc, text_json, .{});
    defer text.deinit();
    try std.testing.expectEqualStrings("first\nsecond\r\"quoted\"", text.value.object.get("text").?.string);
    try std.testing.expectEqual(@as(usize, 2), text.value.object.count());

    const snapshot_json = try encode(alloc, .{ .snapshot = .{ .snapshot_type = "example", .json = "{\"value\":7}" } });
    defer alloc.free(snapshot_json);
    try std.testing.expect(std.mem.findScalar(u8, snapshot_json, '\n') == null);
    var snapshot = try std.json.parseFromSlice(std.json.Value, alloc, snapshot_json, .{});
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(i64, 7), snapshot.value.object.get("snapshot").?.object.get("value").?.integer);
    try std.testing.expectEqual(@as(usize, 3), snapshot.value.object.count());
    try std.testing.expectError(error.InvalidInteraction, encode(alloc, .{ .interaction = "" }));
    try std.testing.expectError(error.InvalidSnapshot, encode(alloc, .{ .snapshot = .{ .snapshot_type = "example", .json = "!" } }));
    try std.testing.expectError(error.InvalidSnapshotLine, encode(alloc, .{ .snapshot = .{ .snapshot_type = "example", .json = "{\n\"value\":7\n}" } }));
}

test "host command --json snapshot outcomes present canonical JSON as text" {
    const JsonBackend = struct {
        fn run(_: *anyopaque, _: std.mem.Allocator, _: i18n.Locale, kind: command_specs.SlashKind, _: []const u8) !Outcome {
            return .{ .snapshot = .{ .snapshot_type = @tagName(kind), .json = "{\"kind\":\"probe\"}", .text = "human summary" } };
        }
    };
    const alloc = std.testing.allocator;
    var context: u8 = 0;
    const backend: Backend = .{ .ctx = &context, .run_fn = JsonBackend.run };
    for ([_]struct { line: []const u8, text: []const u8 }{
        .{ .line = "/crew --json", .text = "{\"kind\":\"probe\"}" },
        .{ .line = "/workspace list --json", .text = "{\"kind\":\"probe\"}" },
        .{ .line = "/workspace list", .text = "human summary" },
        .{ .line = "/status", .text = "human summary" },
    }) |case| {
        const encoded = try execute(alloc, .en, case.line, backend);
        defer alloc.free(encoded);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(case.text, parsed.value.object.get("text").?.string);
        try std.testing.expectEqualStrings("probe", parsed.value.object.get("snapshot").?.object.get("kind").?.string);
    }
}

fn expectCanonicalSnapshot(snapshot_type: []const u8, snapshot: anytype) !void {
    const alloc = std.testing.allocator;
    const expected_json = try snapshot.renderJson(alloc);
    defer alloc.free(expected_json);
    const expected_text = if (@hasDecl(@TypeOf(snapshot), "renderInteractiveBody"))
        try snapshot.renderInteractiveBody(alloc)
    else
        try snapshot.renderText(alloc);
    defer alloc.free(expected_text);

    const outcome = try snapshotOutcome(alloc, snapshot_type, snapshot);
    try std.testing.expect(outcome == .snapshot);
    const actual = outcome.snapshot;
    defer alloc.free(actual.json);
    defer alloc.free(actual.text.?);
    try std.testing.expectEqualStrings(snapshot_type, actual.snapshot_type);
    try std.testing.expectEqualStrings(expected_json, actual.json);
    try std.testing.expectEqualStrings(expected_text, actual.text.?);
    if (@hasDecl(@TypeOf(snapshot), "renderInteractiveBody")) {
        const cli_text = try snapshot.renderText(alloc);
        defer alloc.free(cli_text);
        try std.testing.expect(!std.mem.eql(u8, cli_text, actual.text.?));
    }
    if (std.mem.eql(u8, snapshot_type, "usage")) {
        for ([_][]const u8{ "[usage]", "[用量]", "[使用量]" }) |prefix| {
            try std.testing.expect(std.mem.find(u8, actual.text.?, prefix) == null);
        }
    }
    try std.testing.expect(std.mem.findScalar(u8, actual.text.?, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, actual.text.?, '\n') != null);

    const encoded = try encode(alloc, outcome);
    defer alloc.free(encoded);
    try std.testing.expect(std.mem.findAny(u8, encoded, "\r\n") == null);
    try std.testing.expect(std.mem.findScalar(u8, encoded, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, encoded, "\\n") != null);
    const snapshot_start = std.mem.find(u8, encoded, ",\"snapshot\":").? + ",\"snapshot\":".len;
    try std.testing.expectEqualStrings(expected_json, encoded[snapshot_start..][0..expected_json.len]);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(expected_text, parsed.value.object.get("text").?.string);
    try std.testing.expectEqual(@as(usize, 4), parsed.value.object.count());
}

test "host status snapshot outcome uses canonical JSON and interactive body for every locale" {
    const output = @import("../output/output_contracts.zig");
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        try expectCanonicalSnapshot("status", output.StatusSnapshot{
            .locale = locale,
            .model = "example-model",
            .provider_endpoint = "https://provider.example/v1",
            .version = "0123456789ab",
            .permission_mode = .ask,
            .workspace_root = "/tmp/project",
            .history_turns = 3,
            .session_permission_grants = 1,
            .agent_step_limit = 12,
        });
    }
}

test "host usage snapshot outcome keeps unprefixed CLI text for every locale" {
    const output = @import("../output/output_contracts.zig");
    const usage_report = @import("../session/usage_report.zig");
    const report: usage_report.Snapshot = .{
        .scope = .hours_24,
        .snapshot_time_ms = 1000,
        .window_start_ms = 0,
        .coverage_started_at_ms = 0,
        .coverage = .partial,
        .completeness = .complete,
        .totals = .{
            .total_tokens = 150,
            .input_tokens = 100,
            .output_tokens = 50,
            .cache_read_tokens = 20,
            .cache_write_tokens = 10,
            .reasoning_tokens = 5,
            .request_count = 2,
            .total_cost = 0.25,
            .cost_estimated = true,
        },
        .models = &.{},
    };
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        try expectCanonicalSnapshot("usage", output.UsageSnapshot{ .locale = locale, .report = &report });
    }
}

test "host permissions snapshot outcome uses canonical JSON and interactive body for every locale" {
    const output = @import("../output/output_contracts.zig");
    const types = @import("../shared/types.zig");
    const grants = [_]types.PermissionGrant{.{ .tool_name = @constCast("read_file"), .target_path = @constCast("/tmp/project/source.zig") }};
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        try expectCanonicalSnapshot("permissions", output.PermissionsSnapshot{
            .locale = locale,
            .workspace_root = "/tmp/project",
            .mode = .auto,
            .grants = &grants,
        });
    }
}

test "host workspace snapshot outcome uses canonical JSON and interactive body for every locale" {
    const output = @import("../output/output_contracts.zig");
    const workspace_access = @import("../workspace/workspace_access.zig");
    const entries = [_]workspace_access.Entry{.{
        .path = @constCast("/tmp/shared\x1b[31m\n"),
        .saved = true,
        .command_line = false,
        .available = true,
        .active = true,
    }};
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        try expectCanonicalSnapshot("workspace", output.WorkspaceSnapshot{
            .locale = locale,
            .primary_directory = "/tmp/project",
            .saved_suppressed = false,
            .additional_directories = &entries,
            .mutation = .{ .action = "add", .path = "/tmp/shared", .saved_changed = true, .runtime_changed = true },
        });
    }
}

test "host computer snapshot outcome uses canonical JSON and text for every locale" {
    const output = @import("../output/output_contracts.zig");
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        try expectCanonicalSnapshot("computer_status", output.ComputerStatusSnapshot{
            .locale = locale,
            .snapshot = .{
                .computer_use = true,
                .machines = &.{.{
                    .name = "local",
                    .machine_id = "local",
                    .public_key_b64 = "",
                    .platform = "linux",
                    .paired_at = 0,
                    .online = true,
                }},
            },
        });
    }
}

test "host crew snapshot outcome uses canonical JSON and text for every locale" {
    const output = @import("../output/output_contracts.zig");
    const crew_model = @import("../crew/model.zig");
    const standing: crew_model.Standing = .{ .xp = 62, .streak = 3, .counters = .{ .tests_fixed = 1, .files_committed = 2, .turns_completed = 4 } };
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        try expectCanonicalSnapshot("crew", output.CrewSnapshot{ .locale = locale, .workspace_root = "/tmp/project", .standing = &standing });
    }
}

test "host model list snapshot outcome uses canonical JSON and text for every locale" {
    const output = @import("../output/output_contracts.zig");
    const ids = [_][]const u8{ "example-model", "second-model" };
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        try expectCanonicalSnapshot("models", output.ModelListSnapshot{ .locale = locale, .ids = &ids, .limit = 1 });
    }
}

test "host snapshot encoder escapes optional text without changing canonical JSON" {
    const alloc = std.testing.allocator;
    const snapshot_json = "{\"value\":7,\"label\":\"quoted\\\"value\"}";
    const text = "first\nsecond\r\t\"quoted\"\\path";
    const encoded = try encode(alloc, .{ .snapshot = .{ .snapshot_type = "example", .json = snapshot_json, .text = text } });
    defer alloc.free(encoded);
    try std.testing.expectEqualStrings("{\"kind\":\"snapshot\",\"snapshot_type\":\"example\",\"snapshot\":{\"value\":7,\"label\":\"quoted\\\"value\"},\"text\":\"first\\nsecond\\r\\t\\\"quoted\\\"\\\\path\"}", encoded);
    try std.testing.expect(std.mem.findAny(u8, encoded, "\r\n") == null);
    try std.testing.expect(std.mem.findScalar(u8, encoded, 0x1b) == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(text, parsed.value.object.get("text").?.string);
}

test "host settings and tree snapshots retain absent text encoding" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "settings", "session_tree" }) |snapshot_type| {
        const outcome: Outcome = .{ .snapshot = .{ .snapshot_type = snapshot_type, .json = "{}" } };
        try std.testing.expect(outcome.snapshot.text == null);
        const encoded = try encode(alloc, outcome);
        defer alloc.free(encoded);
        const expected = try std.fmt.allocPrint(alloc, "{{\"kind\":\"snapshot\",\"snapshot_type\":\"{s}\",\"snapshot\":{{}}}}", .{snapshot_type});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, encoded);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("text") == null);
        try std.testing.expectEqual(@as(usize, 3), parsed.value.object.count());
    }
}
