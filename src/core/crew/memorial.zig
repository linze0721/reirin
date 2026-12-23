//! Child-authored current-work self-description. Identity and outcome are host facts.
const std = @import("std");
const model = @import("model.zig");
const session_layout = @import("../session/session_layout.zig");
const session = @import("../session/session.zig");

pub const Outcome = enum { completed, failed, cancelled, interrupted };
pub const Report = struct {
    cause: model.Text(96) = .{},
    bio: model.Text(192) = .{},
    last_words: model.Text(96) = .{},

    pub fn init(cause: []const u8, bio: []const u8, last_words: []const u8) error{InvalidMemorial}!Report {
        try validateField(cause, 24, 96);
        try validateField(bio, 48, 192);
        try validateField(last_words, 24, 96);
        return .{ .cause = .init(cause), .bio = .init(bio), .last_words = .init(last_words) };
    }

    pub fn jsonStringify(self: Report, writer: *std.json.Stringify) !void {
        try writer.write(.{ .cause = self.cause.slice(), .bio = self.bio.slice(), .last_words = self.last_words.slice() });
    }

    pub fn parse(value: std.json.Value) !Report {
        const object = try exactObject(value, &.{ "cause", "bio", "last_words" });
        return init(try string(object, "cause"), try string(object, "bio"), try string(object, "last_words"));
    }
};

pub const Entry = struct {
    parent_id: model.Text(255) = .{},
    child_id: model.Text(255) = .{},
    name: model.Text(64) = .{},
    root_turn_id: u64 = 0,
    work_id: model.Text(255) = .{},
    work_generation: u64 = 0,
    ended_at_ms: ?i64 = null,
    outcome: Outcome,
    report: ?Report = null,

    pub fn sameIdentity(self: *const Entry, parent_id: []const u8, child_id: []const u8) bool {
        return std.mem.eql(u8, self.parent_id.slice(), parent_id) and
            std.mem.eql(u8, self.child_id.slice(), child_id);
    }

    pub fn jsonStringify(self: Entry, writer: *std.json.Stringify) !void {
        try writer.write(.{
            .parent_id = self.parent_id.slice(),
            .child_id = self.child_id.slice(),
            .name = self.name.slice(),
            .root_turn_id = self.root_turn_id,
            .work_id = self.work_id.slice(),
            .work_generation = self.work_generation,
            .ended_at_ms = self.ended_at_ms,
            .outcome = self.outcome,
            .report = self.report,
        });
    }

    pub fn parse(value: std.json.Value) !Entry {
        const object = try exactObject(value, &.{ "parent_id", "child_id", "name", "root_turn_id", "work_id", "work_generation", "ended_at_ms", "outcome", "report" });
        const parent = try string(object, "parent_id");
        const child = try string(object, "child_id");
        const work = try string(object, "work_id");
        session_layout.validateSessionId(parent) catch return error.InvalidMemorial;
        session_layout.validateSessionId(child) catch return error.InvalidMemorial;
        session.validateWorkId(work) catch return error.InvalidMemorial;
        const name = try string(object, "name");
        if (name.len > 64 or !std.unicode.utf8ValidateSlice(name)) return error.InvalidMemorial;
        const ended = object.get("ended_at_ms").?;
        if (ended != .null and ended != .integer) return error.InvalidMemorial;
        const report = object.get("report").?;
        return .{
            .parent_id = .init(parent),
            .child_id = .init(child),
            .name = .init(name),
            .work_id = .init(work),
            .root_turn_id = try unsigned(object, "root_turn_id"),
            .work_generation = try unsigned(object, "work_generation"),
            .ended_at_ms = if (ended == .integer) ended.integer else null,
            .outcome = std.meta.stringToEnum(Outcome, try string(object, "outcome")) orelse return error.InvalidMemorial,
            .report = if (report == .null) null else try Report.parse(report),
        };
    }

    pub fn eql(self: *const Entry, other: *const Entry) bool {
        if (!self.sameIdentity(other.parent_id.slice(), other.child_id.slice()) or
            !std.mem.eql(u8, self.name.slice(), other.name.slice()) or !std.mem.eql(u8, self.work_id.slice(), other.work_id.slice()) or
            self.root_turn_id != other.root_turn_id or self.work_generation != other.work_generation or
            self.ended_at_ms != other.ended_at_ms or self.outcome != other.outcome or (self.report == null) != (other.report == null)) return false;
        if (self.report) |report| {
            const rhs = other.report.?;
            return std.mem.eql(u8, report.cause.slice(), rhs.cause.slice()) and std.mem.eql(u8, report.bio.slice(), rhs.bio.slice()) and std.mem.eql(u8, report.last_words.slice(), rhs.last_words.slice());
        }
        return true;
    }
};

pub fn validateField(value: []const u8, max_scalars: usize, max_bytes: usize) error{InvalidMemorial}!void {
    if (value.len == 0 or value.len > max_bytes) return error.InvalidMemorial;
    const view = std.unicode.Utf8View.init(value) catch return error.InvalidMemorial;
    var iter = view.iterator();
    var scalars: usize = 0;
    var nonblank = false;
    while (iter.nextCodepoint()) |cp| {
        // Reject C0/C1 controls, line separators, bidi controls and terminal escapes.
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or cp == 0x2028 or cp == 0x2029 or
            (cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069))
            return error.InvalidMemorial;
        scalars += 1;
        if (scalars > max_scalars) return error.InvalidMemorial;
        if (cp != 0x20 and cp != 0xa0 and cp != 0x1680 and !(cp >= 0x2000 and cp <= 0x200a) and
            cp != 0x202f and cp != 0x205f and cp != 0x3000)
            nonblank = true;
    }
    if (!nonblank) return error.InvalidMemorial;
}

fn exactObject(value: std.json.Value, fields: []const []const u8) !std.json.ObjectMap {
    if (value != .object or value.object.count() != fields.len) return error.InvalidMemorial;
    for (fields) |field| if (!value.object.contains(field)) return error.InvalidMemorial;
    return value.object;
}

fn string(object: std.json.ObjectMap, field: []const u8) ![]const u8 {
    const value = object.get(field).?;
    return if (value == .string) value.string else error.InvalidMemorial;
}

fn unsigned(object: std.json.ObjectMap, field: []const u8) !u64 {
    const value = object.get(field).?;
    return switch (value) {
        .integer => if (value.integer >= 0) @intCast(value.integer) else error.InvalidMemorial,
        .number_string => std.fmt.parseInt(u64, value.number_string, 10) catch error.InvalidMemorial,
        else => error.InvalidMemorial,
    };
}

test "memorial report enforces scalar byte and single-line limits" {
    _ = try Report.init("任务完成", "修好持久化", "再会");
    try std.testing.expectError(error.InvalidMemorial, Report.init("", "bio", "bye"));
    try std.testing.expectError(error.InvalidMemorial, Report.init("cause", " \u{3000}", "bye"));
    try std.testing.expectError(error.InvalidMemorial, Report.init("cause\nforged", "bio", "bye"));
    try std.testing.expectError(error.InvalidMemorial, Report.init("cause", "bio", "\x1b[31m"));
    try std.testing.expectError(error.InvalidMemorial, Report.init("cause", "bio", "\u{2028}"));
    try std.testing.expectError(error.InvalidMemorial, Report.init("a" ** 25, "bio", "bye"));
    _ = try Report.init("好" ** 24, "好" ** 48, "好" ** 24);
    try std.testing.expectError(error.InvalidMemorial, Report.init("好" ** 25, "bio", "bye"));
}
