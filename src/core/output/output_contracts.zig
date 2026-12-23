const std = @import("std");
const i18n = @import("../i18n/i18n.zig");
const localized_text = @import("../i18n/localized_text.zig");
const LocalizedText = localized_text.LocalizedText;
const messages = @import("../i18n/messages/output.zig");
const daemon_messages = @import("../i18n/messages/daemon.zig");
const daemon_endpoint = @import("../daemon/endpoint.zig");
const label_rows = @import("label_rows.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const doctor_runtime = @import("../cli/doctor_runtime.zig");
const computer_status = @import("../computer/status.zig");
const computer_protocol = @import("../computer/protocol.zig");
const model_provider = @import("../config/model_provider.zig");
const settings_store = @import("../config/settings_store.zig");
const model_catalog = @import("../providers/model_catalog.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_catalog_metadata = @import("../providers/model_catalog_metadata.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const mcp_health = @import("../mcp/health.zig");
const permissions = @import("../permissions/permissions.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const session_display_metadata = @import("../session/session_display_metadata.zig");
const session_codec = @import("../session/session_codec.zig");
const session_store = @import("../session/session_store.zig");
const usage_report = @import("../session/usage_report.zig");
const timing_report = @import("../workspace/timing_report.zig");
const display_width = @import("../shared/display_width.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const workspace_commands = @import("../workspace/workspace_commands.zig");
const crew_rules = @import("../crew/rules.zig");
const crew_model = @import("../crew/model.zig");
const crew_roster = @import("../crew/roster.zig");
const crew_presence = @import("../crew/presence.zig");
const crew_memorial = @import("../crew/memorial.zig");
const crew_messages = @import("../i18n/messages/app_runtime.zig");

const Allocator = std.mem.Allocator;

// Every part is independently owned and can outlive the borrowed snapshot.
const SemanticTextBuilder = struct {
    alloc: Allocator,
    parts: std.ArrayList(LocalizedText) = .empty,

    fn deinit(self: *SemanticTextBuilder) void {
        for (self.parts.items) |part| part.deinit(self.alloc);
        self.parts.deinit(self.alloc);
    }

    fn append(self: *SemanticTextBuilder, owned: LocalizedText) !void {
        errdefer owned.deinit(self.alloc);
        try self.parts.append(self.alloc, owned);
    }

    fn text(self: *SemanticTextBuilder, value: LocalizedText) !void {
        try self.append(try value.clone(self.alloc));
    }

    fn literal(self: *SemanticTextBuilder, bytes: []const u8) !void {
        try self.append(.{ .literal = try self.alloc.dupe(u8, bytes) });
    }

    fn message(self: *SemanticTextBuilder, catalog: localized_text.Catalog, comptime id: []const u8, args: anytype) !void {
        try self.append(try localized_text.formatTuple(self.alloc, catalog, id, args));
    }

    fn print(self: *SemanticTextBuilder, comptime fmt: []const u8, args: anytype) !void {
        try self.append(.{ .literal = try std.fmt.allocPrint(self.alloc, fmt, args) });
    }

    fn terminalSafe(self: *SemanticTextBuilder, bytes: []const u8) !void {
        const encoded = try text_utils.encodeTerminalSafe(self.alloc, bytes, std.math.maxInt(usize));
        try self.append(.{ .literal = encoded.bytes });
    }

    fn label(self: *SemanticTextBuilder, english: []const u8) !void {
        try self.text(labelText(english));
    }

    fn finish(self: *SemanticTextBuilder) !LocalizedText {
        return .{ .concat = try self.parts.toOwnedSlice(self.alloc) };
    }
};

/// Aligned `label  value` rows with independently owned labels and values.
/// An empty label continues the previous row; gaps separate groups.
const SemanticRowsBuilder = struct {
    alloc: Allocator,
    rows: std.ArrayList(localized_text.Row) = .empty,
    /// The value of the last row while it is open.
    value: ?SemanticTextBuilder = null,

    fn deinit(self: *SemanticRowsBuilder) void {
        if (self.value) |*value| value.deinit();
        for (self.rows.items) |entry| {
            entry.label.deinit(self.alloc);
            entry.value.deinit(self.alloc);
        }
        self.rows.deinit(self.alloc);
    }

    /// Starts a row and returns the builder for its value, valid until the next row.
    fn row(self: *SemanticRowsBuilder, label: LocalizedText) !*SemanticTextBuilder {
        try self.close();
        const owned = try label.clone(self.alloc);
        errdefer owned.deinit(self.alloc);
        try self.rows.append(self.alloc, .{ .label = owned });
        self.value = .{ .alloc = self.alloc };
        return &self.value.?;
    }

    fn continuation(self: *SemanticRowsBuilder) !*SemanticTextBuilder {
        return self.row(.{ .literal = "" });
    }

    /// One blank row between groups. Leading and repeated gaps are dropped.
    fn gap(self: *SemanticRowsBuilder) !void {
        try self.close();
        const last = self.rows.getLastOrNull() orelse return;
        if (last.gap) return;
        try self.rows.append(self.alloc, .{ .gap = true });
    }

    fn close(self: *SemanticRowsBuilder) !void {
        const value = if (self.value) |*open| open else return;
        self.rows.items[self.rows.items.len - 1].value = try value.finish();
        self.value = null;
    }

    /// Trailing gaps are dropped; the rows never start with a line break.
    fn finish(self: *SemanticRowsBuilder) !LocalizedText {
        try self.close();
        while (self.rows.getLastOrNull()) |last| {
            if (!last.gap) break;
            _ = self.rows.pop();
        }
        return .{ .rows = try self.rows.toOwnedSlice(self.alloc) };
    }
};

/// Renders and releases an owned semantic body.
fn renderOwned(alloc: Allocator, body: LocalizedText, locale: i18n.Locale) ![]u8 {
    defer body.deinit(alloc);
    return body.render(alloc, locale);
}

/// The string form of a row-block notice body: a leading line break puts the
/// rows on a fresh line below the notice label.
fn renderRowBlock(alloc: Allocator, body: LocalizedText, locale: i18n.Locale) ![]u8 {
    defer body.deinit(alloc);
    const rendered = try body.render(alloc, locale);
    defer alloc.free(rendered);
    return std.mem.concat(alloc, u8, &.{ "\n", rendered });
}

/// Known presentation labels stay semantic; any other bytes stay literal data.
fn labelText(english: []const u8) LocalizedText {
    const key = messages.labelKey(english) orelse return .{ .literal = english };
    return localized_text.text(.output, @tagName(key));
}

fn permissionModeText(mode: types.PermissionMode) LocalizedText {
    return localized_text.text(.permissions, switch (mode) {
        .ask => "mode_ask",
        .auto => "mode_auto",
        .full_access => "mode_full_access",
    });
}

pub const OutputFormat = enum {
    text,
    json,
};

/// Borrows daemon protocol values; both renderers describe the same snapshot.
pub const DaemonSnapshot = union(enum) {
    status: ?Status,
    stop,
    autostart: Autostart,

    pub const Status = struct {
        version: []const u8,
        pid: u32,
        started_at_ms: i64,
        connections: usize,
        sessions_open: usize,
        turns_running: usize,
        interactions_pending: usize,
        remote: struct { online: bool, controllers: usize, connections: usize, unavailable: ?Unavailable = null },
        autostart: bool,
        autostart_unavailable: ?Unavailable = null,
        /// The daemon could not claim the shared anchor endpoint; the wire
        /// field is present only when true.
        shared_endpoint_unavailable: bool = false,
    };

    pub const Unavailable = enum { durable_path_unsafe, private_state_permissions_unsupported };

    pub const Autostart = struct { enabled: bool, unit_path: []const u8 };

    pub fn render(self: DaemonSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        switch (format) {
            .json => switch (self) {
                .status => |maybe_status| if (maybe_status) |status| {
                    try std.json.Stringify.value(.{
                        .kind = "daemon",
                        .action = "status",
                        .running = true,
                        .version = status.version,
                        .pid = status.pid,
                        .started_at_ms = status.started_at_ms,
                        .connections = status.connections,
                        .sessions_open = status.sessions_open,
                        .turns_running = status.turns_running,
                        .interactions_pending = status.interactions_pending,
                        .remote = status.remote,
                        .autostart = status.autostart,
                        .autostart_unavailable = status.autostart_unavailable,
                        .shared_endpoint_unavailable = if (status.shared_endpoint_unavailable) @as(?bool, true) else null,
                    }, .{ .emit_null_optional_fields = false }, &out.writer);
                } else {
                    try out.writer.writeAll("{\"kind\":\"daemon\",\"action\":\"status\",\"running\":false}");
                },
                .stop => try out.writer.writeAll("{\"kind\":\"daemon\",\"action\":\"stop\",\"stopped\":true}"),
                .autostart => |autostart| try std.json.Stringify.value(.{
                    .kind = "daemon",
                    .action = "autostart",
                    .enabled = autostart.enabled,
                    .unit_path = autostart.unit_path,
                }, .{}, &out.writer),
            },
            .text => switch (self) {
                .status => |maybe_status| if (maybe_status) |status| {
                    try out.writer.print("Daemon running: pid {d}, version {s}\nStarted at: {d} ms\nConnections: {d}\nSessions open: {d}\nTurns running: {d}\nInteractions pending: {d}\n", .{
                        status.pid,           status.version,       status.started_at_ms,        status.connections,
                        status.sessions_open, status.turns_running, status.interactions_pending,
                    });
                    if (status.remote.unavailable) |cause| {
                        try out.writer.print("Remote: unavailable ({s})\n", .{@tagName(cause)});
                    } else {
                        try out.writer.print("Remote: online={s}, controllers={d}, connections={d}\n", .{
                            if (status.remote.online) "yes" else "no", status.remote.controllers, status.remote.connections,
                        });
                    }
                    if (status.autostart_unavailable) |cause| {
                        try out.writer.print("Autostart: unavailable ({s})\n", .{@tagName(cause)});
                    } else {
                        try out.writer.print("Autostart: {s}\n", .{if (status.autostart) "on" else "off"});
                    }
                    if (status.shared_endpoint_unavailable) {
                        const anchor = try daemon_endpoint.anchorDir(alloc);
                        defer alloc.free(anchor);
                        try daemon_messages.Messages.format(&out.writer, i18n.resolve(.auto), .shared_endpoint_unavailable, .{anchor});
                        try out.writer.writeByte('\n');
                    }
                } else {
                    try out.writer.writeAll("Daemon is not running.\n");
                },
                .stop => try out.writer.writeAll("Daemon stopped.\n"),
                .autostart => |autostart| try out.writer.print("Daemon autostart: {s}\nUnit: {s}\n", .{
                    if (autostart.enabled) "on" else "off", autostart.unit_path,
                }),
            },
        }
        return out.toOwnedSlice();
    }
};

test "daemon snapshot text and JSON preserve every status field" {
    const alloc = std.testing.allocator;
    const snapshot: DaemonSnapshot = .{ .status = .{
        .version = "1.2.3",
        .pid = 123,
        .started_at_ms = 456,
        .connections = 2,
        .sessions_open = 3,
        .turns_running = 4,
        .interactions_pending = 5,
        .remote = .{ .online = false, .controllers = 6, .connections = 0 },
        .autostart = true,
    } };
    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    const json = try snapshot.render(alloc, .json);
    defer alloc.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 123), root.get("pid").?.integer);
    try std.testing.expectEqualStrings("1.2.3", root.get("version").?.string);
    try std.testing.expectEqual(@as(i64, 456), root.get("started_at_ms").?.integer);
    try std.testing.expectEqual(@as(i64, 2), root.get("connections").?.integer);
    try std.testing.expectEqual(@as(i64, 3), root.get("sessions_open").?.integer);
    try std.testing.expectEqual(@as(i64, 4), root.get("turns_running").?.integer);
    try std.testing.expectEqual(@as(i64, 5), root.get("interactions_pending").?.integer);
    try std.testing.expectEqual(@as(i64, 0), root.get("remote").?.object.get("connections").?.integer);
    try std.testing.expect(!root.get("remote").?.object.get("online").?.bool);
    try std.testing.expectEqual(@as(i64, 6), root.get("remote").?.object.get("controllers").?.integer);
    try std.testing.expect(root.get("autostart").?.bool);
    try std.testing.expect(root.get("remote").?.object.get("unavailable") == null);
    try std.testing.expect(root.get("autostart_unavailable") == null);
    for ([_][]const u8{ "123", "1.2.3", "456", "Connections: 2", "Sessions open: 3", "Turns running: 4", "Interactions pending: 5", "connections=0", "online=no", "controllers=6", "Autostart: on" }) |field| {
        try std.testing.expect(std.mem.find(u8, text, field) != null);
    }
}

test "daemon snapshot renders unsafe optional services as unavailable rather than unpaired or off" {
    const alloc = std.testing.allocator;
    inline for (std.meta.tags(DaemonSnapshot.Unavailable)) |cause| {
        const snapshot: DaemonSnapshot = .{ .status = .{
            .version = "1",
            .pid = 1,
            .started_at_ms = 0,
            .connections = 1,
            .sessions_open = 1,
            .turns_running = 0,
            .interactions_pending = 0,
            .remote = .{ .online = false, .controllers = 0, .connections = 0, .unavailable = cause },
            .autostart = false,
            .autostart_unavailable = cause,
        } };
        const text = try snapshot.render(alloc, .text);
        defer alloc.free(text);
        try std.testing.expect(std.mem.find(u8, text, "Remote: unavailable (") != null);
        try std.testing.expect(std.mem.find(u8, text, "Autostart: unavailable (") != null);
        try std.testing.expect(std.mem.find(u8, text, "paired=no") == null);
        try std.testing.expect(std.mem.find(u8, text, "Autostart: off") == null);
        const json = try snapshot.render(alloc, .json);
        defer alloc.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(@tagName(cause), parsed.value.object.get("remote").?.object.get("unavailable").?.string);
        try std.testing.expectEqualStrings(@tagName(cause), parsed.value.object.get("autostart_unavailable").?.string);
    }
}

test "daemon snapshot reports an unavailable shared endpoint only when set" {
    if (comptime @import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos) return @import("test_tier").skip(.platform_unsupported, "the shared endpoint is Unix-only");
    const alloc = std.testing.allocator;
    const io_mod = @import("../shared/io.zig");
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", "/home/alice");
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    var status: DaemonSnapshot.Status = .{
        .version = "1",
        .pid = 1,
        .started_at_ms = 0,
        .connections = 1,
        .sessions_open = 0,
        .turns_running = 0,
        .interactions_pending = 0,
        .remote = .{ .online = false, .controllers = 0, .connections = 0 },
        .autostart = false,
    };
    {
        const json = try (DaemonSnapshot{ .status = status }).render(alloc, .json);
        defer alloc.free(json);
        try std.testing.expect(std.mem.find(u8, json, "shared_endpoint_unavailable") == null);
        const text = try (DaemonSnapshot{ .status = status }).render(alloc, .text);
        defer alloc.free(text);
        try std.testing.expect(std.mem.find(u8, text, "/tmp/reirin-daemon-") == null);
    }
    status.shared_endpoint_unavailable = true;
    const json = try (DaemonSnapshot{ .status = status }).render(alloc, .json);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("shared_endpoint_unavailable").?.bool);
    const text = try (DaemonSnapshot{ .status = status }).render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "/tmp/reirin-daemon-") != null);
}

test "daemon snapshot represents absence stop and autostart without a live daemon" {
    const alloc = std.testing.allocator;
    const snapshots = [_]DaemonSnapshot{
        .{ .status = null }, .stop, .{ .autostart = .{ .enabled = false, .unit_path = "/home/user/a\"b.service" } },
    };
    for (snapshots) |snapshot| {
        const text = try snapshot.render(alloc, .text);
        defer alloc.free(text);
        const json = try snapshot.render(alloc, .json);
        defer alloc.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("daemon", parsed.value.object.get("kind").?.string);
        try std.testing.expect(text.len > 0);
    }
}

/// Borrowed crew picture, project progress, and cemetery page. Both output
/// formats use this snapshot; callers retain borrowed values through rendering.
pub const CrewSnapshot = struct {
    locale: i18n.Locale = .en,
    workspace_root: []const u8,
    standing: *const crew_model.Standing,
    /// Omit when no runtime is available; the canonical idle roster is projected.
    picture: ?*const crew_model.Picture = null,
    cemetery: Cemetery = .{},

    pub const Cemetery = struct {
        available: bool = false,
        source_error: ?[]const u8 = null,
        incomplete: bool = false,
        offset: usize = 0,
        total: usize = 0,
        next_offset: ?usize = null,
        revision: u64 = 0,
        records: []const crew_memorial.Entry = &.{},

        pub fn jsonStringify(self: Cemetery, json: *std.json.Stringify) !void {
            try json.beginObject();
            try json.objectField("available");
            try json.write(self.available);
            try json.objectField("source_error");
            try json.write(self.source_error);
            try json.objectField("incomplete");
            try json.write(self.incomplete);
            try json.objectField("offset");
            try json.write(self.offset);
            try json.objectField("total");
            try json.write(self.total);
            try json.objectField("next_offset");
            try json.write(self.next_offset);
            try json.objectField("revision");
            try json.write(self.revision);
            try json.objectField("records");
            try json.beginArray();
            for (self.records) |*entry| {
                // The durable store keys stones by parent and child identity,
                // not by mutable names or the work generation retained by migration.
                var id_buf: [511]u8 = undefined;
                const id = std.fmt.bufPrint(&id_buf, "{s}:{s}", .{ entry.parent_id.slice(), entry.child_id.slice() }) catch unreachable;
                const Report = struct { cause: []const u8, bio: []const u8, last_words: []const u8 };
                const report: ?Report = if (entry.report) |*value| .{
                    .cause = value.cause.slice(),
                    .bio = value.bio.slice(),
                    .last_words = value.last_words.slice(),
                } else null;
                try json.write(.{
                    .id = id,
                    .parent_id = entry.parent_id.slice(),
                    .child_id = entry.child_id.slice(),
                    .name = entry.name.slice(),
                    .root_turn_id = entry.root_turn_id,
                    .work_id = entry.work_id.slice(),
                    .work_generation = entry.work_generation,
                    .ended_at_ms = entry.ended_at_ms,
                    .outcome = @tagName(entry.outcome),
                    .memorial = report,
                });
            }
            try json.endArray();
            try json.endObject();
        }
    };

    fn pictureOrDefault(self: CrewSnapshot, fallback: *crew_model.Picture) *const crew_model.Picture {
        if (self.picture) |picture| return picture;
        fallback.* = .{};
        crew_roster.project(&fallback.roster, .{}, &fallback.roster);
        return fallback;
    }

    pub fn render(self: CrewSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    /// `/crew --json` output: the persisted workspace progress only, as the
    /// CLI prints it. Live picture fields belong to `renderJson`.
    pub fn renderProgressJson(self: CrewSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try self.writeProgressFields(&json);
        try json.endObject();
        return out.toOwnedSlice();
    }

    fn writeProgressFields(self: CrewSnapshot, json: *std.json.Stringify) !void {
        const standing = self.standing;
        const level = crew_rules.levelFor(standing.xp);
        try json.objectField("kind");
        try json.write("crew");
        try json.objectField("workspace_root");
        try json.write(self.workspace_root);
        try json.objectField("level");
        try json.write(level);
        try json.objectField("xp");
        try json.write(standing.xp);
        try json.objectField("level_xp");
        try json.write(crew_rules.threshold(level));
        try json.objectField("next_level_xp");
        try json.write(if (level < crew_rules.max_level) crew_rules.threshold(level + 1) else null);
        try json.objectField("counters");
        try json.write(standing.counters);
        try json.objectField("streak");
        try json.write(standing.streak);
        try json.objectField("achievements");
        try json.beginArray();
        for (crew_rules.achievements, standing.unlocked) |achievement, unlocked| {
            const at_ms = unlocked orelse continue;
            try json.write(.{ .id = achievement.key, .unlocked_at_ms = at_ms });
        }
        try json.endArray();
        try json.objectField("recent_awards");
        try json.beginArray();
        for (standing.awardSlice()) |*award| {
            try json.write(.{ .kind = @tagName(award.kind), .xp = award.xp, .label = award.label.slice(), .at_ms = award.at_ms });
        }
        try json.endArray();
    }

    /// Full crew view snapshot: progress plus the live picture and cemetery.
    pub fn renderJson(self: CrewSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try self.writeProgressFields(&json);
        try json.objectField("achievement_catalog");
        try json.beginArray();
        for (crew_rules.achievements) |achievement| {
            try json.write(.{ .id = achievement.key, .name_id = achievement.name_id, .condition_id = achievement.condition_id });
        }
        try json.endArray();
        var fallback: crew_model.Picture = undefined;
        const picture = self.pictureOrDefault(&fallback);
        try json.objectField("sampled_at_ms");
        try json.write(picture.now_wall_ms);
        try json.objectField("employees");
        try json.beginArray();
        for (picture.roster.slice()) |*employee| {
            try json.write(.{
                .id = employee.key.slice(),
                .name = employee.name.slice(),
                .kind = @tagName(employee.kind),
                .state = @tagName(employee.state),
                .facility = @tagName(employee.room),
                .tool = @tagName(employee.tool),
                .task = employee.task.slice(),
                .activity = employee.activity.slice(),
                .latest = employee.latest.slice(),
                .started_ms = employee.started_ms,
                .ended_ms = employee.ended_ms,
                .steps = employee.steps,
                .failed_steps = employee.failed_steps,
                .tokens = employee.tokens,
            });
        }
        try json.endArray();
        try json.objectField("hidden_employees");
        try json.write(picture.roster.hidden);
        try json.objectField("facilities");
        try json.beginArray();
        const facilities = crew_presence.facilities(&picture.roster);
        for (&facilities) |*facility| {
            try json.beginObject();
            try json.objectField("id");
            try json.write(@tagName(facility.id));
            try json.objectField("occupants");
            try json.beginArray();
            for (facility.employeeIndices()) |index| try json.write(picture.roster.items[index].key.slice());
            try json.endArray();
            try json.objectField("working");
            try json.write(facility.working);
            try json.endObject();
        }
        try json.endArray();
        const mission = &picture.mission;
        try json.objectField("mission");
        try json.beginObject();
        try json.objectField("active");
        try json.write(mission.active);
        try json.objectField("goal");
        try json.write(mission.goal.slice());
        try json.objectField("stages");
        try json.beginArray();
        for (mission.stageSlice()) |*stage| try json.write(.{ .id = stage.key.slice(), .label = stage.label.slice(), .state = @tagName(stage.state) });
        try json.endArray();
        inline for (.{ "started_ms", "xp", "tool_calls", "failed_tools", "tests_fixed", "stages_cleared", "files_committed", "approvals" }) |field| {
            try json.objectField(field);
            try json.write(@field(mission, field));
        }
        try json.endObject();
        try json.objectField("services");
        try json.write(.{
            .turn_running = picture.services.turn_running,
            .planner = @tagName(picture.services.planner),
        });
        try json.objectField("awaiting_user");
        try json.write(picture.awaiting_user);
        try json.objectField("cemetery");
        try json.write(self.cemetery);
        try json.endObject();
        return out.toOwnedSlice();
    }

    pub fn renderText(self: CrewSnapshot, alloc: Allocator) ![]u8 {
        const body = try self.semanticText(alloc);
        defer body.deinit(alloc);
        return body.render(alloc, self.locale);
    }

    /// Owned human presentation; JSON identifiers and award data stay canonical.
    pub fn semanticText(self: CrewSnapshot, alloc: Allocator) !LocalizedText {
        const standing = self.standing;
        const progress = crew_rules.progress(standing.xp);
        var unlocked: usize = 0;
        for (standing.unlocked) |at_ms| unlocked += @intFromBool(at_ms != null);
        const counters = standing.counters;
        var out: SemanticTextBuilder = .{ .alloc = alloc };
        errdefer out.deinit();
        try out.message(.app_runtime, "crew_summary", .{
            progress.level,
            standing.xp,
            progress.span - progress.into,
            counters.tests_fixed,
            counters.stages_cleared,
            counters.files_committed,
            counters.turns_completed,
            counters.approvals_granted,
            standing.streak,
            unlocked,
        });
        var fallback: crew_model.Picture = undefined;
        const picture = self.pictureOrDefault(&fallback);
        try out.literal("\n\n");
        try out.text(localized_text.text(.ui_crew, "tab_roster"));
        if (picture.roster.hidden != 0) try out.message(.ui_crew, "more", .{picture.roster.hidden});
        for (picture.roster.slice()) |*employee| {
            try out.literal("\n  ");
            try out.terminalSafe(employee.key.slice());
            try out.literal(" · ");
            try out.terminalSafe(employee.name.slice());
            try out.print(" [{s}] {s} @ {s} ({s})", .{ @tagName(employee.kind), @tagName(employee.state), @tagName(employee.room), @tagName(employee.tool) });
            if (crew_presence.elapsedMs(employee, picture.now_wall_ms)) |elapsed| try out.print(" · {d} ms", .{elapsed});
            try out.print(" · started_ms={d} ended_ms={d} steps={d} failed_steps={d} tokens={d}", .{ employee.started_ms, employee.ended_ms, employee.steps, employee.failed_steps, employee.tokens });
            inline for (.{ .{ "field_task", "task" }, .{ "field_activity", "activity" }, .{ "field_latest", "latest" } }) |field| {
                const value = @field(employee, field[1]).slice();
                if (value.len != 0) {
                    try out.literal("\n    ");
                    try out.text(localized_text.text(.ui_crew, field[0]));
                    try out.literal(": ");
                    try out.terminalSafe(value);
                }
            }
        }
        try out.literal("\n\n");
        try out.text(localized_text.text(.ui_crew, "field_room"));
        const facilities = crew_presence.facilities(&picture.roster);
        for (&facilities) |*facility| {
            try out.print("\n  {s}{s}:", .{ @tagName(facility.id), if (facility.working) " [tool]" else "" });
            for (facility.employeeIndices()) |index| {
                try out.literal(" ");
                try out.terminalSafe(picture.roster.items[index].key.slice());
            }
        }
        const mission = &picture.mission;
        try out.literal("\n\n");
        try out.text(localized_text.text(.ui_crew, "field_mission"));
        try out.print(" · active={s} started_ms={d}\n  ", .{ if (mission.active) "true" else "false", mission.started_ms });
        try out.terminalSafe(mission.goal.slice());
        for (mission.stageSlice()) |*stage| {
            try out.print("\n  [{s}] ", .{@tagName(stage.state)});
            try out.terminalSafe(stage.key.slice());
            try out.literal(" · ");
            try out.terminalSafe(stage.label.slice());
        }
        try out.print("\n  xp={d} tool_calls={d} failed_tools={d} tests_fixed={d} stages_cleared={d} files_committed={d} approvals={d}\nservices: turn_running={s} planner={s} awaiting_user={s} sampled_at_ms={d}", .{
            mission.xp,                                             mission.tool_calls,                 mission.failed_tools,                           mission.tests_fixed, mission.stages_cleared, mission.files_committed, mission.approvals,
            if (picture.services.turn_running) "true" else "false", @tagName(picture.services.planner), if (picture.awaiting_user) "true" else "false", picture.now_wall_ms,
        });
        try out.literal("\n\n");
        try out.text(localized_text.text(.ui_crew, "tab_cemetery"));
        try out.literal("\n");
        const cemetery = self.cemetery;
        if (!cemetery.available or cemetery.incomplete or cemetery.source_error != null) {
            const safe_error = try text_utils.encodeTerminalSafe(alloc, cemetery.source_error orelse "unavailable", std.math.maxInt(usize));
            defer alloc.free(safe_error.bytes);
            if (!cemetery.available) {
                try out.message(.ui_crew, "cemetery_error", .{safe_error.bytes});
            } else {
                try out.message(.ui_crew, "cemetery_incomplete", .{safe_error.bytes});
            }
            try out.literal("\n");
        } else if (cemetery.records.len == 0 and cemetery.total == 0) {
            try out.text(localized_text.text(.ui_crew, "cemetery_empty"));
            try out.literal("\n");
        }
        try out.print("offset={d} total={d} revision={d}", .{ cemetery.offset, cemetery.total, cemetery.revision });
        if (cemetery.next_offset) |next| try out.print(" next_offset={d}", .{next});
        for (cemetery.records) |*entry| {
            try out.literal("\n  ");
            try out.terminalSafe(entry.parent_id.slice());
            try out.literal(":");
            try out.terminalSafe(entry.child_id.slice());
            try out.literal(" · ");
            try out.terminalSafe(entry.name.slice());
            try out.print(" [{s}] root_turn_id={d} work_generation={d} work_id=", .{ @tagName(entry.outcome), entry.root_turn_id, entry.work_generation });
            try out.terminalSafe(entry.work_id.slice());
            if (entry.ended_at_ms) |ended| try out.print(" ended_at_ms={d}", .{ended});
            if (entry.report) |*report| {
                inline for (.{ .{ "cemetery_cause", "cause" }, .{ "cemetery_bio", "bio" }, .{ "cemetery_last_words", "last_words" } }) |field| {
                    try out.literal("\n    ");
                    try out.text(localized_text.text(.ui_crew, field[0]));
                    try out.literal(": ");
                    try out.terminalSafe(@field(report, field[1]).slice());
                }
            } else {
                try out.literal("\n    ");
                try out.text(localized_text.text(.ui_crew, "cemetery_missing"));
            }
        }
        return out.finish();
    }
};

test "crew snapshot retains progress fields and projects the canonical default roster" {
    const alloc = std.testing.allocator;
    var standing: crew_model.Standing = .{ .xp = 62, .streak = 3, .counters = .{ .tests_fixed = 1, .files_committed = 1, .turns_completed = 1 } };
    standing.unlocked[0] = 1760000000000;
    standing.awards[0] = .{ .kind = .test_fixed, .xp = 50, .label = .init("make test"), .at_ms = 1760000000000 };
    standing.award_count = 1;
    const snapshot: CrewSnapshot = .{ .workspace_root = "/abs/root", .standing = &standing };
    const bytes = try snapshot.render(alloc, .json);
    defer alloc.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("crew", root.get("kind").?.string);
    try std.testing.expectEqualStrings("/abs/root", root.get("workspace_root").?.string);
    try std.testing.expectEqual(@as(i64, 1), root.get("level").?.integer);
    try std.testing.expectEqual(@as(i64, 62), root.get("xp").?.integer);
    try std.testing.expectEqual(@as(i64, 0), root.get("level_xp").?.integer);
    try std.testing.expectEqual(@as(i64, 100), root.get("next_level_xp").?.integer);
    try std.testing.expectEqual(@as(i64, 3), root.get("streak").?.integer);
    try std.testing.expectEqual(@as(i64, 1), root.get("counters").?.object.get("tests_fixed").?.integer);
    const achievement = root.get("achievements").?.array.items[0].object;
    try std.testing.expectEqualStrings("first_green", achievement.get("id").?.string);
    try std.testing.expectEqual(@as(i64, 1760000000000), achievement.get("unlocked_at_ms").?.integer);
    const award = root.get("recent_awards").?.array.items[0].object;
    try std.testing.expectEqualStrings("test_fixed", award.get("kind").?.string);
    try std.testing.expectEqualStrings("make test", award.get("label").?.string);
    try std.testing.expectEqual(@as(i64, 50), award.get("xp").?.integer);
    try std.testing.expectEqual(@as(i64, 1760000000000), award.get("at_ms").?.integer);
    const catalog = root.get("achievement_catalog").?.array.items;
    try std.testing.expectEqual(crew_rules.achievements.len, catalog.len);
    inline for (crew_rules.achievements, 0..) |item, index| {
        try std.testing.expectEqualStrings(item.key, catalog[index].object.get("id").?.string);
        try std.testing.expectEqualStrings(item.name_id, catalog[index].object.get("name_id").?.string);
        try std.testing.expectEqualStrings(item.condition_id, catalog[index].object.get("condition_id").?.string);
        _ = @field(i18n.ui_crew.Msg, item.name_id);
        _ = @field(i18n.ui_crew.Msg, item.condition_id);
    }
    const employees = root.get("employees").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), employees.len);
    for ([_][]const u8{ "main", "planner" }, employees, 0..) |id, employee, index| {
        try std.testing.expectEqualStrings(id, employee.object.get("id").?.string);
        try std.testing.expectEqualStrings(id, employee.object.get("name").?.string);
        try std.testing.expectEqualStrings(id, employee.object.get("kind").?.string);
        try std.testing.expectEqualStrings(if (index == 0) "idle" else "off", employee.object.get("state").?.string);
    }
    const facilities = root.get("facilities").?.array.items;
    try std.testing.expectEqual(@as(usize, 6), facilities.len);
    for (std.enums.values(crew_model.Room), facilities) |room, facility| {
        try std.testing.expectEqualStrings(@tagName(room), facility.object.get("id").?.string);
        try std.testing.expect(!facility.object.get("working").?.bool);
        const occupants = facility.object.get("occupants").?.array.items;
        try std.testing.expectEqual(@as(usize, if (room == .bullpen) 1 else 0), occupants.len);
        if (room == .bullpen) try std.testing.expectEqualStrings("main", occupants[0].string);
    }
    try std.testing.expectEqual(@as(i64, 0), root.get("sampled_at_ms").?.integer);
    try std.testing.expectEqual(@as(i64, 0), root.get("hidden_employees").?.integer);
    try std.testing.expect(!root.get("mission").?.object.get("active").?.bool);
    try std.testing.expect(!root.get("services").?.object.get("turn_running").?.bool);
    try std.testing.expect(!root.get("awaiting_user").?.bool);
    try std.testing.expect(!root.get("cemetery").?.object.get("available").?.bool);
    try std.testing.expect(root.get("cemetery").?.object.get("source_error").? == .null);
    try std.testing.expect(std.mem.find(u8, bytes, "\"buf\"") == null);
}

test "crew snapshot serializes live employees facilities mission and service state as slices" {
    const alloc = std.testing.allocator;
    const standing: crew_model.Standing = .{ .xp = 250 };
    var picture: crew_model.Picture = .{ .now_wall_ms = 4000, .awaiting_user = true, .services = .{ .turn_running = true, .planner = .thinking } };
    crew_roster.project(&picture.roster, .{
        .main = .{ .turn_active = true, .phase = .running, .tool = .edit, .activity = "edit a\"b.zig", .task = "ship it", .latest = "patching", .started_ms = 1000, .steps = 5, .failed_steps = 2, .tokens = 9000 },
        .planner = .{ .configured = true, .state = .thinking },
        .subagents = &.{
            .{ .agent = "reader", .ordinal = 1, .node_state = .active, .tool_name = "read_file", .tool_target = "src/main.zig" },
            .{ .agent = "settled", .ordinal = 2, .node_state = .done, .started_ms = 1200, .ended_ms = 2200 },
        },
        .hidden_subagents = 7,
    }, &picture.roster);
    picture.mission = .{ .active = true, .goal = .init("ship it"), .started_ms = 1000, .xp = 72, .tool_calls = 5, .failed_tools = 2, .tests_fixed = 1, .stages_cleared = 1, .files_committed = 1, .approvals = 1, .stage_count = 2 };
    picture.mission.stages[0] = .{ .key = .init("research"), .label = .init("Read the contract"), .state = .cleared };
    picture.mission.stages[1] = .{ .key = .init("patch"), .label = .init("Patch the service"), .state = .in_progress };
    const snapshot: CrewSnapshot = .{ .workspace_root = "/abs/root", .standing = &standing, .picture = &picture };
    const bytes = try snapshot.render(alloc, .json);
    defer alloc.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 250), root.get("xp").?.integer);
    try std.testing.expectEqual(@as(i64, 4000), root.get("sampled_at_ms").?.integer);
    try std.testing.expectEqual(@as(i64, 7), root.get("hidden_employees").?.integer);
    const main = root.get("employees").?.array.items[0].object;
    try std.testing.expectEqualStrings("edit a\"b.zig", main.get("activity").?.string);
    try std.testing.expectEqualStrings("ship it", main.get("task").?.string);
    try std.testing.expectEqualStrings("patching", main.get("latest").?.string);
    try std.testing.expectEqualStrings("workshop", main.get("facility").?.string);
    try std.testing.expectEqualStrings("edit", main.get("tool").?.string);
    try std.testing.expectEqualStrings("tool", main.get("state").?.string);
    try std.testing.expectEqual(@as(i64, 1000), main.get("started_ms").?.integer);
    try std.testing.expectEqual(@as(i64, 0), main.get("ended_ms").?.integer);
    try std.testing.expectEqual(@as(i64, 5), main.get("steps").?.integer);
    try std.testing.expectEqual(@as(i64, 2), main.get("failed_steps").?.integer);
    try std.testing.expectEqual(@as(i64, 9000), main.get("tokens").?.integer);
    const facilities = root.get("facilities").?.array.items;
    const workshop = facilities[@intFromEnum(crew_model.Room.workshop)].object;
    try std.testing.expect(workshop.get("working").?.bool);
    try std.testing.expectEqualStrings("main", workshop.get("occupants").?.array.items[0].string);
    const library = facilities[@intFromEnum(crew_model.Room.library)].object;
    try std.testing.expect(library.get("working").?.bool);
    try std.testing.expectEqualStrings("agent:reader", library.get("occupants").?.array.items[0].string);
    try std.testing.expectEqual(@as(usize, 0), facilities[@intFromEnum(crew_model.Room.bullpen)].object.get("occupants").?.array.items.len);
    const mission = root.get("mission").?.object;
    try std.testing.expect(mission.get("active").?.bool);
    try std.testing.expectEqualStrings("ship it", mission.get("goal").?.string);
    try std.testing.expectEqual(@as(i64, 1000), mission.get("started_ms").?.integer);
    inline for (.{ .{ "xp", 72 }, .{ "tool_calls", 5 }, .{ "failed_tools", 2 }, .{ "tests_fixed", 1 }, .{ "stages_cleared", 1 }, .{ "files_committed", 1 }, .{ "approvals", 1 } }) |field| {
        try std.testing.expectEqual(@as(i64, field[1]), mission.get(field[0]).?.integer);
    }
    try std.testing.expectEqualStrings("research", mission.get("stages").?.array.items[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("Patch the service", mission.get("stages").?.array.items[1].object.get("label").?.string);
    try std.testing.expectEqualStrings("in_progress", mission.get("stages").?.array.items[1].object.get("state").?.string);
    const services = root.get("services").?.object;
    try std.testing.expect(services.get("turn_running").?.bool);
    try std.testing.expectEqualStrings("thinking", services.get("planner").?.string);
    try std.testing.expect(root.get("awaiting_user").?.bool);
    try std.testing.expect(std.mem.find(u8, bytes, "\"buf\"") == null);
    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    for ([_][]const u8{ "edit a\"b.zig", "patching", "ship it", "Read the contract", "agent:reader" }) |raw| {
        try std.testing.expect(std.mem.find(u8, text, raw) != null);
    }
}

test "crew cemetery preserves host facts nullable reports and explicit source failures" {
    const alloc = std.testing.allocator;
    const standing: crew_model.Standing = .{};
    const records = [_]crew_memorial.Entry{
        .{ .parent_id = .init("parent-a"), .child_id = .init("child"), .name = .init("reader"), .root_turn_id = 91, .work_id = .init("work-1"), .work_generation = 2, .ended_at_ms = 2500, .outcome = .failed, .report = try crew_memorial.Report.init("Victory", "I read the map.", "Keep going.") },
        .{ .parent_id = .init("parent-b"), .child_id = .init("child"), .name = .init("reader"), .root_turn_id = 92, .work_id = .init("work-2"), .work_generation = 1, .outcome = .interrupted },
    };
    const snapshot: CrewSnapshot = .{ .workspace_root = "/abs/root", .standing = &standing, .cemetery = .{ .available = true, .source_error = "CemeteryConflict", .incomplete = true, .offset = 64, .total = 130, .next_offset = 66, .revision = 130, .records = &records } };
    const bytes = try snapshot.render(alloc, .json);
    defer alloc.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const cemetery = parsed.value.object.get("cemetery").?.object;
    try std.testing.expect(cemetery.get("available").?.bool);
    try std.testing.expect(cemetery.get("incomplete").?.bool);
    try std.testing.expectEqualStrings("CemeteryConflict", cemetery.get("source_error").?.string);
    try std.testing.expectEqual(@as(i64, 64), cemetery.get("offset").?.integer);
    try std.testing.expectEqual(@as(i64, 130), cemetery.get("total").?.integer);
    try std.testing.expectEqual(@as(i64, 66), cemetery.get("next_offset").?.integer);
    try std.testing.expectEqual(@as(i64, 130), cemetery.get("revision").?.integer);
    const stones = cemetery.get("records").?.array.items;
    try std.testing.expectEqualStrings("parent-a:child", stones[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("parent-b:child", stones[1].object.get("id").?.string);
    const stone = stones[0].object;
    try std.testing.expectEqualStrings("parent-a", stone.get("parent_id").?.string);
    try std.testing.expectEqualStrings("child", stone.get("child_id").?.string);
    try std.testing.expectEqualStrings("reader", stone.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 91), stone.get("root_turn_id").?.integer);
    try std.testing.expectEqualStrings("work-1", stone.get("work_id").?.string);
    try std.testing.expectEqual(@as(i64, 2), stone.get("work_generation").?.integer);
    try std.testing.expectEqual(@as(i64, 2500), stone.get("ended_at_ms").?.integer);
    try std.testing.expectEqualStrings("failed", stone.get("outcome").?.string);
    const report = stone.get("memorial").?.object;
    try std.testing.expectEqualStrings("Victory", report.get("cause").?.string);
    try std.testing.expectEqualStrings("I read the map.", report.get("bio").?.string);
    try std.testing.expectEqualStrings("Keep going.", report.get("last_words").?.string);
    try std.testing.expect(stones[1].object.get("memorial").? == .null);
    try std.testing.expect(stones[1].object.get("ended_at_ms").? == .null);
    try std.testing.expect(stone.get("report") == null);
    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    for ([_][]const u8{ "CemeteryConflict", "Victory", "I read the map.", "Keep going." }) |raw| try std.testing.expect(std.mem.find(u8, text, raw) != null);
    const unavailable: CrewSnapshot = .{ .workspace_root = "/abs/root", .standing = &standing, .cemetery = .{ .source_error = "AccessDenied", .incomplete = true } };
    const failed_json = try unavailable.render(alloc, .json);
    defer alloc.free(failed_json);
    const failed = try std.json.parseFromSlice(std.json.Value, alloc, failed_json, .{});
    defer failed.deinit();
    try std.testing.expect(!failed.value.object.get("cemetery").?.object.get("available").?.bool);
    try std.testing.expectEqualStrings("AccessDenied", failed.value.object.get("cemetery").?.object.get("source_error").?.string);
    try std.testing.expect(failed.value.object.get("cemetery").?.object.get("next_offset").? == .null);
    const failed_text = try unavailable.render(alloc, .text);
    defer alloc.free(failed_text);
    try std.testing.expect(std.mem.find(u8, failed_text, "AccessDenied") != null);
    const partial: CrewSnapshot = .{ .workspace_root = "/abs/root", .standing = &standing, .cemetery = .{ .available = true, .source_error = "CemeteryConflict", .incomplete = true } };
    const partial_text = try partial.render(alloc, .text);
    defer alloc.free(partial_text);
    try std.testing.expect(std.mem.find(u8, partial_text, "CemeteryConflict") != null);
    var migrated = records[0];
    migrated.name.set("same identity");
    migrated.work_id.set("work-later");
    migrated.work_generation = 3;
    const rebound: CrewSnapshot = .{ .workspace_root = "/abs/root", .standing = &standing, .cemetery = .{ .available = true, .total = 1, .records = &.{migrated} } };
    const rebound_json = try rebound.render(alloc, .json);
    defer alloc.free(rebound_json);
    const rebound_parsed = try std.json.parseFromSlice(std.json.Value, alloc, rebound_json, .{});
    defer rebound_parsed.deinit();
    try std.testing.expectEqualStrings(stone.get("id").?.string, rebound_parsed.value.object.get("cemetery").?.object.get("records").?.array.items[0].object.get("id").?.string);
}

pub const CommandFailureSnapshot = struct {
    locale: i18n.Locale = .en,
    kind: []const u8,
    message: []const u8,
    code: []const u8,

    pub fn renderJson(self: CommandFailureSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        try out.writer.writeAll("{\"kind\":");
        try std.json.Stringify.value(self.kind, .{}, &out.writer);
        try out.writer.writeAll(",\"error\":");
        try std.json.Stringify.value(self.message, .{}, &out.writer);
        try out.writer.writeAll(",\"code\":");
        try std.json.Stringify.value(self.code, .{}, &out.writer);
        try out.writer.writeByte('}');
        return try out.toOwnedSlice();
    }
};

/// Borrows version/error text for one explicit update operation. Text and JSON
/// are rendered from this state; installation success always requires restart.
pub const UpdateSnapshot = struct {
    pub const Status = enum { available, up_to_date, installed, declined, @"error" };

    locale: i18n.Locale = .en,
    current_version: []const u8,
    nightly_version: ?[]const u8 = null,
    available: bool = false,
    status: Status,
    error_message: ?[]const u8 = null,
    code: ?[]const u8 = null,

    pub fn render(self: UpdateSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderJson(self: UpdateSnapshot, alloc: Allocator) ![]u8 {
        return std.json.Stringify.valueAlloc(alloc, .{
            .kind = "update",
            .current_version = self.current_version,
            .nightly_version = self.nightly_version,
            .available = self.available,
            .status = @tagName(self.status),
            .installed = self.status == .installed,
            .restart_required = self.status == .installed,
            .@"error" = self.error_message,
            .code = self.code,
        }, .{});
    }

    pub fn renderText(self: UpdateSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        // The outcome is the primary sentence; versions follow as aligned rows.
        switch (self.status) {
            .available => try out.writer.writeAll(messages.text(self.locale, .update_available)),
            .up_to_date => try out.writer.writeAll(messages.text(self.locale, .update_up_to_date)),
            .installed => try out.writer.writeAll(messages.text(self.locale, .update_installed)),
            .declined => try out.writer.writeAll(messages.text(self.locale, .update_declined)),
            .@"error" => {
                try messages.format(&out.writer, self.locale, .update_error, .{
                    self.error_message orelse self.code orelse messages.label(self.locale, "unknown"),
                });
                return out.toOwnedSlice();
            },
        }
        var rows = label_rows.Rows.init(alloc);
        defer rows.deinit();
        try rows.add(messages.text(self.locale, .update_label_current), "{s}", .{self.current_version});
        if (self.nightly_version) |version| try rows.add(messages.text(self.locale, .update_label_nightly), "{s}", .{version});
        try out.writer.writeByte('\n');
        try rows.write(&out.writer);
        return out.toOwnedSlice();
    }
};

/// Borrows a validated addition. Both CLI and interactive callers can render it
/// after persistence succeeds; rendered strings are owned by the caller.
pub const ProviderAdditionSnapshot = struct {
    locale: i18n.Locale = .en,
    addition: settings_store.ProviderAddition,

    pub fn render(self: ProviderAdditionSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: ProviderAdditionSnapshot, alloc: Allocator) ![]u8 {
        const locale = self.locale;
        return messages.allocPrint(alloc, locale, .provider_added, .{ self.addition.id, self.addition.model.?, self.addition.id });
    }

    pub fn renderJson(self: ProviderAdditionSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        const addition = self.addition;
        const auth_type: []const u8 = switch (addition.auth) {
            .none => "none",
            .bearer => "bearer",
            .x_api_key => "x-api-key",
        };
        try std.json.Stringify.value(.{
            .kind = "provider",
            .action = "add",
            .id = addition.id,
            .protocol = @tagName(addition.protocol),
            .base_url = addition.base_url,
            .auth = .{ .type = auth_type },
            .model = addition.model,
            .selection_changed = false,
        }, .{ .emit_null_optional_fields = false }, &out.writer);
        return try out.toOwnedSlice();
    }
};

pub const UsageSnapshot = struct {
    locale: i18n.Locale = .en,
    report: *const usage_report.Snapshot,
    /// Query-only dashboard details; CLI and command snapshots omit them.
    include_dashboard_details: bool = false,
    /// Desktop and ACP presentation lives beside the stable machine values.
    include_labels: bool = false,

    pub fn render(
        self: UsageSnapshot,
        alloc: Allocator,
        format: OutputFormat,
    ) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: UsageSnapshot, alloc: Allocator) ![]u8 {
        const locale = self.locale;
        const report = self.report;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        try messages.format(&out.writer, locale, .usage_title, .{messages.label(locale, report.scope.label())});
        if (report.history_turns) |turns| try messages.format(&out.writer, locale, .usage_session_turns, .{turns});
        switch (report.coverage) {
            .not_started => try out.writer.writeAll(messages.text(locale, .usage_not_started)),
            .partial => {
                var date_buf: [24]u8 = undefined;
                try messages.format(&out.writer, locale, .usage_partial, .{usageDate(&date_buf, locale, report.coverage_started_at_ms.?)});
            },
            .full => {},
        }
        switch (report.completeness) {
            .complete => {},
            .pending => try out.writer.writeAll(messages.text(locale, .usage_pending)),
            .incomplete => try out.writer.writeAll(messages.text(locale, .usage_incomplete)),
        }

        const totals = report.totals orelse {
            try self.writeOriginText(&out.writer);
            return try out.toOwnedSlice();
        };
        try messages.format(
            &out.writer,
            locale,
            .usage_tokens,
            .{ totals.total_tokens, totals.input_tokens, totals.output_tokens },
        );
        try messages.format(
            &out.writer,
            locale,
            .usage_cache,
            .{ totals.cache_read_tokens, totals.cache_write_tokens },
        );
        if (totals.reasoning_tokens) |reasoning| {
            try messages.format(&out.writer, locale, .usage_reasoning, .{reasoning});
        }
        if (totals.request_count) |requests| {
            try messages.format(&out.writer, locale, .usage_requests, .{requests});
        }
        try messages.format(&out.writer, locale, .usage_spend, .{ estimatedPrefix(totals), totals.total_cost });

        if (report.models.len > 0) {
            try out.writer.writeAll(messages.text(locale, .usage_models));
            for (report.models) |model| {
                try out.writer.writeAll("- ");
                try writeTerminalSafe(&out.writer, alloc, model.model);
                try messages.format(
                    &out.writer,
                    locale,
                    .usage_model_tokens,
                    .{ model.totals.total_tokens, estimatedPrefix(model.totals), model.totals.total_cost },
                );
            }
        }
        try self.writeOriginText(&out.writer);
        return try out.toOwnedSlice();
    }

    fn writeOriginText(self: UsageSnapshot, writer: *std.Io.Writer) !void {
        var wrote_header = false;
        for ([_]usage_report.FeatureOrigin{ .architecture, .planner, .review, .retro, .dream, .comic }) |origin| {
            const aggregate = self.report.origins.get(origin);
            if (!aggregate.hasUsage()) continue;
            const totals = try aggregate.totals();
            if (!wrote_header) {
                try writer.writeAll(messages.text(self.locale, .usage_origins));
                wrote_header = true;
            }
            try writer.print("- {s}", .{@tagName(origin)});
            if (aggregate.costComplete()) {
                try messages.format(writer, self.locale, .usage_model_tokens, .{
                    totals.total_tokens, estimatedPrefix(totals), totals.total_cost,
                });
            } else {
                try messages.format(writer, self.locale, .usage_origin_unknown, .{totals.total_tokens});
            }
        }
    }

    pub fn renderJson(self: UsageSnapshot, alloc: Allocator) ![]u8 {
        const report = self.report;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        try out.writer.writeAll("{\"kind\":\"usage\",\"schema_version\":1,\"period\":");
        try std.json.Stringify.value(report.scope.cliValue() orelse "session", .{}, &out.writer);
        if (report.history_turns) |turns| try out.writer.print(",\"history_turns\":{d}", .{turns});
        if (self.include_labels) {
            try out.writer.writeAll(",\"scope_label\":");
            try std.json.Stringify.value(messages.label(self.locale, report.scope.label()), .{}, &out.writer);
        }
        try out.writer.print(
            ",\"snapshot_time_ms\":{d},\"window_start_ms\":{d},\"coverage\":{{\"status\":",
            .{ report.snapshot_time_ms, report.window_start_ms },
        );
        try std.json.Stringify.value(@tagName(report.coverage), .{}, &out.writer);
        if (self.include_labels) {
            try out.writer.writeAll(",\"status_label\":");
            try std.json.Stringify.value(switch (report.coverage) {
                .not_started => messages.text(self.locale, .usage_coverage_not_started_label),
                .partial => messages.text(self.locale, .usage_coverage_partial_label),
                .full => messages.text(self.locale, .usage_coverage_full_label),
            }, .{}, &out.writer);
        }
        try out.writer.writeAll(",\"started_at_ms\":");
        if (report.coverage_started_at_ms) |started_at_ms| {
            try out.writer.print("{d}", .{started_at_ms});
        } else {
            try out.writer.writeAll("null");
        }
        try out.writer.print(
            ",\"full_window\":{}}},\"completeness\":",
            .{report.coverage == .full},
        );
        try std.json.Stringify.value(@tagName(report.completeness), .{}, &out.writer);
        if (self.include_labels) {
            try out.writer.writeAll(",\"completeness_label\":");
            try std.json.Stringify.value(switch (report.completeness) {
                .complete => messages.text(self.locale, .usage_completeness_complete_label),
                .pending => messages.text(self.locale, .usage_completeness_pending_label),
                .incomplete => messages.text(self.locale, .usage_completeness_incomplete_label),
            }, .{}, &out.writer);
        }
        try out.writer.writeAll(",\"totals\":");
        if (report.totals) |totals| {
            try writeUsageTotalsJson(&out.writer, totals, true);
        } else {
            try out.writer.writeAll("null");
        }
        try out.writer.writeAll(",\"models\":[");
        for (report.models, 0..) |model, index| {
            if (index > 0) try out.writer.writeByte(',');
            try out.writer.writeAll("{\"model\":");
            try std.json.Stringify.value(model.model, .{}, &out.writer);
            try out.writer.writeAll(",\"totals\":");
            try writeUsageTotalsJson(&out.writer, model.totals, true);
            try out.writer.writeByte('}');
        }
        try out.writer.writeByte(']');
        var wrote_origins = false;
        for ([_]usage_report.FeatureOrigin{ .architecture, .planner, .review, .retro, .dream, .comic }) |origin| {
            const aggregate = report.origins.get(origin);
            if (!aggregate.hasUsage()) continue;
            try out.writer.writeAll(if (wrote_origins) "," else ",\"origins\":[");
            try out.writer.print("{{\"origin\":\"{s}\",\"complete\":{},\"totals\":", .{ @tagName(origin), aggregate.costComplete() });
            try writeUsageTotalsJson(&out.writer, try aggregate.totals(), aggregate.costComplete());
            if (self.include_dashboard_details) try out.writer.print(",\"invocation_count\":{d},\"unbilled_count\":{d},\"incomplete\":{}", .{ aggregate.invocation_count, aggregate.unbilled_count, aggregate.incomplete });
            try out.writer.writeByte('}');
            wrote_origins = true;
        }
        if (wrote_origins) try out.writer.writeByte(']');
        if (self.include_dashboard_details and report.scope == .session) if (report.session_activity) |activity| {
            try out.writer.writeAll(",\"session_activity\":");
            try std.json.Stringify.value(activity, .{}, &out.writer);
        };
        try out.writer.writeByte('}');
        return try out.toOwnedSlice();
    }
};

test "UsageSnapshot preserves unknown usage and exact turn count in text and JSON" {
    const report: usage_report.Snapshot = .{
        .scope = .session,
        .snapshot_time_ms = 1000,
        .window_start_ms = 0,
        .coverage_started_at_ms = null,
        .coverage = .not_started,
        .completeness = .incomplete,
        .totals = null,
        .models = &.{},
        .history_turns = 7,
    };
    const snapshot: UsageSnapshot = .{ .report = &report };
    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 7), parsed.value.object.get("history_turns").?.integer);
    try std.testing.expectEqualStrings("usage", parsed.value.object.get("kind").?.string);
    try std.testing.expect(parsed.value.object.get("totals").? == .null);
    try std.testing.expectEqualStrings("incomplete", parsed.value.object.get("completeness").?.string);
    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    var buffer: [128]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&buffer);
    try messages.format(&expected, .en, .usage_session_turns, .{@as(u64, 7)});
    try std.testing.expect(std.mem.find(u8, text, expected.buffered()) != null);
}

/// `~` marks spend that includes catalog-price estimates.
fn estimatedPrefix(totals: usage_report.Totals) []const u8 {
    return if (totals.cost_estimated) "~" else "";
}

fn writeUsageTotalsJson(
    writer: *std.Io.Writer,
    totals: usage_report.Totals,
    cost_complete: bool,
) !void {
    try writer.print(
        "{{\"total_tokens\":{d},\"input_tokens\":{d},\"output_tokens\":{d},\"cache_read_tokens\":{d},\"cache_write_tokens\":{d},\"reasoning_tokens\":",
        .{
            totals.total_tokens,
            totals.input_tokens,
            totals.output_tokens,
            totals.cache_read_tokens,
            totals.cache_write_tokens,
        },
    );
    if (totals.reasoning_tokens) |reasoning| {
        try writer.print("{d}", .{reasoning});
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"request_count\":");
    if (totals.request_count) |requests| {
        try writer.print("{d}", .{requests});
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"spend\":");
    if (cost_complete) {
        try writer.print("{d}", .{totals.total_cost});
    } else {
        try writer.writeAll("null");
    }
    try writer.print(",\"spend_estimated\":{}}}", .{totals.cost_estimated});
}

/// Borrows an aggregated timing log. Text and JSON render the same values.
pub const DiagnosticsSnapshot = struct {
    locale: i18n.Locale = .en,
    session_id: ?[]const u8,
    path: []const u8,
    report: *const timing_report.Report,

    pub fn render(self: DiagnosticsSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: DiagnosticsSnapshot, alloc: Allocator) ![]u8 {
        const locale = self.locale;
        const report = self.report;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        const w = &out.writer;

        try w.writeAll(messages.text(locale, .diagnostics));
        try writeTerminalSafe(w, alloc, self.session_id orelse messages.text(locale, .unsaved_runs));
        try w.writeAll(messages.text(locale, .diagnostics_file));
        try writeTerminalSafe(w, alloc, self.path);
        try messages.format(w, locale, .diagnostics_spans, .{report.spans_read});
        if (report.skipped_lines > 0) try messages.format(w, locale, .diagnostics_skipped, .{report.skipped_lines});
        try w.writeAll(messages.text(locale, .diagnostics_wall));
        try writeDuration(w, report.turn_wall_ms);
        try w.writeByte('\n');
        if (report.spans_read == 0) return try out.toOwnedSlice();

        try w.writeAll(messages.text(locale, .diagnostics_by_span));
        for (report.spans) |total| {
            try w.print("{s:<18} {d:>7} ", .{ total.name, total.count });
            try writeDurationPadded(w, total.total_ms);
            try writeDurationPadded(w, total.p50_ms);
            try writeDurationPadded(w, total.max_ms);
            try writeShare(w, total.total_ms, report.turn_wall_ms);
            try w.writeByte('\n');
        }

        if (report.turns.len > 0) {
            try w.writeAll(messages.text(locale, .diagnostics_by_turn));
            for (report.turns) |turn| {
                try w.print("{d:>7}  ", .{turn.turn});
                const agent = turn.agent[0..@min(turn.agent.len, 12)];
                try writeTerminalSafe(w, alloc, agent);
                try w.splatByteAll(' ', 13 - agent.len);
                for ([_]u64{ turn.wall_ms, turn.model_ms, turn.rejected_ms, turn.tool_ms, turn.other_ms, turn.idle_ms }) |ms| {
                    try writeDurationPadded(w, ms);
                }
                try w.print("{d:>6} {d:>8}\n", .{ turn.steps, turn.rejected_actions });
            }
        }

        try w.writeAll(messages.text(locale, .diagnostics_slowest));
        for (report.slowest) |span| {
            try writeDurationPadded(w, span.ms);
            try messages.format(w, locale, .diagnostics_span, .{ span.span, span.turn, span.step });
            try writeTerminalSafe(w, alloc, span.agent);
            if (span.status.len > 0) {
                try w.writeAll(messages.text(locale, .status_suffix));
                try writeTerminalSafe(w, alloc, span.status);
            }
            try w.writeByte('\n');
        }
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: DiagnosticsSnapshot, alloc: Allocator) ![]u8 {
        const report = self.report;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        try std.json.Stringify.value(.{
            .kind = "diagnostics",
            .schema_version = 1,
            .session_id = self.session_id,
            .path = self.path,
            .spans_read = report.spans_read,
            .skipped_lines = report.skipped_lines,
            .turn_wall_ms = report.turn_wall_ms,
            .spans = report.spans,
            .turns = report.turns,
            .slowest = report.slowest,
        }, .{}, &out.writer);
        return try out.toOwnedSlice();
    }
};

fn writeDuration(writer: *std.Io.Writer, ms: u64) !void {
    if (ms < 1000) return writer.print("{d}ms", .{ms});
    if (ms < 60_000) return writer.print("{d}.{d}s", .{ ms / 1000, ms % 1000 / 100 });
    if (ms < 3_600_000) return writer.print("{d}m{d:0>2}s", .{ ms / 60_000, ms % 60_000 / 1000 });
    return writer.print("{d}h{d:0>2}m", .{ ms / 3_600_000, ms % 3_600_000 / 60_000 });
}

fn writeDurationPadded(writer: *std.Io.Writer, ms: u64) !void {
    var buf: [24]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&buf);
    try writeDuration(&fixed, ms);
    try writer.print("{s:>10} ", .{fixed.buffered()});
}

fn writeShare(writer: *std.Io.Writer, part_ms: u64, whole_ms: u64) !void {
    if (whole_ms == 0) return writer.writeAll("    -");
    const tenths = part_ms * 1000 / whole_ms;
    try writer.print("{d:>3}.{d}%", .{ tenths / 10, tenths % 10 });
}

pub fn workspaceErrorMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidWorkspaceArgs => null,
        error.InvalidPath => "path is invalid",
        error.PathNotFound => "directory does not exist",
        error.NotDirectory => "path is not a directory",
        error.UnknownAdditionalDirectory => "directory is not configured as an additional workspace",
        error.PrimaryDirectory => "the primary workspace cannot be added or removed",
        error.TooManyDirectories => "additional directory limit reached",
        error.HomeNotSet => "HOME is not set",
        error.SettingsStoreUnavailable => "settings are unavailable",
        error.DurablePathUnsafe, error.PrivateStatePermissionsUnsupported => "settings path is unsafe",
        else => "workspace update failed",
    };
}

/// Text-only counterpart; command-failure JSON uses workspaceErrorMessage.
pub fn workspaceErrorMessageLocalized(err: anyerror, locale: i18n.Locale) ?[]const u8 {
    return messages.label(locale, workspaceErrorMessage(err) orelse return null);
}

fn usageDate(buf: *[24]u8, locale: i18n.Locale, timestamp_ms: i64) []const u8 {
    if (locale == .en) return usage_report.formatUtcDate(buf, timestamp_ms);
    if (timestamp_ms < 0) return messages.text(locale, .label_unknown_capital);
    const seconds: u64 = @intCast(@divFloor(timestamp_ms, std.time.ms_per_s));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return messages.bufPrint(buf, locale, .usage_date, .{ year_day.year, month_day.month.numeric(), month_day.day_index + 1 }) catch messages.text(locale, .label_unknown_capital);
}

pub const WorkspaceSnapshot = struct {
    locale: i18n.Locale = .en,
    primary_directory: []const u8,
    saved_suppressed: bool,
    additional_directories: []const workspace_access.Entry,
    mutation: ?workspace_commands.Mutation = null,

    pub fn fromAccess(primary_directory: []const u8, access: *const workspace_access.WorkspaceAccess) WorkspaceSnapshot {
        return .{
            .primary_directory = primary_directory,
            .saved_suppressed = access.saved_suppressed,
            .additional_directories = access.entries,
        };
    }

    pub fn render(self: WorkspaceSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: WorkspaceSnapshot, alloc: Allocator) ![]u8 {
        return renderOwned(alloc, try self.semanticInteractiveBody(alloc), self.locale);
    }

    /// The text rows on a fresh line below the notice label.
    pub fn renderInteractiveBody(self: WorkspaceSnapshot, alloc: Allocator) ![]u8 {
        return renderRowBlock(alloc, try self.semanticInteractiveBody(alloc), self.locale);
    }

    /// Owned aligned rows; paths stay terminal-safe literal data in every locale.
    pub fn semanticInteractiveBody(self: WorkspaceSnapshot, alloc: Allocator) !LocalizedText {
        var rows: SemanticRowsBuilder = .{ .alloc = alloc };
        defer rows.deinit();
        if (self.mutation) |mutation| {
            const change = try rows.row(localized_text.text(.output, "row_change"));
            try change.label(mutation.action);
            if (mutation.path) |path| {
                try change.literal("  ");
                try change.terminalSafe(path);
            }
            try (try rows.row(localized_text.text(.output, "row_saved_settings"))).text(changedLabel(mutation.saved_changed));
            try (try rows.row(localized_text.text(.output, "row_this_session"))).text(changedLabel(mutation.runtime_changed));
            if (mutation.launch_flag_can_restore) {
                try (try rows.row(localized_text.text(.output, "row_warning"))).text(localized_text.text(.output, "workspace_warning"));
            }
            try rows.gap();
        }
        try (try rows.row(localized_text.text(.output, "row_primary_directory"))).terminalSafe(self.primary_directory);
        if (self.saved_suppressed) {
            try (try rows.row(localized_text.text(.output, "row_saved_directories"))).text(localized_text.text(.output, "value_saved_directories_skipped"));
        }
        const directories_label = localized_text.text(.output, "row_additional_directories");
        if (self.additional_directories.len == 0) {
            try (try rows.row(directories_label)).text(localized_text.text(.output, "label_none"));
        }
        for (self.additional_directories, 0..) |entry, index| {
            const line = if (index == 0) try rows.row(directories_label) else try rows.continuation();
            try line.terminalSafe(entry.path);
            if (entry.saved) {
                try line.literal("  ");
                try line.text(localized_text.text(.output, "workspace_source_saved"));
            }
            if (entry.command_line) {
                try line.literal("  ");
                try line.text(localized_text.text(.output, "workspace_source_command_line"));
            }
            try line.literal("  ");
            try line.text(localized_text.text(.output, if (!entry.available)
                "workspace_state_unavailable"
            else if (entry.active)
                "workspace_state_active"
            else
                "workspace_state_inactive"));
        }
        return rows.finish();
    }

    pub fn renderJson(self: WorkspaceSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        const action = if (self.mutation) |mutation| mutation.action else "list";
        const changed = if (self.mutation) |mutation| mutation.saved_changed or mutation.runtime_changed else false;
        try out.writer.writeAll("{\"kind\":\"workspace\",\"action\":");
        try std.json.Stringify.value(action, .{}, &out.writer);
        try out.writer.print(",\"changed\":{}", .{changed});
        try out.writer.writeAll(",\"primary_directory\":");
        try std.json.Stringify.value(self.primary_directory, .{}, &out.writer);
        try out.writer.print(",\"saved_suppressed\":{},\"limit\":{d}", .{ self.saved_suppressed, workspace_access.max_additional_directories });
        if (self.mutation) |mutation| {
            if (mutation.path) |path| {
                try out.writer.writeAll(",\"path\":");
                try std.json.Stringify.value(path, .{}, &out.writer);
            }
            try out.writer.print(",\"saved_changed\":{},\"runtime_changed\":{},\"launch_flag_can_restore\":{}", .{
                mutation.saved_changed,
                mutation.runtime_changed,
                mutation.launch_flag_can_restore,
            });
        }
        try out.writer.writeAll(",\"additional_directories\":[");
        for (self.additional_directories, 0..) |entry, index| {
            if (index > 0) try out.writer.writeByte(',');
            try out.writer.writeAll("{\"path\":");
            try std.json.Stringify.value(entry.path, .{}, &out.writer);
            try out.writer.print(",\"saved\":{},\"command_line\":{},\"available\":{},\"active\":{}}}", .{
                entry.saved,
                entry.command_line,
                entry.available,
                entry.active,
            });
        }
        try out.writer.writeAll("]}");
        return try out.toOwnedSlice();
    }
};

fn writeTerminalSafe(writer: *std.Io.Writer, alloc: Allocator, raw: []const u8) !void {
    var encoded = try text_utils.encodeTerminalSafe(alloc, raw, std.math.maxInt(usize));
    defer encoded.deinit(alloc);
    try writer.writeAll(encoded.bytes);
}

pub const McpLocalSnapshot = struct {
    locale: i18n.Locale = .en,
    servers: []const mcp_health.ConfiguredServerSnapshot = &.{},
    configuration_issues: []const mcp_health.ConfigurationIssue = &.{},
    /// Borrowed text-only diagnostics, in configuration_issues order and in locale.
    /// Producers retain canonical English messages for JSON independently.
    localized_configuration_issues: []const []const u8 = &.{},
    inspection_error: ?[]const u8 = null,

    /// Adds an `MCP` group: totals, one row per configured server, then issues.
    /// Issue details are pre-rendered strings, so `locale` (the producer's
    /// presentation locale) selects the localized copy when one matches.
    fn addSemanticRows(self: McpLocalSnapshot, rows: *SemanticRowsBuilder, locale: i18n.Locale) !void {
        try rows.gap();
        try (try rows.row(localized_text.text(.output, "row_mcp"))).message(.output, "mcp_summary", .{ self.servers.len, self.configuration_issues.len });
        for (self.servers) |server| {
            const line = try rows.continuation();
            try line.terminalSafe(server.configured_name);
            try line.literal("  ");
            try line.label(@tagName(server.source));
            try line.literal("  ");
            try line.label(@tagName(server.scope));
            if (server.workspace_admission) |admission| {
                try line.literal("  ");
                try line.label(@tagName(admission));
            }
            try line.literal("  ");
            try line.literal(@tagName(server.transport));
        }
        for (self.configuration_issues, 0..) |issue, index| {
            const detail = if (locale != .en and self.locale == locale and self.localized_configuration_issues.len == self.configuration_issues.len)
                self.localized_configuration_issues[index]
            else
                issue.message;
            try (try rows.continuation()).terminalSafe(detail);
        }
        if (self.inspection_error) |error_name| {
            try (try rows.continuation()).message(.output, "mcp_inspection_failed", .{error_name});
        }
    }

    fn writeJson(self: McpLocalSnapshot, writer: *std.Io.Writer) !void {
        try writer.writeAll("{\"connection_check\":\"not_checked\",\"servers\":[");
        for (self.servers, 0..) |server, index| {
            if (index > 0) try writer.writeByte(',');
            try std.json.Stringify.value(.{
                .name = server.configured_name,
                .source = server.source,
                .scope = server.scope,
                .admission = server.workspace_admission,
                .required = server.required,
                .transport = server.transport,
                .connection = "not_checked",
                .authentication = "not_checked",
            }, .{}, writer);
        }
        try writer.writeAll("],\"configuration_issues\":[");
        for (self.configuration_issues, 0..) |issue, index| {
            if (index > 0) try writer.writeByte(',');
            try std.json.Stringify.value(issue.message, .{}, writer);
        }
        try writer.writeAll("],\"inspection_error\":");
        if (self.inspection_error) |error_name| {
            try std.json.Stringify.value(error_name, .{}, writer);
        } else {
            try writer.writeAll("null");
        }
        try writer.writeByte('}');
    }
};

pub const ComputerStatusSnapshot = struct {
    locale: i18n.Locale = .en,
    snapshot: computer_status.Snapshot,

    pub fn render(self: ComputerStatusSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderJson(self: ComputerStatusSnapshot, alloc: Allocator) ![]u8 {
        const snapshot = self.snapshot;
        return std.json.Stringify.valueAlloc(alloc, .{
            .kind = switch (snapshot.operation) {
                .status => "computer_status",
                .machines => "computer_machines",
            },
            .changed_machine = snapshot.changed_machine,
            .computer_use = snapshot.computer_use,
            .computer_virtual_desktop = snapshot.computer_virtual_desktop,
            .probed = snapshot.probed,
            .machines = snapshot.machines,
        }, .{});
    }

    /// The text rows on a fresh line below the notice label.
    pub fn renderInteractiveBody(self: ComputerStatusSnapshot, alloc: Allocator) ![]u8 {
        return renderRowBlock(alloc, try self.semanticInteractiveBody(alloc), self.locale);
    }

    pub fn renderText(self: ComputerStatusSnapshot, alloc: Allocator) ![]u8 {
        return renderOwned(alloc, try self.semanticInteractiveBody(alloc), self.locale);
    }

    /// Owned aligned rows. Strings stay literal data, terminal-encoded where supplied.
    pub fn semanticInteractiveBody(self: ComputerStatusSnapshot, alloc: Allocator) !LocalizedText {
        const snapshot = self.snapshot;
        var rows: SemanticRowsBuilder = .{ .alloc = alloc };
        defer rows.deinit();
        try (try rows.row(localized_text.text(.output, "row_computer_use"))).text(onOff(snapshot.computer_use));
        try (try rows.row(localized_text.text(.output, "row_virtual_desktop"))).text(onOff(snapshot.computer_virtual_desktop));
        try rows.gap();
        if (snapshot.machines.len == 0) try (try rows.row(localized_text.text(.output, "row_machines"))).text(localized_text.text(.output, "computer_no_machines"));
        for (snapshot.machines, 0..) |machine, index| {
            const w = if (index == 0) try rows.row(localized_text.text(.output, "row_machines")) else try rows.continuation();
            try w.literal(machine.name);
            try w.literal("  ");
            if (machine.online) |online| {
                try w.text(localized_text.text(.output, if (online) "computer_online" else "computer_offline"));
            } else try w.label("unknown");
            try w.literal("  ");
            try w.terminalSafe(machine.platform);
            try w.literal("  ");
            try w.literal(machine.machine_id);
            try writeUnixDate(w, "computer_paired_at", machine.paired_at);
            if (machine.last_seen) |seen| try writeUnixDate(w, "computer_seen_at", seen);
            if (machine.revoked == true) try w.text(localized_text.text(.output, "computer_revoked"));
            if (machine.probe_error) |err| try (try rows.continuation()).message(.output, "computer_probe_error", .{err});
            const hello = machine.hello orelse continue;
            const desktop: computer_protocol.DesktopMode = machine.desktop orelse hello.desktop orelse .real;
            const agent = try rows.continuation();
            try agent.literal("  ");
            try agent.text(localized_text.text(.output, if (desktop == .virtual) "computer_desktop_virtual" else "computer_desktop_real"));
            if (hello.capabilities.tree) try agent.text(localized_text.text(.output, "computer_tree"));
            if (hello.capabilities.element_actions) try agent.text(localized_text.text(.output, "computer_element_actions"));
            var helper_version = try text_utils.encodeTerminalSafe(alloc, hello.helper_version, std.math.maxInt(usize));
            defer helper_version.deinit(alloc);
            var session = try text_utils.encodeTerminalSafe(alloc, hello.session, std.math.maxInt(usize));
            defer session.deinit(alloc);
            try (try rows.continuation()).message(.output, "computer_agent", .{ helper_version.bytes, hello.protocol, session.bytes });
            try (try rows.continuation()).message(.output, "computer_permissions", .{
                labelText(@tagName(hello.permissions.screen_capture)),
                labelText(@tagName(hello.permissions.input)),
                labelText(@tagName(hello.permissions.accessibility)),
            });
            for (hello.displays) |display| {
                const display_row = try rows.continuation();
                // Arguments are f64; this keeps the f32 scale's shortest decimal form.
                var scale_buf: [32]u8 = undefined;
                const scale = try std.fmt.parseFloat(f64, try std.fmt.bufPrint(&scale_buf, "{d}", .{display.scale}));
                try display_row.message(.output, "computer_display", .{
                    display.id, display.frame.width, display.frame.height, display.frame.x, display.frame.y, scale,
                });
                if (display.primary) try display_row.text(localized_text.text(.output, "computer_display_primary"));
            }
        }
        return rows.finish();
    }
};

fn onOff(enabled: bool) LocalizedText {
    return localized_text.text(.output, if (enabled) "value_on" else "value_off");
}

fn changedLabel(changed: bool) LocalizedText {
    return localized_text.text(.output, if (changed) "value_changed" else "value_unchanged");
}

/// Appends a UTC calendar date for Unix seconds through a `{d}-{d}-{d}` message.
fn writeUnixDate(out: *SemanticTextBuilder, comptime id: []const u8, unix_seconds: i64) !void {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(unix_seconds, 0)) };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    try out.message(.output, id, .{ year_day.year, month_day.month.numeric(), @as(u8, month_day.day_index) + 1 });
}

pub const StatusSnapshot = struct {
    locale: i18n.Locale = .en,
    model: []const u8,
    provider_endpoint: ?[]const u8 = null,
    provider: model_provider.ProviderId = .unselected,
    version: []const u8 = "",
    auth: auth_runtime.StatusSnapshot = .{},
    /// Configured provider ids whose credential currently resolves (auth
    /// `none`, or a non-empty env slot). Emitted only once a provider is selected.
    connected_providers: []const []const u8 = &.{},
    auth_help: ?[]const u8 = null,
    mcp: ?McpLocalSnapshot = null,
    mcp_config_error: ?[]const u8 = null,
    mcp_config_warning: ?mcp_contract.ProfileConfigWarning = null,
    permission_mode: types.PermissionMode,
    workspace_root: []const u8,
    history_turns: usize,
    session_permission_grants: usize,
    agent_step_limit: usize,

    pub fn render(self: StatusSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: StatusSnapshot, alloc: Allocator) ![]u8 {
        return renderOwned(alloc, try self.semanticInteractiveBody(alloc), self.locale);
    }

    /// The text rows on a fresh line below the notice label.
    pub fn renderInteractiveBody(self: StatusSnapshot, alloc: Allocator) ![]u8 {
        return renderRowBlock(alloc, try self.semanticInteractiveBody(alloc), self.locale);
    }

    /// Groups: model and credentials, then session scope, then MCP and build.
    /// Zero turns, zero grants, and the unlimited (0) step limit are omitted.
    pub fn semanticInteractiveBody(self: StatusSnapshot, alloc: Allocator) !LocalizedText {
        var rows: SemanticRowsBuilder = .{ .alloc = alloc };
        defer rows.deinit();
        const model = try rows.row(localized_text.text(.output, "row_model"));
        if (self.model.len > 0) try model.terminalSafe(self.model) else try model.text(localized_text.text(.output, "label_none"));
        if (self.provider.isSelected() or self.provider_endpoint != null) {
            const provider = try rows.row(localized_text.text(.output, "row_provider"));
            if (self.provider.isSelected()) try provider.literal(self.provider.label());
            if (self.provider_endpoint) |endpoint| {
                if (self.provider.isSelected()) try provider.literal("  ");
                try provider.terminalSafe(endpoint);
            }
        }
        try (try rows.row(localized_text.text(.output, "row_auth"))).label(self.auth.activeSourceLabel());
        if (self.provider.isSelected()) {
            const connected = try rows.row(localized_text.text(.output, "row_connected"));
            if (self.connected_providers.len == 0) try connected.text(localized_text.text(.output, "label_none"));
            for (self.connected_providers, 0..) |provider, index| {
                if (index != 0) try connected.literal(", ");
                try connected.literal(provider);
            }
        }
        if (self.auth_help) |help| try (try rows.row(localized_text.text(.output, "row_auth_help"))).label(help);
        try rows.gap();
        const permission_row = try rows.row(localized_text.text(.output, "row_permissions"));
        try permission_row.text(permissionModeText(self.permission_mode));
        if (self.session_permission_grants > 0) {
            try permission_row.message(.output, "status_session_grants", .{self.session_permission_grants});
        }
        try (try rows.row(localized_text.text(.output, "row_workspace"))).terminalSafe(self.workspace_root);
        if (self.history_turns > 0) try (try rows.row(localized_text.text(.output, "row_turns"))).print("{d}", .{self.history_turns});
        if (self.agent_step_limit > 0) try (try rows.row(localized_text.text(.output, "row_step_limit"))).print("{d}", .{self.agent_step_limit});
        try rows.gap();
        if (self.mcp_config_error) |error_name| try (try rows.row(localized_text.text(.output, "row_mcp_config"))).literal(error_name);
        if (self.mcp_config_warning) |warning| {
            const line = try rows.row(localized_text.text(.output, "row_mcp_config"));
            try line.label(@tagName(warning.cause));
            if (warning.key()) |key| {
                var encoded = try text_utils.encodeTerminalSafe(alloc, key, std.math.maxInt(usize));
                defer encoded.deinit(alloc);
                try line.message(.output, "mcp_warning_key", .{encoded.bytes});
            }
            if (warning.additional_matches > 0) try line.message(.output, "mcp_warning_matches", .{warning.additional_matches});
        }
        if (self.mcp) |mcp| try mcp.addSemanticRows(&rows, self.locale);
        try rows.gap();
        if (self.version.len > 0) try (try rows.row(localized_text.text(.output, "row_version"))).literal(self.version);
        return rows.finish();
    }

    pub fn renderJson(self: StatusSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        try self.writeJson(&out.writer);
        return try out.toOwnedSlice();
    }

    pub fn writeJson(self: StatusSnapshot, writer: *std.Io.Writer) !void {
        try writer.writeAll("{\"kind\":\"status\",\"model\":");
        try std.json.Stringify.value(self.model, .{}, writer);
        if (self.provider.isSelected()) {
            try writer.writeAll(",\"model_source\":");
            try std.json.Stringify.value(self.provider.label(), .{}, writer);
        }
        if (self.provider_endpoint) |endpoint| {
            try writer.writeAll(",\"provider_endpoint\":");
            try std.json.Stringify.value(endpoint, .{}, writer);
        }
        try writer.writeAll(",\"version\":");
        try std.json.Stringify.value(self.version, .{}, writer);
        if (self.mcp_config_error) |error_name| {
            try writer.writeAll(",\"mcp_config_error\":");
            try std.json.Stringify.value(error_name, .{}, writer);
        }
        if (self.mcp_config_warning) |warning| {
            try writer.writeAll(",\"mcp_config_warning\":{\"cause\":");
            try std.json.Stringify.value(@tagName(warning.cause), .{}, writer);
            try writer.writeAll(",\"key\":");
            if (warning.key()) |key| {
                try std.json.Stringify.value(key, .{}, writer);
            } else {
                try writer.writeAll("null");
            }
            try writer.print(
                ",\"additional_matches\":{d}}}",
                .{warning.additional_matches},
            );
        }
        try writer.writeAll(",\"auth\":");
        try std.json.Stringify.value(self.auth.activeSourceLabel(), .{}, writer);
        if (self.provider.isSelected()) {
            try writer.writeAll(",\"connected_providers\":");
            try std.json.Stringify.value(self.connected_providers, .{}, writer);
        }
        if (self.auth_help) |help| {
            try writer.writeAll(",\"auth_help\":");
            try std.json.Stringify.value(help, .{}, writer);
        }
        try writer.writeAll(",\"permission_mode\":");
        try std.json.Stringify.value(permissions.permissionModeLabel(self.permission_mode), .{}, writer);
        try writer.writeAll(",\"workspace\":");
        try std.json.Stringify.value(self.workspace_root, .{}, writer);
        try writer.print(",\"history_turns\":{d}", .{self.history_turns});
        try writer.print(",\"session_permission_grants\":{d}", .{self.session_permission_grants});
        try writer.print(",\"agent_step_limit\":{d}", .{self.agent_step_limit});
        if (self.mcp) |mcp| {
            try writer.writeAll(",\"mcp\":");
            try mcp.writeJson(writer);
        }
        try writer.writeByte('}');
    }
};

pub const PermissionsSnapshot = struct {
    locale: i18n.Locale = .en,
    workspace_root: []const u8,
    mode: types.PermissionMode,
    full_access_acknowledged: bool = false,
    grants: []const types.PermissionGrant,
    rules: types.PermissionRuleSet = .{},
    runtime_grants_available: bool = true,
    saved_rules: ?session_permission_state.State = null,
    rules_view: ?[]const u8 = null,
    user_shadowed_by_local: bool = false,
    include_command_usage: bool = false,

    pub fn render(self: PermissionsSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: PermissionsSnapshot, alloc: Allocator) ![]u8 {
        return renderOwned(alloc, try self.semanticInteractiveBody(alloc), self.locale);
    }

    /// The text rows on a fresh line below the notice label.
    pub fn renderInteractiveBody(self: PermissionsSnapshot, alloc: Allocator) ![]u8 {
        return renderRowBlock(alloc, try self.semanticInteractiveBody(alloc), self.locale);
    }

    /// Owned aligned rows; rule actions and modes stay semantic while patterns
    /// and targets stay literal. The command usage, when requested, follows
    /// the rows. Saved-session rules are a separate notice, as on main.
    pub fn semanticInteractiveBody(self: PermissionsSnapshot, alloc: Allocator) !LocalizedText {
        const body = try self.semanticRows(alloc);
        if (!self.include_command_usage) return body;
        var out: SemanticTextBuilder = .{ .alloc = alloc };
        defer out.deinit();
        try out.append(body);
        try out.literal("\n");
        try out.text(localized_text.text(.app_commands, "permissions_usage"));
        return out.finish();
    }

    /// The saved-session rules notice body, or null without saved rules.
    pub fn renderSavedRulesInteractiveBody(self: PermissionsSnapshot, alloc: Allocator) !?[]u8 {
        const saved = self.saved_rules orelse return null;
        var rows: SemanticRowsBuilder = .{ .alloc = alloc };
        defer rows.deinit();
        const saved_label = localized_text.text(.app_commands, "permission_rules_label");
        if (saved.rules.items.len == 0) try (try rows.row(saved_label)).text(localized_text.text(.app_commands, "permission_rules_none"));
        for (saved.rules.items, 0..) |rule, index| {
            var identity = try text_utils.encodeTerminalSafe(alloc, rule.display_identity, session_permission_state.max_display_identity_bytes);
            defer identity.deinit(alloc);
            const line = if (index == 0) try rows.row(saved_label) else try rows.continuation();
            try line.print("{d}  {s}  {s}", .{ rule.id.value, @tagName(rule.decision), identity.bytes });
        }
        return try renderRowBlock(alloc, try rows.finish(), self.locale);
    }

    fn semanticRows(self: PermissionsSnapshot, alloc: Allocator) !LocalizedText {
        var rows: SemanticRowsBuilder = .{ .alloc = alloc };
        defer rows.deinit();
        try (try rows.row(localized_text.text(.output, "row_mode"))).text(permissionModeText(self.mode));
        const rules_label = localized_text.text(.output, "row_configured_rules");
        if (self.rules.rules.len == 0) try (try rows.row(rules_label)).text(localized_text.text(.output, "label_none"));
        for (self.rules.rules, 0..) |rule, index| {
            const line = if (index == 0) try rows.row(rules_label) else try rows.continuation();
            try line.label(@tagName(rule.action));
            try line.literal("  ");
            try line.terminalSafe(rule.permission);
            try line.literal("  ");
            try line.terminalSafe(rule.pattern);
        }
        const grants_label = localized_text.text(.output, "row_session_grants");
        if (self.grants.len == 0) try (try rows.row(grants_label)).text(localized_text.text(.output, "label_none"));
        for (self.grants, 0..) |grant, index| {
            const display_target = try displayGrantTarget(alloc, self.workspace_root, grant);
            defer mem_utils.free(alloc, display_target);
            const line = if (index == 0) try rows.row(grants_label) else try rows.continuation();
            try line.terminalSafe(grant.tool_name);
            try line.literal("  ");
            try line.terminalSafe(display_target);
        }
        return rows.finish();
    }

    pub fn renderJson(self: PermissionsSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        try out.writer.writeAll("{\"kind\":\"permissions\",\"mode\":");
        try std.json.Stringify.value(permissions.permissionModeLabel(self.mode), .{}, &out.writer);
        try out.writer.print(",\"full_access_acknowledged\":{}", .{self.full_access_acknowledged});
        try out.writer.print(",\"grant_count\":{d}", .{self.grants.len});
        try out.writer.writeAll(",\"grant_scope\":\"session\"");
        try out.writer.print(",\"runtime_grants_available\":{}", .{self.runtime_grants_available});
        try out.writer.writeAll(",\"rules_scope\":\"persistent_config\",\"rules\":");
        try writePermissionRulesJson(&out.writer, self.rules);
        if (self.rules_view) |view| {
            try out.writer.writeAll(",\"rules_view\":");
            try std.json.Stringify.value(view, .{}, &out.writer);
            try out.writer.print(",\"user_shadowed_by_local\":{}", .{self.user_shadowed_by_local});
        }
        if (self.saved_rules) |saved| {
            try out.writer.writeAll(",\"saved_rules\":[");
            for (saved.rules.items, 0..) |rule, index| {
                if (index != 0) try out.writer.writeByte(',');
                var identity = try text_utils.encodeTerminalSafe(alloc, rule.display_identity, session_permission_state.max_display_identity_bytes);
                defer identity.deinit(alloc);
                try std.json.Stringify.value(.{
                    .id = rule.id.value,
                    .decision = @tagName(rule.decision),
                    .display_identity = identity.bytes,
                    .generation = rule.generation,
                }, .{}, &out.writer);
            }
            try out.writer.writeByte(']');
        }
        try out.writer.writeAll(",\"grants\":[");

        for (self.grants, 0..) |grant, i| {
            if (i > 0) try out.writer.writeByte(',');

            const display_target = try displayGrantTarget(alloc, self.workspace_root, grant);
            defer mem_utils.free(alloc, display_target);

            try out.writer.writeAll("{\"tool_name\":");
            try std.json.Stringify.value(grant.tool_name, .{}, &out.writer);
            try out.writer.writeAll(",\"target_path\":");
            try std.json.Stringify.value(grant.target_path, .{}, &out.writer);
            try out.writer.writeAll(",\"display_target\":");
            try std.json.Stringify.value(display_target, .{}, &out.writer);
            try out.writer.writeByte('}');
        }

        try out.writer.writeAll("]}");
        return try out.toOwnedSlice();
    }
};

pub const ModelListSnapshot = struct {
    locale: i18n.Locale = .en,
    ids: []const []const u8,
    /// Capability details parallel to `ids`, or empty when unavailable.
    details: []const model_catalog.ModelCatalogEntry = &.{},
    /// Actual configured-provider ids parallel to `ids`, when several
    /// provider catalogs are projected together. This is not inferred from ids.
    sources: []const []const u8 = &.{},
    provider: model_provider.ProviderId = .unselected,
    limit: ?usize = null,
    private_models_hidden: bool = false,
    public_only_reason: ?credentials.CatalogPublicOnlyReason = null,
    /// How the active provider's catalog was fetched; null when unknown.
    access_level: ?model_catalog.AccessLevel = null,
    credential_source: ?credentials.Source = null,
    /// True while background active or peer catalog loads are still in flight.
    loading: bool = false,

    pub fn render(self: ModelListSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: ModelListSnapshot, alloc: Allocator) ![]u8 {
        const locale = self.locale;
        if (self.ids.len == 0) {
            const provider_name = self.emptyCatalogProviderName();
            if (self.catalogExplanation()) |explanation| {
                return messages.allocPrint(alloc, locale, .models_empty_explained, .{ provider_name, explanation });
            }
            return messages.allocPrint(alloc, locale, .models_empty, .{provider_name});
        }

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        try messages.format(&out.writer, locale, .models_count, .{self.ids.len});

        const shown = self.shownCount();
        for (self.ids[0..shown], 0..) |id, index| {
            if (self.provider.isSelected()) {
                try out.writer.print(" - {s}  {s}", .{ id, self.provider.label() });
            } else {
                try out.writer.print(" - {s}", .{id});
            }
            try self.writeDetailSuffix(&out.writer, index);
            try out.writer.writeByte('\n');
        }
        if (self.ids.len > shown) {
            try messages.format(&out.writer, locale, .models_more, .{self.ids.len - shown});
        }
        if (self.catalogExplanation()) |explanation| try messages.format(&out.writer, locale, .models_explanation, .{explanation});

        return try out.toOwnedSlice();
    }

    pub fn renderInteractiveBody(self: ModelListSnapshot, alloc: Allocator) ![]u8 {
        const locale = self.locale;
        if (self.ids.len == 0) {
            const provider_name = self.emptyCatalogProviderName();
            if (self.catalogExplanation()) |explanation| {
                return messages.allocPrint(alloc, locale, .models_empty_body_explained, .{ provider_name, explanation });
            }
            return messages.allocPrint(alloc, locale, .models_empty_body, .{provider_name});
        }

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        try messages.format(&out.writer, locale, .models_count_body, .{self.ids.len});
        const shown = self.shownCount();
        for (self.ids[0..shown], 0..) |id, index| {
            if (self.provider.isSelected()) {
                try out.writer.print("\n - {s}  {s}", .{ id, self.provider.label() });
            } else {
                try out.writer.print("\n - {s}", .{id});
            }
            try self.writeDetailSuffix(&out.writer, index);
        }
        if (self.ids.len > shown) try messages.format(&out.writer, locale, .models_more_body, .{self.ids.len - shown});
        if (self.catalogExplanation()) |explanation| try out.writer.print("\n{s}", .{explanation});
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: ModelListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        const shown = self.shownCount();
        try out.writer.print(
            "{{\"kind\":\"models\",\"count\":{d},\"shown_count\":{d},\"more_count\":{d},\"private_models_hidden\":{},",
            .{ self.ids.len, shown, self.ids.len - shown, self.private_models_hidden },
        );
        if (self.access_level) |level| try out.writer.print("\"access_level\":\"{s}\",", .{@tagName(level)});
        if (self.credential_source) |source| try out.writer.print("\"credential_source\":\"{s}\",", .{@tagName(source)});
        if (self.loading) try out.writer.writeAll("\"loading\":true,");
        try out.writer.writeAll("\"ids\":[");
        for (self.ids[0..shown], 0..) |id, i| {
            if (i > 0) try out.writer.writeByte(',');
            try std.json.Stringify.value(id, .{}, &out.writer);
        }
        if (self.provider.isSelected() or (self.sources.len == self.ids.len and self.ids.len != 0)) {
            try out.writer.writeAll("],\"models\":[");
            for (self.ids[0..shown], 0..) |id, i| {
                if (i > 0) try out.writer.writeByte(',');
                try out.writer.writeAll("{\"id\":");
                try std.json.Stringify.value(id, .{}, &out.writer);
                try out.writer.writeAll(",\"source\":");
                try std.json.Stringify.value(if (self.sources.len == self.ids.len) self.sources[i] else self.provider.label(), .{}, &out.writer);
                if (self.detail(i)) |entry| {
                    if (entry.context_window != 0) try out.writer.print(",\"context_window\":{d}", .{entry.context_window});
                    if (entry.max_tokens != 0) try out.writer.print(",\"max_output_tokens\":{d}", .{entry.max_tokens});
                    try out.writer.writeAll(",\"reasoning_efforts\":[");
                    for (entry.reasoning_efforts.items, 0..) |*effort, effort_index| {
                        if (effort_index > 0) try out.writer.writeByte(',');
                        try std.json.Stringify.value(effort.label(), .{}, &out.writer);
                    }
                    try out.writer.writeByte(']');
                    if (entry.fast_mode_known) {
                        const capabilities = model_capabilities.resolveCapabilities(id, model_catalog_metadata.fromCatalogEntry(entry.*));
                        try out.writer.print(",\"fast_supported\":{}", .{capabilities.supports_fast_mode});
                    }
                }
                try out.writer.writeByte('}');
            }
        }
        try out.writer.writeAll("]}");
        return try out.toOwnedSlice();
    }

    fn shownCount(self: ModelListSnapshot) usize {
        return if (self.limit) |value| @min(self.ids.len, value) else self.ids.len;
    }

    fn detail(self: ModelListSnapshot, index: usize) ?*const model_catalog.ModelCatalogEntry {
        if (self.details.len != self.ids.len) return null;
        return &self.details[index];
    }

    /// `  1.05M context  128K max output  efforts none low high`; unknown
    /// fields are omitted.
    fn writeDetailSuffix(self: ModelListSnapshot, writer: *std.Io.Writer, index: usize) !void {
        const locale = self.locale;
        const entry = self.detail(index) orelse return;
        if (entry.context_window != 0) {
            try writer.writeAll("  ");
            try writeTokenCount(writer, entry.context_window);
            try writer.writeAll(messages.text(locale, .model_context));
        }
        if (entry.max_tokens != 0) {
            try writer.writeAll("  ");
            try writeTokenCount(writer, entry.max_tokens);
            try writer.writeAll(messages.text(locale, .model_output));
        }
        if (entry.reasoning_efforts.items.len != 0) {
            try writer.writeAll(messages.text(locale, .model_efforts));
            for (entry.reasoning_efforts.items) |*effort| try writer.print(" {s}", .{effort.label()});
        }
    }

    fn emptyCatalogProviderName(self: *const ModelListSnapshot) []const u8 {
        const locale = self.locale;
        return if (self.provider.isSelected()) self.provider.label() else messages.text(locale, .label_provider);
    }

    fn catalogExplanation(self: ModelListSnapshot) ?[]const u8 {
        const locale = self.locale;
        if (self.provider.isSelected()) return messages.text(locale, .models_configured);
        if (!self.private_models_hidden) return null;
        const reason = self.public_only_reason orelse return messages.text(locale, .models_public);
        return switch (reason) {
            .no_credential => messages.text(locale, .models_no_credential),
            .credential_refresh_failed => messages.text(locale, .models_refresh_failed),
            .authenticated_credential_rejected => messages.text(locale, .models_rejected),
        };
    }
};

test "model list JSON preserves known Fast support and omits unknown metadata" {
    const ids = [_][]const u8{ "enabled", "disabled", "unknown" };
    const details = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast(ids[0]), .model_type = @constCast("language"), .supports_fast_mode = true, .fast_mode_known = true },
        .{ .id = @constCast(ids[1]), .model_type = @constCast("language"), .supports_fast_mode = false, .fast_mode_known = true },
        .{ .id = @constCast(ids[2]), .model_type = @constCast("language") },
    };
    const snapshot: ModelListSnapshot = .{ .ids = &ids, .details = &details, .provider = model_provider.ProviderId.named("configured") };
    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const entries = parsed.value.object.get("models").?.array.items;
    try std.testing.expect(entries[0].object.get("fast_supported").?.bool);
    try std.testing.expect(!entries[1].object.get("fast_supported").?.bool);
    try std.testing.expect(entries[2].object.get("fast_supported") == null);
    try std.testing.expectEqualStrings(ids[0], entries[0].object.get("id").?.string);
    try std.testing.expectEqualStrings(ids[1], entries[1].object.get("id").?.string);
    try std.testing.expectEqualStrings(ids[2], entries[2].object.get("id").?.string);

    const without_metadata: ModelListSnapshot = .{ .ids = &ids, .provider = snapshot.provider };
    const unknown_json = try without_metadata.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(unknown_json);
    var unknown = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, unknown_json, .{});
    defer unknown.deinit();
    for (unknown.value.object.get("models").?.array.items) |entry| try std.testing.expect(entry.object.get("fast_supported") == null);
}

/// Compact token counts: 1050000 → `1.05M`, 128000 → `128K`, 8191 → `8.19K`.
fn writeTokenCount(writer: *std.Io.Writer, count: u32) !void {
    const units = [_]struct { scale: u32, suffix: []const u8 }{ .{ .scale = 1_000_000, .suffix = "M" }, .{ .scale = 1_000, .suffix = "K" } };
    for (units) |unit| {
        if (count < unit.scale) continue;
        const hundredths = @as(u64, count) * 100 / unit.scale;
        try writer.print("{d}", .{hundredths / 100});
        const fraction = hundredths % 100;
        if (fraction != 0) {
            if (fraction % 10 == 0) try writer.print(".{d}", .{fraction / 10}) else try writer.print(".{d:0>2}", .{fraction});
        }
        return writer.writeAll(unit.suffix);
    }
    try writer.print("{d}", .{count});
}

pub const SessionListSnapshot = struct {
    locale: i18n.Locale = .en,
    sessions: []const session_store.SessionSummary,
    has_more: bool = false,
    next_cursor: ?[]const u8 = null,
    skipped_invalid: usize = 0,
    all_workspaces: bool = false,

    pub fn render(self: SessionListSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: SessionListSnapshot, alloc: Allocator) ![]u8 {
        const locale = self.locale;
        if (self.sessions.len == 0 and self.skipped_invalid == 0) {
            return messages.allocPrint(alloc, locale, .sessions_empty, .{});
        }

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        if (self.sessions.len == 0) {
            try out.writer.writeAll(messages.text(locale, .sessions_unreadable));
        } else {
            try messages.format(&out.writer, locale, .sessions_count, .{ self.sessions.len, if (locale == .en and self.sessions.len != 1) "s" else "" });
            for (self.sessions) |entry| {
                // Each session is a title row with its metadata nested below it.
                try out.writer.writeByte('\n');
                try out.writer.writeAll(if (entry.source == .omp) "  [omp] " else "  ");
                try writeTerminalSafe(
                    &out.writer,
                    alloc,
                    session_display_metadata.displayTitle(locale, session_display_metadata.Title.fromOptional(entry.title)),
                );
                try out.writer.writeByte('\n');
                try writeSessionListDetails(&out.writer, locale, alloc, entry);
            }
            if (self.has_more or self.skipped_invalid > 0) try out.writer.writeByte('\n');
        }
        if (self.has_more) {
            try messages.format(
                &out.writer,
                locale,
                .sessions_more,
                .{ if (self.all_workspaces) "--all " else "", self.next_cursor orelse "" },
            );
        }
        if (self.skipped_invalid > 0) {
            try messages.format(
                &out.writer,
                locale,
                .sessions_skipped,
                .{ self.skipped_invalid, if (locale == .en and self.skipped_invalid != 1) "s" else "" },
            );
        }

        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: SessionListSnapshot, alloc: Allocator) ![]u8 {
        if (self.sessions.len == 0 and self.skipped_invalid == 0) {
            return mem_utils.dupe(alloc, "{\"kind\":\"sessions\",\"count\":0,\"sessions\":[]}");
        }

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        try out.writer.print("{{\"kind\":\"sessions\",\"count\":{d}", .{self.sessions.len});
        if (self.skipped_invalid > 0) {
            try out.writer.print(",\"skipped_invalid\":{d}", .{self.skipped_invalid});
        }
        if (self.has_more) {
            try out.writer.writeAll(",\"has_more\":true,\"next_cursor\":");
            try std.json.Stringify.value(self.next_cursor orelse "", .{}, &out.writer);
        }
        try out.writer.writeAll(",\"sessions\":[");
        for (self.sessions, 0..) |entry, i| {
            if (i > 0) try out.writer.writeByte(',');
            try out.writer.writeAll("{\"id\":");
            try std.json.Stringify.value(entry.id, .{}, &out.writer);
            try writeSessionDisplayJsonFields(&out.writer, entry);
            try out.writer.writeAll(",\"source\":");
            try std.json.Stringify.value(@tagName(entry.source), .{}, &out.writer);
            if (entry.omp_path) |path| {
                try out.writer.writeAll(",\"omp_path\":");
                try std.json.Stringify.value(path, .{}, &out.writer);
            }
            try out.writer.print(",\"created_at_ms\":{d},\"updated_at_ms\":{d},\"history_len\":{d}", .{ entry.created_at_ms, entry.updated_at_ms, entry.history_len });
            try out.writer.writeAll(",\"conversation_language\":");
            try std.json.Stringify.value(entry.conversation_language.view(), .{}, &out.writer);
            try out.writer.writeByte('}');
        }
        try out.writer.writeAll("]}");
        return try out.toOwnedSlice();
    }
};

fn writeSessionListDetails(
    writer: *std.Io.Writer,
    locale: i18n.Locale,
    alloc: Allocator,
    entry: session_store.SessionSummary,
) !void {
    try messages.format(
        writer,
        locale,
        .sessions_details,
        .{ entry.id, entry.history_len, if (locale == .en and entry.history_len != 1) "s" else "" },
    );
    if (sessionLanguageLabel(entry.conversation_language.view())) |label| {
        try writer.writeAll("  ");
        try writeTerminalSafe(writer, alloc, messages.label(locale, label));
    }
    try writer.writeAll(messages.text(locale, .updated));
    try writeUtcTimestamp(writer, locale, entry.updated_at_ms);
    try writer.writeByte('\n');
}

/// `reirin session <id>` header: aligned `label  value` rows, times in UTC.
fn writeSessionRows(
    writer: *std.Io.Writer,
    locale: i18n.Locale,
    alloc: Allocator,
    id: []const u8,
    created_at_ms: i64,
    updated_at_ms: i64,
    language_tag: []const u8,
    turns: usize,
) !void {
    var rows = label_rows.Rows.init(alloc);
    defer rows.deinit();
    try rows.addSafe(messages.text(locale, .session_label_id), id);
    try writeUtcTimestamp(try rows.row(messages.text(locale, .session_label_created)), locale, created_at_ms);
    try writeUtcTimestamp(try rows.row(messages.text(locale, .session_label_updated)), locale, updated_at_ms);
    try rows.addSafe(messages.text(locale, .session_label_language), if (sessionLanguageLabel(language_tag)) |label| messages.label(locale, label) else messages.text(locale, .label_unknown));
    try rows.add(messages.text(locale, .session_label_turns), "{d}", .{turns});
    try rows.write(writer);
}

fn sessionLanguageLabel(tag: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(tag, "und")) return null;

    if (tag.len > 4 and std.ascii.eqlIgnoreCase(tag[0..4], "und-")) {
        const script = tag[4..];
        if (std.ascii.eqlIgnoreCase(script, "Latn")) return "Latin script";
        if (std.ascii.eqlIgnoreCase(script, "Hani")) return "Han script";
        if (std.ascii.eqlIgnoreCase(script, "Arab")) return "Arabic script";
        if (std.ascii.eqlIgnoreCase(script, "Hebr")) return "Hebrew script";
        if (std.ascii.eqlIgnoreCase(script, "Cyrl")) return "Cyrillic script";
        if (std.ascii.eqlIgnoreCase(script, "Grek")) return "Greek script";
        if (std.ascii.eqlIgnoreCase(script, "Deva")) return "Devanagari script";
        if (std.ascii.eqlIgnoreCase(script, "Thai")) return "Thai script";
        return tag;
    }

    const separator = std.mem.findScalar(u8, tag, '-') orelse tag.len;
    const primary = tag[0..separator];
    if (std.ascii.eqlIgnoreCase(primary, "en")) return "English";
    if (std.ascii.eqlIgnoreCase(primary, "es")) return "Spanish";
    if (std.ascii.eqlIgnoreCase(primary, "fr")) return "French";
    if (std.ascii.eqlIgnoreCase(primary, "de")) return "German";
    if (std.ascii.eqlIgnoreCase(primary, "it")) return "Italian";
    if (std.ascii.eqlIgnoreCase(primary, "pt")) return "Portuguese";
    if (std.ascii.eqlIgnoreCase(primary, "ja")) return "Japanese";
    if (std.ascii.eqlIgnoreCase(primary, "ko")) return "Korean";
    if (std.ascii.eqlIgnoreCase(primary, "zh")) return "Chinese";
    if (std.ascii.eqlIgnoreCase(primary, "ar")) return "Arabic";
    if (std.ascii.eqlIgnoreCase(primary, "he")) return "Hebrew";
    if (std.ascii.eqlIgnoreCase(primary, "ru")) return "Russian";
    if (std.ascii.eqlIgnoreCase(primary, "el")) return "Greek";
    if (std.ascii.eqlIgnoreCase(primary, "hi")) return "Hindi";
    if (std.ascii.eqlIgnoreCase(primary, "th")) return "Thai";
    return tag;
}

fn writeUtcTimestamp(writer: *std.Io.Writer, locale: i18n.Locale, timestamp_ms: i64) !void {
    const max_supported_timestamp_ms: i64 = 253_402_300_799_999;
    if (timestamp_ms < 0 or timestamp_ms > max_supported_timestamp_ms) {
        try writer.writeAll(messages.text(locale, .label_unknown));
        return;
    }

    const epoch_secs: u64 = @intCast(@divTrunc(timestamp_ms, std.time.ms_per_s));
    const milliseconds: u16 = @intCast(@mod(timestamp_ms, std.time.ms_per_s));
    const epoch = std.time.epoch.EpochSeconds{ .secs = epoch_secs };
    const day = epoch.getDaySeconds();
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    try writer.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3} UTC", .{
        year_day.year,
        @intFromEnum(month_day.month),
        month_day.day_index + 1,
        day.getHoursIntoDay(),
        day.getMinutesIntoHour(),
        day.getSecondsIntoMinute(),
        milliseconds,
    });
}

pub const SessionSummarySnapshot = struct {
    locale: i18n.Locale = .en,
    summary: session_store.SessionSummary,

    pub fn render(self: SessionSummarySnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: SessionSummarySnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        try writeSessionRows(&out.writer, self.locale, alloc, self.summary.id, self.summary.created_at_ms, self.summary.updated_at_ms, self.summary.conversation_language.view(), self.summary.history_len);
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: SessionSummarySnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        try out.writer.writeAll("{\"kind\":\"session_summary\",\"id\":");
        try std.json.Stringify.value(self.summary.id, .{}, &out.writer);
        try writeSessionDisplayJsonFields(&out.writer, self.summary);
        try out.writer.print(
            ",\"created_at_ms\":{d},\"updated_at_ms\":{d},\"history_len\":{d},\"conversation_language\":",
            .{
                self.summary.created_at_ms,
                self.summary.updated_at_ms,
                self.summary.history_len,
            },
        );
        try std.json.Stringify.value(
            self.summary.conversation_language.view(),
            .{},
            &out.writer,
        );
        try out.writer.writeByte('}');
        return out.toOwnedSlice();
    }
};

fn writeSessionDisplayJsonFields(writer: *std.Io.Writer, summary: session_store.SessionSummary) !void {
    try writer.writeAll(",\"title\":");
    try std.json.Stringify.value(
        summary.title orelse session_display_metadata.fallback_title,
        .{},
        writer,
    );
    try writer.writeAll(",\"preview\":");
    if (summary.preview) |preview| {
        try std.json.Stringify.value(preview, .{}, writer);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"workspace_root\":");
    if (summary.workspace_root) |workspace_root| {
        try std.json.Stringify.value(workspace_root, .{}, writer);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"origin_workspace_root\":");
    if (summary.origin_workspace_root) |origin_workspace_root| {
        try std.json.Stringify.value(origin_workspace_root, .{}, writer);
    } else {
        try writer.writeAll("null");
    }
}

pub const SessionDetailSnapshot = struct {
    locale: i18n.Locale = .en,
    detail: session_store.ReadOnlyDetail,

    pub fn render(self: SessionDetailSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: SessionDetailSnapshot, alloc: Allocator) ![]u8 {
        const locale = self.locale;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        const state = self.detail.state;
        try writeSessionRows(&out.writer, locale, alloc, state.id, state.created_at_ms, state.updated_at_ms, state.conversation_language.view(), state.history.len);

        if (state.history.len == 0) {
            try out.writer.writeAll(messages.text(locale, .history_empty));
            return try out.toOwnedSlice();
        }

        for (state.history, 0..) |turn, i| {
            try messages.format(&out.writer, locale, .history_turn, .{i + 1});
            try writeSessionHistoryTurnText(&out.writer, locale, turn);
        }

        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: SessionDetailSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        const state = self.detail.state;
        try out.writer.writeAll("{\"kind\":\"session_detail\",\"id\":");
        try std.json.Stringify.value(state.id, .{}, &out.writer);
        try out.writer.print(",\"created_at_ms\":{d},\"updated_at_ms\":{d},\"history_len\":{d}", .{ state.created_at_ms, state.updated_at_ms, state.history.len });
        try out.writer.writeAll(",\"conversation_language\":");
        try std.json.Stringify.value(state.conversation_language.view(), .{}, &out.writer);
        try out.writer.writeAll(",\"history\":[");

        for (state.history, 0..) |turn, i| {
            if (i > 0) try out.writer.writeByte(',');
            try writeSessionHistoryTurnJson(&out.writer, turn);
        }

        try out.writer.writeAll("]}");
        return try out.toOwnedSlice();
    }
};

pub const SessionRecoverySnapshot = struct {
    locale: i18n.Locale = .en,
    result: session_store.SessionRecoveryResult,

    pub fn render(
        self: SessionRecoverySnapshot,
        alloc: Allocator,
        format: OutputFormat,
    ) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(
        self: SessionRecoverySnapshot,
        alloc: Allocator,
    ) ![]u8 {
        const locale = self.locale;
        const usage_warning = if (self.result.usage_incomplete) messages.text(locale, .recovery_usage) else "";
        if (self.result.status == .indeterminate) {
            return messages.allocPrint(
                alloc,
                locale,
                .recovery_indeterminate,
                .{
                    self.result.recovered_session_id,
                    self.result.source_session_id,
                    usage_warning,
                    self.result.recovered_session_id,
                },
            );
        }
        if (self.result.status == .recovered_with_unverified_artifacts) {
            return messages.allocPrint(
                alloc,
                locale,
                .recovery_unverified,
                .{
                    self.result.source_session_id,
                    self.result.recovered_session_id,
                    self.result.history_len,
                    usage_warning,
                    self.result.recovered_session_id,
                },
            );
        }
        return messages.allocPrint(
            alloc,
            locale,
            .recovery_copied,
            .{
                self.result.source_session_id,
                self.result.recovered_session_id,
                self.result.history_len,
                usage_warning,
                self.result.recovered_session_id,
            },
        );
    }

    pub fn renderJson(
        self: SessionRecoverySnapshot,
        alloc: Allocator,
    ) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        try out.writer.writeAll(
            "{\"kind\":\"session_recovery\",\"source_id\":",
        );
        try std.json.Stringify.value(
            self.result.source_session_id,
            .{},
            &out.writer,
        );
        try out.writer.writeAll(",\"recovered_id\":");
        try std.json.Stringify.value(
            self.result.recovered_session_id,
            .{},
            &out.writer,
        );
        try out.writer.writeAll(",\"status\":");
        try std.json.Stringify.value(
            @tagName(self.result.status),
            .{},
            &out.writer,
        );
        try out.writer.print(
            ",\"history_turns\":{d}",
            .{self.result.history_len},
        );
        if (self.result.usage_incomplete) try out.writer.writeAll(",\"usage_incomplete\":true");
        try out.writer.writeByte('}');
        return try out.toOwnedSlice();
    }
};

pub const DoctorSnapshot = struct {
    locale: i18n.Locale = .en,
    workspace_root: []const u8,
    model: []const u8,
    provider: model_provider.ProviderId = .unselected,
    auth: auth_runtime.StatusSnapshot = .{},
    permission_mode: types.PermissionMode,
    agent_step_limit: usize,
    checks: []const doctor_runtime.Check,
    mcp: ?McpLocalSnapshot = null,

    pub fn render(self: DoctorSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    /// Summary rows, then one aligned `status  check  detail` row per check.
    pub fn renderText(self: DoctorSnapshot, alloc: Allocator) ![]u8 {
        const locale = self.locale;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        var rows: SemanticRowsBuilder = .{ .alloc = alloc };
        defer rows.deinit();
        const counts = countDoctorChecks(self.checks);
        try (try rows.row(localized_text.text(.output, "row_checks"))).message(.output, "doctor_counts", .{ counts.ok, counts.warn, counts.fail });
        try (try rows.row(localized_text.text(.output, "row_workspace"))).terminalSafe(self.workspace_root);
        try rows.gap();
        const model = try rows.row(localized_text.text(.output, "row_model"));
        if (self.model.len > 0) try model.terminalSafe(self.model) else try model.text(localized_text.text(.output, "label_none"));
        if (self.provider.isSelected()) try (try rows.row(localized_text.text(.output, "row_provider"))).literal(self.provider.label());
        try (try rows.row(localized_text.text(.output, "row_auth"))).label(self.auth.activeSourceLabel());
        try (try rows.row(localized_text.text(.output, "row_permissions"))).text(permissionModeText(self.permission_mode));
        if (self.agent_step_limit > 0) try (try rows.row(localized_text.text(.output, "row_step_limit"))).print("{d}", .{self.agent_step_limit});
        if (self.mcp) |mcp| try mcp.addSemanticRows(&rows, locale);
        const summary = try rows.finish();
        defer summary.deinit(alloc);
        const summary_text = try summary.render(alloc, locale);
        defer alloc.free(summary_text);
        try out.writer.writeAll(summary_text);

        if (self.checks.len == 0) return try out.toOwnedSlice();
        try out.writer.writeByte('\n');
        var status_width: usize = 0;
        var name_width: usize = 0;
        for (self.checks) |entry| {
            status_width = @max(status_width, display_width.visibleWidth(messages.label(locale, checkStatusLabel(entry.status))));
            name_width = @max(name_width, text_utils.terminalSafeVisibleWidth(messages.label(locale, entry.name)));
        }
        for (self.checks) |entry| {
            const status = messages.label(locale, checkStatusLabel(entry.status));
            const name = messages.label(locale, entry.name);
            try out.writer.writeAll(status);
            try out.writer.splatByteAll(' ', status_width - display_width.visibleWidth(status) + 2);
            try writeTerminalSafe(&out.writer, alloc, name);
            try out.writer.splatByteAll(' ', name_width - text_utils.terminalSafeVisibleWidth(name) + 2);
            try writeTerminalSafe(&out.writer, alloc, entry.textDetail(locale));
            try out.writer.writeByte('\n');
        }
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: DoctorSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);

        try self.writeJson(&out.writer);
        return try out.toOwnedSlice();
    }

    pub fn writeJson(self: DoctorSnapshot, writer: *std.Io.Writer) !void {
        const counts = countDoctorChecks(self.checks);
        try writer.print(
            "{{\"kind\":\"doctor\",\"ok_count\":{d},\"warn_count\":{d},\"fail_count\":{d}",
            .{ counts.ok, counts.warn, counts.fail },
        );
        try writer.writeAll(",\"workspace\":");
        try std.json.Stringify.value(self.workspace_root, .{}, writer);
        try writer.writeAll(",\"model\":");
        try std.json.Stringify.value(self.model, .{}, writer);
        if (self.provider.isSelected()) {
            try writer.writeAll(",\"model_source\":");
            try std.json.Stringify.value(self.provider.label(), .{}, writer);
        }
        try writer.writeAll(",\"auth\":");
        try std.json.Stringify.value(self.auth.activeSourceLabel(), .{}, writer);
        try writer.writeAll(",\"permission_mode\":");
        try std.json.Stringify.value(permissions.permissionModeLabel(self.permission_mode), .{}, writer);
        try writer.print(",\"agent_step_limit\":{d},\"checks\":[", .{self.agent_step_limit});

        for (self.checks, 0..) |entry, i| {
            if (i > 0) try writer.writeByte(',');
            try writer.writeAll("{\"name\":");
            try std.json.Stringify.value(entry.name, .{}, writer);
            try writer.writeAll(",\"status\":");
            try std.json.Stringify.value(checkStatusLabel(entry.status), .{}, writer);
            try writer.writeAll(",\"detail\":");
            try std.json.Stringify.value(entry.detail, .{}, writer);
            try writer.writeByte('}');
        }

        try writer.writeByte(']');
        if (self.mcp) |mcp| {
            try writer.writeAll(",\"mcp\":");
            try mcp.writeJson(writer);
        }
        try writer.writeByte('}');
    }
};

fn displayGrantTarget(alloc: Allocator, workspace_root: []const u8, grant: types.PermissionGrant) ![]u8 {
    if (std.mem.eql(u8, grant.tool_name, "run_command") or std.mem.eql(u8, grant.tool_name, "bash")) {
        return mem_utils.dupe(alloc, grant.target_path);
    }

    if (std.fs.path.isAbsolute(grant.target_path)) {
        return std.fs.path.relative(alloc, "/", null, workspace_root, grant.target_path);
    }

    return mem_utils.dupe(alloc, grant.target_path);
}

fn writePermissionRulesJson(writer: *std.Io.Writer, rules: types.PermissionRuleSet) !void {
    try writer.writeByte('[');
    for (rules.rules, 0..) |rule, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"permission\":");
        try std.json.Stringify.value(rule.permission, .{}, writer);
        try writer.writeAll(",\"pattern\":");
        try std.json.Stringify.value(rule.pattern, .{}, writer);
        try writer.writeAll(",\"action\":");
        try std.json.Stringify.value(@tagName(rule.action), .{}, writer);
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

const DoctorCheckCounts = struct {
    ok: usize = 0,
    warn: usize = 0,
    fail: usize = 0,
};

fn countDoctorChecks(checks: []const doctor_runtime.Check) DoctorCheckCounts {
    var counts: DoctorCheckCounts = .{};
    for (checks) |entry| {
        switch (entry.status) {
            .ok => counts.ok += 1,
            .warn => counts.warn += 1,
            .fail => counts.fail += 1,
        }
    }
    return counts;
}

fn checkStatusLabel(status: doctor_runtime.CheckStatus) []const u8 {
    return switch (status) {
        .ok => "ok",
        .warn => "warn",
        .fail => "fail",
    };
}

fn writeSessionHistoryTurnText(writer: *std.Io.Writer, locale: i18n.Locale, turn: types.HistoryTurn) !void {
    switch (turn) {
        .compacted_summary => |entry| {
            try messages.format(writer, locale, .history_compacted, .{ entry.removed_turn_count, entry.compaction_count });
            try writeTextBlock(writer, locale, entry.summary);
        },
        .assistant => |entry| {
            try writeSessionUserTurnText(writer, locale, entry.user);
            try writeSessionExecutionText(writer, locale, entry.execution);
            try writer.writeAll(messages.text(locale, .history_assistant));
            try writeTextBlock(writer, locale, entry.assistant);
        },
        .interrupted => |entry| {
            try writeSessionUserTurnText(writer, locale, entry.user);
            try writeSessionExecutionText(writer, locale, entry.execution);
            if (entry.assistant) |assistant| {
                try writer.writeAll(messages.text(locale, .history_assistant));
                try writeTextBlock(writer, locale, assistant);
            }
            try writer.writeAll(messages.text(locale, .history_interrupted));
            if (entry.tool_call) |tool_call| {
                try messages.format(writer, locale, .history_call_id, .{tool_call.id});
                try messages.format(writer, locale, .history_tool_name, .{tool_call.name});
            } else {
                try writer.writeAll(messages.text(locale, .history_no_tool));
            }
            if (entry.completed_tool_names.len > 0) {
                try writer.writeAll(messages.text(locale, .history_completed));
                for (entry.completed_tool_names, 0..) |name, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try writer.writeAll(name);
                }
                try writer.writeByte('\n');
            }
        },
    }
}

fn writeSessionExecutionText(writer: *std.Io.Writer, locale: i18n.Locale, execution: types.ExecutionMemory) !void {
    if (execution.isEmpty()) return;

    try writer.writeAll(messages.text(locale, .history_execution));
    for (execution.tool_steps) |step| {
        if (step.assistant) |assistant| {
            try writer.writeAll(messages.text(locale, .history_assistant_label));
            try writeTextBlock(writer, locale, assistant);
        }
        for (step.tool_calls) |call| {
            try messages.format(writer, locale, .history_call, .{ call.id, call.name });
            try writer.writeAll(messages.text(locale, .history_args));
            try writeTextBlock(writer, locale, call.arguments_json);
        }
        for (step.tool_results) |result| {
            try messages.format(
                writer,
                locale,
                .history_result,
                .{ result.tool_call_id, result.tool_name, @tagName(result.status) },
            );
            try writer.writeAll(messages.text(locale, .history_output));
            try writeTextBlock(writer, locale, result.output);
        }
    }
    for (execution.files) |file| {
        try messages.format(
            writer,
            locale,
            .history_file,
            .{ @tagName(file.action), @tagName(file.status), file.path },
        );
    }
}

fn writeSessionUserTurnText(writer: *std.Io.Writer, locale: i18n.Locale, user: types.UserTurn) !void {
    try writer.writeAll(messages.text(locale, .history_user));
    try writeTextBlock(writer, locale, user.text);
    if (user.images.len > 0) {
        try messages.format(writer, locale, .history_images, .{user.images.len});
        for (user.images) |image| {
            try writer.print(" - {s} ({s})\n", .{ image.path, image.media_type });
        }
    }
}

fn writeTextBlock(writer: *std.Io.Writer, locale: i18n.Locale, text: []const u8) !void {
    if (text.len == 0) {
        try writer.writeAll(messages.text(locale, .empty_text));
        return;
    }

    try writer.writeAll(text);
    if (text[text.len - 1] != '\n') try writer.writeByte('\n');
}

fn writeSessionHistoryTurnJson(writer: *std.Io.Writer, turn: types.HistoryTurn) !void {
    switch (turn) {
        .compacted_summary => |entry| {
            try writer.writeAll("{\"kind\":\"compacted_summary\",\"summary\":");
            try std.json.Stringify.value(entry.summary, .{}, writer);
            try writer.print(",\"removed_turn_count\":{d},\"compaction_count\":{d}", .{ entry.removed_turn_count, entry.compaction_count });
            try writer.writeByte('}');
        },
        .assistant => |entry| {
            try writer.writeAll("{\"kind\":\"assistant\",\"user\":");
            try writeSessionUserTurnJson(writer, entry.user);
            try writer.writeAll(",\"assistant\":");
            try std.json.Stringify.value(entry.assistant, .{}, writer);
            try writer.writeAll(",\"execution\":");
            try session_codec.writeExecutionMemoryJson(writer, entry.execution, .presentation);
            try writer.writeByte('}');
        },
        .interrupted => |entry| {
            try writer.writeAll("{\"kind\":\"interrupted\",\"user\":");
            try writeSessionUserTurnJson(writer, entry.user);
            try writer.writeAll(",\"assistant\":");
            if (entry.assistant) |assistant| {
                try std.json.Stringify.value(assistant, .{}, writer);
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"tool_call\":");
            if (entry.tool_call) |tool_call| {
                try writer.writeAll("{\"id\":");
                try std.json.Stringify.value(tool_call.id, .{}, writer);
                try writer.writeAll(",\"name\":");
                try std.json.Stringify.value(tool_call.name, .{}, writer);
                try writer.writeAll(",\"arguments_json\":");
                try std.json.Stringify.value(tool_call.arguments_json, .{}, writer);
                try writer.writeByte('}');
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"completed_tool_names\":[");
            for (entry.completed_tool_names, 0..) |name, i| {
                if (i > 0) try writer.writeByte(',');
                try std.json.Stringify.value(name, .{}, writer);
            }
            try writer.writeByte(']');
            if (!entry.execution.isEmpty()) {
                try writer.writeAll(",\"execution\":");
                try session_codec.writeExecutionMemoryJson(writer, entry.execution, .presentation);
            }
            try writer.writeByte('}');
        },
    }
}

fn writeSessionUserTurnJson(writer: *std.Io.Writer, user: types.UserTurn) !void {
    try writer.writeAll("{\"text\":");
    try std.json.Stringify.value(user.text, .{}, writer);
    try writer.writeAll(",\"images\":[");

    for (user.images, 0..) |image, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"path\":");
        try std.json.Stringify.value(image.path, .{}, writer);
        try writer.writeAll(",\"media_type\":");
        try std.json.Stringify.value(image.media_type, .{}, writer);
        try writer.writeByte('}');
    }

    try writer.writeAll("]}");
}

test "usage output exposes dream and comic attribution with and without session totals" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |with_totals| {
        for ([_]bool{ false, true }) |incomplete| {
            var report: usage_report.Snapshot = .{
                .scope = .session,
                .snapshot_time_ms = 100,
                .window_start_ms = 0,
                .coverage_started_at_ms = 0,
                .coverage = .full,
                .completeness = if (incomplete) .incomplete else .complete,
                .totals = if (with_totals) .{
                    .total_tokens = 120,
                    .input_tokens = 100,
                    .output_tokens = 20,
                    .cache_read_tokens = 0,
                    .cache_write_tokens = 0,
                    .reasoning_tokens = null,
                    .request_count = 2,
                    .total_cost = 0.5,
                } else null,
                .models = &.{},
            };
            const origin: usage_report.OriginUsage = .{
                .invocation_count = 1,
                .settled = .{
                    .input_tokens = 8,
                    .output_tokens = 2,
                    .request_count = 1,
                    .total_cost = 0.125,
                },
                .incomplete = incomplete,
            };
            report.origins.set(.dream, origin);
            report.origins.set(.comic, origin);
            const snapshot: UsageSnapshot = .{ .report = &report };
            const text = try snapshot.render(alloc, .text);
            defer alloc.free(text);
            for ([_][]const u8{ "dream", "comic" }) |name| {
                const line = try std.fmt.allocPrint(alloc, "- {s}  {s}\n", .{ name, if (incomplete) "10 known tokens  cost unknown" else "10 tokens  $0.1250" });
                defer alloc.free(line);
                try std.testing.expect(std.mem.find(u8, text, line) != null);
            }

            const json = try snapshot.render(alloc, .json);
            defer alloc.free(json);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
            defer parsed.deinit();
            const origins = parsed.value.object.get("origins").?.array.items;
            try std.testing.expectEqual(@as(usize, 2), origins.len);
            for (origins, [_][]const u8{ "dream", "comic" }) |entry, name| {
                try std.testing.expectEqualStrings(name, entry.object.get("origin").?.string);
                try std.testing.expectEqual(!incomplete, entry.object.get("complete").?.bool);
                const origin_totals = entry.object.get("totals").?.object;
                try std.testing.expectEqual(@as(i64, 10), origin_totals.get("total_tokens").?.integer);
                try std.testing.expectEqual(@as(i64, 1), origin_totals.get("request_count").?.integer);
                const spend = origin_totals.get("spend").?;
                if (incomplete) {
                    try std.testing.expect(spend == .null);
                } else {
                    try std.testing.expectEqual(@as(f64, 0.125), spend.float);
                }
            }
            const totals = parsed.value.object.get("totals").?;
            if (with_totals) {
                try std.testing.expectEqual(@as(i64, 120), totals.object.get("total_tokens").?.integer);
                try std.testing.expectEqual(@as(f64, 0.5), totals.object.get("spend").?.float);
            } else {
                try std.testing.expect(totals == .null);
            }
        }
    }
}

test "core session list text escapes terminal controls in untrusted metadata" {
    const cases = [_]struct { summary: session_store.SessionSummary, expected: []const u8 }{
        .{ .summary = .{
            .id = @constCast("hostile-title"),
            .title = @constCast("\x1b[2Jbreak\nnext"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.default(),
            .history_len = 0,
        }, .expected = "1 saved session\n\n  \\x1b[2Jbreak\\x0anext\n" ++
            "    hostile-title  0 turns  updated 1970-01-01 00:00:00.002 UTC\n" },
        .{ .summary = .{
            .id = @constCast("hostile-language"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = try types.ConversationLanguage.fromSlice("\x1b[2J"),
            .history_len = 0,
        }, .expected = "1 saved session\n\n  Untitled session\n" ++
            "    hostile-language  0 turns  \\x1b[2J  updated 1970-01-01 00:00:00.002 UTC\n" },
    };
    for (cases) |case| {
        const text = try (SessionListSnapshot{ .sessions = &.{case.summary} }).renderText(std.testing.allocator);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(case.expected, text);
    }
}

test "core session detail JSON includes assistant execution memory" {
    var calls = [_]types.ToolCall{.{
        .id = "fetch_1",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/file.pdf\",\"prompt\":\"[REDACTED]\"}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("fetch_1"),
        .tool_name = @constCast("web_fetch"),
        .status = .success,
        .output = @constCast("<artifact_handle>artifact-file.pdf</artifact_handle>"),
        .output_bytes = 48,
        .stored_output_bytes = 48,
        .command_output_replay = .{ .available = .{
            .handle = "reirin-command-replay-private-sentinel.bin",
            .framed_bytes = 77,
        } },
        .command_process_presentation = .{ .exit_code = 9 },
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("Fetching artifact."),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("fetch pdf") },
        .assistant = @constCast("artifact saved"),
        .execution = .{
            .tool_steps = steps[0..],
            .turn_summary = .{
                .started_at_ms = 100,
                .completed_at_ms = 250,
                .thinking_duration_ms = 40,
                .turn_duration_ms = 150,
                .token_progress = .{ .input_tokens = 12, .output_tokens = 34 },
            },
        },
    } }};
    const detail = session_store.ReadOnlyDetail{
        .summary = .{
            .id = @constCast("sess-exec"),
            .workspace_root = @constCast("/tmp/reirin"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.literal("en"),
            .history_len = history.len,
        },
        .state = .{
            .id = @constCast("sess-exec"),
            .origin_workspace_root = @constCast("/tmp/reirin"),
            .workspace_root = @constCast("/tmp/reirin"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .conversation_language = types.ConversationLanguage.literal("en"),
            .preferences = .{
                .model = @constCast("model"),
                .effort = .auto,
                .fast_mode = false,
            },
            .history = @constCast(&history),
            .total_input_tokens = 0,
            .total_output_tokens = 0,
        },
    };

    const json = try (SessionDetailSnapshot{ .detail = detail }).renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.find(u8, json, "\"execution\":{\"schema_version\":3") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"turn_summary\"") == null);
    try std.testing.expect(std.mem.find(u8, json, "\"name\":\"web_fetch\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "artifact-file.pdf") != null);
    try std.testing.expect(std.mem.find(u8, json, "command_output_replay") == null);
    try std.testing.expect(std.mem.find(u8, json, "command_process_presentation") == null);
    try std.testing.expect(std.mem.find(u8, json, "reirin-command-replay-private-sentinel.bin") == null);

    const text = try (SessionDetailSnapshot{ .detail = detail }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "started_at_ms") == null);
    try std.testing.expect(std.mem.find(u8, text, "input_tokens") == null);
}

test "status output includes version once in text interactive and JSON formats" {
    const alloc = std.testing.allocator;
    var snapshot: StatusSnapshot = .{
        .model = "alpha",
        .version = "0123456789ab",
        .permission_mode = .ask,
        .workspace_root = "/tmp/reirin",
        .history_turns = 2,
        .session_permission_grants = 1,
        .agent_step_limit = 24,
    };

    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "Model        alpha\n" ++
            "Auth         missing\n" ++
            "\n" ++
            "Permissions  ask  1 session grants\n" ++
            "Workspace    /tmp/reirin\n" ++
            "Turns        2\n" ++
            "Step limit   24\n" ++
            "\n" ++
            "Version      0123456789ab\n",
        text,
    );

    const interactive = try snapshot.renderInteractiveBody(alloc);
    defer alloc.free(interactive);
    try std.testing.expectEqualStrings(text, interactive[1..]);
    try std.testing.expectEqual(@as(u8, '\n'), interactive[0]);
    try std.testing.expect(std.mem.findScalar(u8, text, '=') == null);

    // Zero-information rows drop out; the unlimited step limit is never shown as 0.
    var fresh = snapshot;
    fresh.history_turns = 0;
    fresh.session_permission_grants = 0;
    fresh.agent_step_limit = 0;
    const fresh_text = try fresh.render(alloc, .text);
    defer alloc.free(fresh_text);
    try std.testing.expect(std.mem.find(u8, fresh_text, "Turns") == null);
    try std.testing.expect(std.mem.find(u8, fresh_text, "Step limit") == null);
    try std.testing.expect(std.mem.find(u8, fresh_text, "session grants") == null);

    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        snapshot.locale = locale;
        const localized = try snapshot.render(alloc, .text);
        defer alloc.free(localized);
        var value_column: ?usize = null;
        var lines = std.mem.splitScalar(u8, localized, '\n');
        while (lines.next()) |line| {
            for ([_][]const u8{ "alpha", "/tmp/reirin", "0123456789ab" }) |value| {
                if (!std.mem.endsWith(u8, line, value)) continue;
                const column = display_width.visibleWidth(line[0 .. line.len - value.len]);
                if (value_column) |expected| try std.testing.expectEqual(expected, column) else value_column = column;
            }
        }
        try std.testing.expect(value_column != null);
    }

    const json = try snapshot.render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"status\",\"model\":\"alpha\",\"version\":\"0123456789ab\",\"auth\":\"missing\",\"permission_mode\":\"ask\",\"workspace\":\"/tmp/reirin\",\"history_turns\":2,\"session_permission_grants\":1,\"agent_step_limit\":24}",
        json,
    );
}

test "doctor text escapes hostile check details while json preserves data" {
    const checks = [_]doctor_runtime.Check{.{
        .name = "mcp_config",
        .status = .warn,
        .detail = "warning key=bad\n\x1b]0;pwn\x07",
    }};
    const snapshot = DoctorSnapshot{
        .workspace_root = "/tmp/reirin",
        .model = "alpha",
        .permission_mode = .ask,
        .agent_step_limit = 24,
        .checks = &checks,
    };

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(
        u8,
        text,
        "warning key=bad\\x0a\\x1b]0;pwn\\x07",
    ) != null);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);

    const json = try snapshot.renderJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.find(
        u8,
        json,
        "\"detail\":\"warning key=bad\\n\\u001b]0;pwn\\u0007\"",
    ) != null);
}

test "workspace text snapshot terminal-encodes paths" {
    const entries = [_]workspace_access.Entry{.{
        .path = @constCast("/tmp/shared\x1b[31m\n"),
        .saved = true,
        .command_line = false,
        .available = true,
        .active = true,
    }};
    const output = try (WorkspaceSnapshot{
        .primary_directory = "/tmp/project\r",
        .saved_suppressed = false,
        .additional_directories = &entries,
    }).renderText(std.testing.allocator);
    defer std.testing.allocator.free(output);

    try std.testing.expect(std.mem.find(u8, output, "\\x1b[31m\\x0a") != null);
    try std.testing.expect(std.mem.find(u8, output, "project\\x0d") != null);
    try std.testing.expect(std.mem.findScalar(u8, output, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, output, '\r') == null);
}

test "computer status text escapes remote data and JSON is locale independent" {
    var snapshot: ComputerStatusSnapshot = .{ .snapshot = .{
        .machines = &.{.{
            .name = "box",
            .machine_id = "m_test",
            .public_key_b64 = "pin",
            .platform = "linux\x1b[2J",
            .paired_at = 1,
        }},
    } };
    const english = try snapshot.render(std.testing.allocator, .json);
    defer std.testing.allocator.free(english);
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        snapshot.locale = locale;
        const text = try snapshot.render(std.testing.allocator, .text);
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
        const json = try snapshot.render(std.testing.allocator, .json);
        defer std.testing.allocator.free(json);
        try std.testing.expectEqualStrings(english, json);
    }
}

test "computer probes report effective desktop mode in text and JSON including old real agents" {
    const alloc = std.testing.allocator;
    const protocol = @import("../computer/protocol.zig");
    for ([_]?protocol.DesktopMode{ null, .real, .virtual }) |mode| {
        const snapshot: ComputerStatusSnapshot = .{ .snapshot = .{
            .computer_virtual_desktop = mode == .virtual,
            .probed = true,
            .machines = &.{.{
                .name = "win11",
                .machine_id = "m_test",
                .public_key_b64 = "pin",
                .platform = "windows",
                .paired_at = 1,
                .desktop = mode orelse .real,
                .hello = .{
                    .protocol = protocol.version,
                    .helper_version = "test",
                    .platform = .windows,
                    .session = "win32",
                    .desktop = mode,
                    .displays = &.{},
                    .permissions = .{ .screen_capture = .granted, .input = .granted, .accessibility = .granted },
                    .capabilities = .{ .tree = false, .element_actions = false, .unicode_text = true, .jpeg = false },
                },
            }},
        } };
        const expected = @tagName(mode orelse .real);
        const text = try snapshot.render(alloc, .text);
        defer alloc.free(text);
        const desktop_label: []const u8 = if (mode == .virtual) "  virtual desktop" else "  real desktop";
        try std.testing.expect(std.mem.find(u8, text, desktop_label) != null);
        try std.testing.expect(std.mem.findScalar(u8, text, '=') == null);
        const json = try snapshot.render(alloc, .json);
        defer alloc.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(expected, parsed.value.object.get("machines").?.array.items[0].object.get("desktop").?.string);
    }
}

test "human snapshot metadata renders per connection without translating data" {
    const alloc = std.testing.allocator;
    var computer: ComputerStatusSnapshot = .{ .locale = .zh, .snapshot = .{
        .machines = &.{.{
            .name = "unknown",
            .machine_id = "m_test",
            .public_key_b64 = "pin",
            .platform = "unknown",
            .paired_at = 1,
            .online = true,
        }},
    } };
    const computer_body = try computer.semanticInteractiveBody(alloc);
    defer computer_body.deinit(alloc);
    try std.testing.expect(computer_body == .rows);
    const english = try computer_body.render(alloc, .en);
    defer alloc.free(english);
    try std.testing.expectEqualStrings(
        "Computer use     off\n" ++
            "Virtual desktop  off\n" ++
            "\n" ++
            "Machines         unknown  online  unknown  m_test  paired 1970-01-01\n",
        english,
    );
    computer.locale = .en;
    const english_text = try computer.renderText(alloc);
    defer alloc.free(english_text);
    try std.testing.expectEqualStrings(english, english_text);
    const japanese = try computer_body.render(alloc, .ja);
    defer alloc.free(japanese);
    try std.testing.expect(std.mem.find(u8, japanese, "unknown  接続中  unknown  m_test") != null);
    try std.testing.expect(std.mem.findScalar(u8, japanese, '=') == null);

    const standing: crew_model.Standing = .{};
    const crew_body = try (CrewSnapshot{ .locale = .ja, .workspace_root = "/tmp", .standing = &standing }).semanticText(alloc);
    defer crew_body.deinit(alloc);
    try std.testing.expect(crew_body == .concat);
    try std.testing.expectEqualStrings("crew_summary", crew_body.concat[0].catalog.id);
    try std.testing.expect(crew_body.concat[0].catalog.args[0] == .unsigned);
    const crew_english = try crew_body.render(alloc, .en);
    defer alloc.free(crew_english);
    var expected_out: std.Io.Writer.Allocating = .init(alloc);
    defer expected_out.deinit();
    try crew_messages.format(&expected_out.writer, .en, .crew_summary, .{ crew_rules.progress(standing.xp).level, standing.xp, crew_rules.progress(standing.xp).span - crew_rules.progress(standing.xp).into, 0, 0, 0, 0, 0, 0, 0 });
    const expected = try expected_out.toOwnedSlice();
    defer alloc.free(expected);
    try std.testing.expect(std.mem.startsWith(u8, crew_english, expected));
}

test "interactive status and permissions bodies are semantic rows" {
    const alloc = std.testing.allocator;
    const auth: auth_runtime.StatusSnapshot = .{};
    const status: StatusSnapshot = .{
        .locale = .en,
        .model = "missing",
        .auth = auth,
        .permission_mode = .full_access,
        .workspace_root = "/tmp/unknown",
        .history_turns = 2,
        .session_permission_grants = 0,
        .agent_step_limit = 4,
    };
    const status_body = try status.semanticInteractiveBody(alloc);
    defer status_body.deinit(alloc);
    try std.testing.expect(status_body == .rows);
    const status_english = try status_body.render(alloc, .en);
    defer alloc.free(status_english);
    const status_text = try status.renderText(alloc);
    defer alloc.free(status_text);
    try std.testing.expectEqualStrings(status_text, status_english);
    try std.testing.expect(status_english[0] != '\n');
    const japanese = try status_body.render(alloc, .ja);
    defer alloc.free(japanese);
    // Model data stays literal even when it equals a known label.
    try std.testing.expect(std.mem.find(u8, japanese, "  missing\n") != null);
    try std.testing.expect(std.mem.find(u8, japanese, "  未設定\n") != null);
    try std.testing.expect(std.mem.find(u8, japanese, "  フルアクセス\n") != null);
    try std.testing.expect(std.mem.find(u8, japanese, "  /tmp/unknown\n") != null);

    const permission: PermissionsSnapshot = .{ .locale = .en, .workspace_root = "/tmp", .mode = .auto, .grants = &.{} };
    const permission_body = try permission.semanticInteractiveBody(alloc);
    defer permission_body.deinit(alloc);
    try std.testing.expect(permission_body == .rows);
    const permission_english = try permission_body.render(alloc, .en);
    defer alloc.free(permission_english);
    try std.testing.expectEqualStrings(
        "Mode              auto\n" ++
            "Configured rules  none\n" ++
            "Session grants    none\n",
        permission_english,
    );

    var with_usage = permission;
    with_usage.saved_rules = .{};
    with_usage.include_command_usage = true;
    const usage_body = try with_usage.semanticInteractiveBody(alloc);
    defer usage_body.deinit(alloc);
    try std.testing.expect(usage_body == .concat and usage_body.concat[0] == .rows);
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        const rendered = try usage_body.render(alloc, locale);
        defer alloc.free(rendered);
        try std.testing.expect(std.mem.endsWith(u8, rendered, i18n.app_commands.text(locale, .permissions_usage)));
        try std.testing.expect(std.mem.find(u8, rendered, i18n.app_commands.text(locale, .permission_rules_label)) == null);
    }
    // Main prints saved-session rules as a second notice after the usage, so
    // they never widen the state rows' label column.
    const usage_english = try usage_body.render(alloc, .en);
    defer alloc.free(usage_english);
    try std.testing.expect(std.mem.startsWith(u8, usage_english, "Mode              auto\n"));
    const saved_english = (try with_usage.renderSavedRulesInteractiveBody(alloc)).?;
    defer alloc.free(saved_english);
    try std.testing.expectEqualStrings("\nSaved-session rules  none\n", saved_english);
    try std.testing.expectEqual(@as(?[]u8, null), try permission.renderSavedRulesInteractiveBody(alloc));
}

test "semantic rows align on rendered label width in Chinese" {
    const alloc = std.testing.allocator;
    const body = try (PermissionsSnapshot{ .workspace_root = "/tmp", .mode = .auto, .grants = &.{} }).semanticInteractiveBody(alloc);
    defer body.deinit(alloc);
    const chinese = try body.render(alloc, .zh);
    defer alloc.free(chinese);
    try std.testing.expectEqualStrings(
        "模式      自动\n" ++
            "配置规则  无\n" ++
            "会话授权  无\n",
        chinese,
    );
    const text = try (PermissionsSnapshot{ .locale = .zh, .workspace_root = "/tmp", .mode = .auto, .grants = &.{} }).renderText(alloc);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(chinese, text);
}

test "interactive workspace rows keep actions semantic and paths literal" {
    const alloc = std.testing.allocator;
    const body = try (WorkspaceSnapshot{
        .locale = .en,
        .primary_directory = "/tmp/unknown\x1b[2J",
        .saved_suppressed = false,
        .additional_directories = &.{},
        .mutation = .{ .action = "add", .path = "/tmp/add", .saved_changed = true, .runtime_changed = true },
    }).semanticInteractiveBody(alloc);
    defer body.deinit(alloc);
    try std.testing.expect(body == .rows);
    for ([_]i18n.Locale{ .en, .zh }) |locale| {
        const rendered = try body.render(alloc, locale);
        defer alloc.free(rendered);
        const action = messages.text(locale, .label_add);
        const action_start = std.mem.find(u8, rendered, action) orelse return error.MissingAction;
        const path_start = std.mem.find(u8, rendered, "/tmp/add\n") orelse return error.MissingPath;
        try std.testing.expectEqualStrings("  ", rendered[action_start + action.len .. path_start]);
        try std.testing.expect(std.mem.find(u8, rendered, "/tmp/unknown\\x1b[2J\n") != null);
        try std.testing.expect(std.mem.findScalar(u8, rendered, 0x1b) == null);
    }
}

test "usage dashboard details preserve CLI bytes and measured unknown origin costs" {
    const alloc = std.testing.allocator;
    var report: usage_report.Snapshot = .{
        .scope = .session,
        .snapshot_time_ms = 1000,
        .window_start_ms = 0,
        .coverage_started_at_ms = null,
        .coverage = .not_started,
        .completeness = .incomplete,
        .totals = null,
        .models = &.{},
        .session_activity = .{ .api_duration_complete = true, .wall_duration_complete = false, .code_complete = true, .api_duration_ms = 0, .wall_duration_ms = 0, .lines_added = 7, .lines_removed = 2 },
    };
    report.origins.set(.planner, .{ .invocation_count = 3, .unbilled_count = 1, .incomplete = true });
    const cli_snapshot: UsageSnapshot = .{ .report = &report };
    const dashboard_snapshot: UsageSnapshot = .{ .report = &report, .include_dashboard_details = true };
    const cli_json = try cli_snapshot.renderJson(alloc);
    defer alloc.free(cli_json);
    const cli = try std.json.parseFromSlice(std.json.Value, alloc, cli_json, .{});
    defer cli.deinit();
    try std.testing.expect(cli.value.object.get("session_activity") == null);
    try std.testing.expect(cli.value.object.get("origins").?.array.items[0].object.get("invocation_count") == null);
    const dashboard_json = try dashboard_snapshot.renderJson(alloc);
    defer alloc.free(dashboard_json);
    const dashboard = try std.json.parseFromSlice(std.json.Value, alloc, dashboard_json, .{});
    defer dashboard.deinit();
    try std.testing.expectEqual(@as(i64, 7), dashboard.value.object.get("session_activity").?.object.get("lines_added").?.integer);
    const origin = dashboard.value.object.get("origins").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 3), origin.get("invocation_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), origin.get("unbilled_count").?.integer);
    try std.testing.expect(origin.get("incomplete").?.bool);
    try std.testing.expect(origin.get("totals").?.object.get("spend").? == .null);
    const cli_text = try cli_snapshot.renderText(alloc);
    defer alloc.free(cli_text);
    const dashboard_text = try dashboard_snapshot.renderText(alloc);
    defer alloc.free(dashboard_text);
    try std.testing.expectEqualStrings(cli_text, dashboard_text);
    report.scope = .days_7;
    const profile_json = try dashboard_snapshot.renderJson(alloc);
    defer alloc.free(profile_json);
    const profile = try std.json.parseFromSlice(std.json.Value, alloc, profile_json, .{});
    defer profile.deinit();
    try std.testing.expect(profile.value.object.get("session_activity") == null);
}

test "update snapshot preserves version and restart facts in JSON across locales" {
    const alloc = std.testing.allocator;
    for ([_]UpdateSnapshot.Status{ .available, .up_to_date, .installed, .declined }) |status| {
        const nightly: []const u8 = if (status == .up_to_date) "0123456789ab" else "abcdef012345";
        var snapshot: UpdateSnapshot = .{
            .current_version = "0123456789ab",
            .nightly_version = nightly,
            .available = status != .up_to_date,
            .status = status,
        };
        const json = try snapshot.render(alloc, .json);
        defer alloc.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("update", parsed.value.object.get("kind").?.string);
        try std.testing.expectEqualStrings("0123456789ab", parsed.value.object.get("current_version").?.string);
        try std.testing.expectEqualStrings(nightly, parsed.value.object.get("nightly_version").?.string);
        try std.testing.expectEqualStrings(@tagName(status), parsed.value.object.get("status").?.string);
        try std.testing.expectEqual(status == .installed, parsed.value.object.get("installed").?.bool);
        try std.testing.expectEqual(status == .installed, parsed.value.object.get("restart_required").?.bool);
        for ([_]i18n.Locale{ .zh, .ja }) |locale| {
            snapshot.locale = locale;
            const localized_json = try snapshot.render(alloc, .json);
            defer alloc.free(localized_json);
            try std.testing.expectEqualStrings(json, localized_json);
        }
    }
}

test "update failure snapshot preserves structured errors without claiming installation" {
    const alloc = std.testing.allocator;
    const snapshot: UpdateSnapshot = .{
        .current_version = "unknown",
        .status = .@"error",
        .error_message = "Checksum verification failed.",
        .code = "ChecksumMismatch",
    };
    const json = try snapshot.render(alloc, .json);
    defer alloc.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ChecksumMismatch", parsed.value.object.get("code").?.string);
    try std.testing.expectEqualStrings("Checksum verification failed.", parsed.value.object.get("error").?.string);
    try std.testing.expect(parsed.value.object.get("nightly_version").? == .null);
    try std.testing.expect(!parsed.value.object.get("installed").?.bool);
    const text = try snapshot.render(alloc, .text);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "Checksum verification failed.") != null);
}
