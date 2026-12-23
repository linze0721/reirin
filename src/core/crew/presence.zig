//! Shared map presence and timing rules for crew snapshots and views.
const std = @import("std");
const model = @import("model.zig");

/// Map presence is independent of the full Party/history roster.
pub fn mapVisible(employee: *const model.Employee) bool {
    return switch (employee.kind) {
        .subagent_named, .subagent_run => isWorking(employee.state),
        else => employee.state != .off,
    };
}

pub fn isWorking(state: model.State) bool {
    return state == .thinking or state == .tool or state == .awaiting;
}

/// Elapsed work time; settled work keeps its final duration.
pub fn elapsedMs(employee: *const model.Employee, now_wall_ms: i64) ?u64 {
    if (employee.started_ms == 0) return null;
    const end = if (employee.ended_ms != 0) employee.ended_ms else now_wall_ms;
    if (end < employee.started_ms) return null;
    return @intCast(end - employee.started_ms);
}

pub const Facility = struct {
    id: model.Room,
    /// Indices into the source roster, in roster order; only map-visible employees.
    indices: [model.max_employees]u8 = undefined,
    len: u8 = 0,
    /// Work effects run only for a map-visible occupant using a tool.
    working: bool = false,

    pub fn employeeIndices(self: *const Facility) []const u8 {
        return self.indices[0..self.len];
    }
};

/// Exactly one entry per model.Room, in enum order; no allocation or borrowed output.
pub fn facilities(roster: *const model.Roster) [std.enums.values(model.Room).len]Facility {
    var result: [std.enums.values(model.Room).len]Facility = undefined;
    for (std.enums.values(model.Room), &result) |room, *facility| facility.* = .{ .id = room };
    for (roster.slice(), 0..) |*employee, index| {
        if (!mapVisible(employee)) continue;
        const facility = &result[@intFromEnum(employee.room)];
        facility.indices[facility.len] = @intCast(index);
        facility.len += 1;
        facility.working = facility.working or employee.state == .tool;
    }
    return result;
}

test "crew map presence and facility occupancy keep terminal subagents off the map" {
    var roster: model.Roster = .{};
    for (std.enums.values(model.Kind)) |kind| {
        for (std.enums.values(model.State)) |state| {
            const employee: model.Employee = .{ .kind = kind, .state = state };
            const side_or_main = kind != .subagent_named and kind != .subagent_run;
            try std.testing.expectEqual(if (side_or_main) state != .off else isWorking(state), mapVisible(&employee));
        }
    }
    roster.append(.{ .kind = .main, .key = .init("main"), .state = .thinking });
    roster.append(.{ .kind = .planner, .key = .init("planner"), .state = .off });
    roster.append(.{ .kind = .subagent_named, .key = .init("agent:done"), .state = .done, .room = .workshop });
    roster.append(.{ .kind = .subagent_run, .key = .init("run:1"), .state = .tool, .room = .workshop });
    roster.append(.{ .kind = .subagent_named, .key = .init("agent:ask"), .state = .awaiting, .room = .approval_desk });
    const rooms = facilities(&roster);
    try std.testing.expectEqual(@as(usize, 6), rooms.len);
    for (std.enums.values(model.Room), &rooms) |room, *facility| try std.testing.expectEqual(room, facility.id);
    try std.testing.expectEqualSlices(u8, &.{0}, rooms[@intFromEnum(model.Room.bullpen)].employeeIndices());
    try std.testing.expectEqualSlices(u8, &.{3}, rooms[@intFromEnum(model.Room.workshop)].employeeIndices());
    try std.testing.expectEqualSlices(u8, &.{4}, rooms[@intFromEnum(model.Room.approval_desk)].employeeIndices());
    try std.testing.expect(rooms[@intFromEnum(model.Room.workshop)].working);
    try std.testing.expect(!rooms[@intFromEnum(model.Room.bullpen)].working);
    try std.testing.expect(!rooms[@intFromEnum(model.Room.approval_desk)].working);
}

test "crew elapsed time uses observed end and rejects unknown or reversed clocks" {
    var employee: model.Employee = .{ .kind = .subagent_run };
    try std.testing.expectEqual(@as(?u64, null), elapsedMs(&employee, 5000));
    employee.started_ms = 1000;
    try std.testing.expectEqual(@as(?u64, null), elapsedMs(&employee, 999));
    try std.testing.expectEqual(@as(?u64, 4000), elapsedMs(&employee, 5000));
    employee.ended_ms = 3000;
    try std.testing.expectEqual(@as(?u64, 2000), elapsedMs(&employee, 5000));
    employee.ended_ms = 999;
    try std.testing.expectEqual(@as(?u64, null), elapsedMs(&employee, 5000));
}
