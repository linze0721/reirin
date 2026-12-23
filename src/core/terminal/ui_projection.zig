const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const contracts = @import("contracts.zig");

const Allocator = std.mem.Allocator;

pub const Row = struct {
    session_id: []u8,
    label: []u8,
    lifecycle: contracts.Lifecycle,
    attention: contracts.AttentionState,
    backend: contracts.Backend,

    fn deinit(self: *Row, alloc: Allocator) void {
        mem_utils.free(alloc, self.label);
        mem_utils.free(alloc, self.session_id);
        self.* = undefined;
    }
};

pub const Snapshot = struct {
    alloc: Allocator,
    rows: []Row,

    pub fn deinit(self: *Snapshot) void {
        for (self.rows) |*row| row.deinit(self.alloc);
        mem_utils.free(self.alloc, self.rows);
        self.* = undefined;
    }
};

/// Work that continues without the foreground: background terminal sessions,
/// background root turns, running subagent children, the active session
/// review, the active retro and the active
/// plan, counted separately so their IDs never mix. `count` is their sum
/// and each child counts once, never per tool. `backgroundStatus` fills
/// terminals and root turns; the app runtime adds `subagents`, `review`,
/// `retro` and `plan` with `count` and `running` from
/// one frame's facts.
pub const BackgroundStatus = struct {
    count: usize = 0,
    running: bool = false,
    terminal_sessions: usize = 0,
    root_turns: usize = 0,
    subagents: usize = 0,
    /// 1 while a session review is queued or running; settled reviews stay out.
    review: usize = 0,
    /// 1 while a `/retro` run gathers or proposes; Ctrl+O does not list it.
    retro: usize = 0,
    /// 1 while a `/plan` run researches or plans; Ctrl+O does not list it.
    plan: usize = 0,
};

pub fn backgroundStatus(rows: []const Row, root_turns: usize) BackgroundStatus {
    var result: BackgroundStatus = .{ .root_turns = root_turns };
    for (rows) |row| {
        if (row.lifecycle != .running or row.attention.attention != .background) {
            continue;
        }
        result.terminal_sessions += 1;
    }
    result.count = result.terminal_sessions + result.root_turns;
    result.running = result.count > 0;
    return result;
}

pub const Store = struct {
    rows: std.ArrayList(Row) = .empty,

    pub fn deinit(self: *Store, alloc: Allocator) void {
        for (self.rows.items) |*row| row.deinit(alloc);
        self.rows.deinit(alloc);
        self.* = .{};
    }

    pub fn observe(
        self: *Store,
        alloc: Allocator,
        request: contracts.ActionRequest,
        result: contracts.Result,
    ) !void {
        const success = switch (result) {
            .success => |value| value,
            .failure => return,
        };
        switch (success) {
            .list => |value| switch (request) {
                .list => |filters| if (filters.task_id == null and
                    filters.workspace_root == null and filters.lifecycle == null and
                    filters.backend == null)
                {
                    try self.replaceAll(alloc, value.sessions);
                } else for (value.sessions) |facts| {
                    try self.upsert(alloc, facts, null);
                },
                else => unreachable,
            },
            .inspect => |value| try self.upsert(
                alloc,
                value.session,
                value.command orelse value.shell,
            ),
            .start => |value| try self.upsert(alloc, value.session, labelFromRequest(request)),
            .read => |value| try self.upsert(alloc, value.session, null),
            .screen => |value| try self.upsert(alloc, value.session, null),
            .write => |value| try self.upsert(alloc, value.session, null),
            .wait => |value| try self.upsert(alloc, value.session, null),
            .resize => |value| try self.upsert(alloc, value.session, null),
            .signal => |value| try self.upsert(alloc, value.session, null),
            .close => |value| try self.upsert(alloc, value.session, null),
        }
    }

    pub fn snapshot(self: *const Store, alloc: Allocator) !Snapshot {
        const rows = try alloc.alloc(Row, self.rows.items.len);
        var initialized: usize = 0;
        errdefer {
            for (rows[0..initialized]) |*row| row.deinit(alloc);
            mem_utils.free(alloc, rows);
        }
        for (self.rows.items, rows) |source, *target| {
            const session_id = try mem_utils.dupe(alloc, source.session_id);
            errdefer mem_utils.free(alloc, session_id);
            target.* = .{
                .session_id = session_id,
                .label = try mem_utils.dupe(alloc, source.label),
                .lifecycle = source.lifecycle,
                .attention = source.attention,
                .backend = source.backend,
            };
            initialized += 1;
        }
        return .{ .alloc = alloc, .rows = rows };
    }

    fn replaceAll(
        self: *Store,
        alloc: Allocator,
        sessions: []const contracts.SessionFacts,
    ) !void {
        var replacement: Store = .{};
        errdefer replacement.deinit(alloc);
        for (sessions) |facts| {
            var label: ?[]const u8 = null;
            for (self.rows.items) |row| {
                if (std.mem.eql(u8, row.session_id, facts.session_id)) {
                    label = row.label;
                    break;
                }
            }
            try replacement.upsert(alloc, facts, label);
        }
        var previous = self.*;
        self.* = replacement;
        previous.deinit(alloc);
    }

    fn upsert(
        self: *Store,
        alloc: Allocator,
        facts: contracts.SessionFacts,
        label: ?[]const u8,
    ) !void {
        for (self.rows.items) |*row| {
            if (!std.mem.eql(u8, row.session_id, facts.session_id)) continue;
            if (label) |value| {
                const replacement = try mem_utils.dupe(alloc, value);
                mem_utils.free(alloc, row.label);
                row.label = replacement;
            }
            row.lifecycle = facts.lifecycle;
            row.attention = facts.attention;
            row.backend = facts.backend;
            return;
        }
        const session_id = try mem_utils.dupe(alloc, facts.session_id);
        errdefer mem_utils.free(alloc, session_id);
        const display = label orelse facts.session_id;
        const display_copy = try mem_utils.dupe(alloc, display);
        errdefer mem_utils.free(alloc, display_copy);
        try self.rows.append(alloc, .{
            .session_id = session_id,
            .label = display_copy,
            .lifecycle = facts.lifecycle,
            .attention = facts.attention,
            .backend = facts.backend,
        });
    }
};

fn labelFromRequest(request: contracts.ActionRequest) ?[]const u8 {
    return switch (request) {
        .start => |value| value.command orelse switch (value.shell) {
            .user_login => "interactive shell",
            .executable => |shell| shell.path,
        },
        else => null,
    };
}

fn checkUpsertAllocationFailures(alloc: Allocator) !void {
    var store: Store = .{};
    defer store.deinit(alloc);
    try store.upsert(
        alloc,
        testFacts("terminal-a", .running),
        "display label",
    );
}

test "upsert releases owned row fields on every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkUpsertAllocationFailures,
        .{},
    );
}

fn testFacts(
    session_id: []const u8,
    lifecycle: contracts.Lifecycle,
) contracts.SessionFacts {
    return .{
        .session_id = session_id,
        .lifecycle = lifecycle,
        .attention = .{},
        .backend = .native,
        .output_cursor = .{ .segment = 1, .offset = 0 },
        .screen_recovery = .{ .unavailable = .missing },
    };
}
