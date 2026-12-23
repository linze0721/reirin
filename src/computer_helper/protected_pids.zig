//! Agents derive protection from their own machine, never controller input.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Caller owns the returned PID set. Native backends use ancestry to protect
/// terminal windows even when the terminal server owns the visible window.
pub fn discover(alloc: Allocator, io: Io) ![]u32 {
    return switch (builtin.os.tag) {
        .linux => linux(alloc, io),
        .macos => @import("platform/macos.zig").protectedPids(alloc, io),
        .windows => @import("platform/windows.zig").protectedPids(alloc, io),
        else => error.Unsupported,
    };
}

const Process = struct { pid: u32, parent: u32, reirin: bool };

fn parseStat(bytes: []const u8) !Process {
    const open = std.mem.findScalar(u8, bytes, '(') orelse return error.InvalidProcessStat;
    const close = std.mem.findScalarLast(u8, bytes, ')') orelse return error.InvalidProcessStat;
    if (close <= open) return error.InvalidProcessStat;
    const pid = try std.fmt.parseUnsigned(u32, std.mem.trim(u8, bytes[0..open], " "), 10);
    var fields = std.mem.tokenizeAny(u8, bytes[close + 1 ..], " \n");
    _ = fields.next() orelse return error.InvalidProcessStat; // state
    const parent = try std.fmt.parseUnsigned(u32, fields.next() orelse return error.InvalidProcessStat, 10);
    const name = bytes[open + 1 .. close];
    return .{ .pid = pid, .parent = parent, .reirin = std.mem.eql(u8, name, "reirin") or std.mem.eql(u8, name, "reirin-computer") };
}

fn linux(alloc: Allocator, io: Io) ![]u32 {
    const own: u32 = @intCast(std.os.linux.getpid());
    var proc = try Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true });
    defer proc.close(io);
    var processes: std.AutoHashMap(u32, Process) = .init(alloc);
    defer processes.deinit();
    var iterator = proc.iterate();
    var stat_buffer: [64]u8 = undefined;
    while (try iterator.next(io)) |entry| {
        const pid = std.fmt.parseUnsigned(u32, entry.name, 10) catch continue;
        const path = try std.fmt.bufPrint(&stat_buffer, "{d}/stat", .{pid});
        const bytes = proc.readFileAlloc(io, path, alloc, .limited(8192)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue, // Processes can exit while /proc is enumerated.
        };
        defer alloc.free(bytes);
        const process = parseStat(bytes) catch continue;
        try processes.put(pid, process);
    }
    var protected: std.AutoHashMap(u32, void) = .init(alloc);
    defer protected.deinit();
    try addAncestors(&protected, &processes, own);
    var entries = processes.valueIterator();
    while (entries.next()) |process| {
        if (process.reirin) try addAncestors(&protected, &processes, process.pid);
    }
    const pids = try alloc.alloc(u32, protected.count());
    var keys = protected.keyIterator();
    var index: usize = 0;
    while (keys.next()) |pid| : (index += 1) pids[index] = pid.*;
    std.mem.sort(u32, pids, {}, std.sort.asc(u32));
    return pids;
}

fn addAncestors(protected: *std.AutoHashMap(u32, void), processes: *const std.AutoHashMap(u32, Process), start: u32) !void {
    var pid = start;
    while (pid != 0) {
        const entry = try protected.getOrPut(pid);
        if (entry.found_existing) return;
        const process = processes.get(pid) orelse return;
        pid = process.parent;
    }
}

test "agent Linux protection parses parent after process name closing parenthesis" {
    const process = try parseStat("4321 (terminal (job)) S 123 1 1 0 0\n");
    try std.testing.expectEqual(@as(u32, 4321), process.pid);
    try std.testing.expectEqual(@as(u32, 123), process.parent);
    try std.testing.expect(!process.reirin);
    try std.testing.expect((try parseStat("8 (reirin) S 1 0 0")).reirin);
}

test "agent local protection includes reirin terminal ancestry and stops cycles" {
    const alloc = std.testing.allocator;
    var processes: std.AutoHashMap(u32, Process) = .init(alloc);
    defer processes.deinit();
    try processes.put(50, .{ .pid = 50, .parent = 40, .reirin = true });
    try processes.put(40, .{ .pid = 40, .parent = 1, .reirin = false });
    try processes.put(1, .{ .pid = 1, .parent = 1, .reirin = false });
    var protected: std.AutoHashMap(u32, void) = .init(alloc);
    defer protected.deinit();
    try addAncestors(&protected, &processes, 50);
    try std.testing.expectEqual(@as(u32, 3), protected.count());
    try std.testing.expect(protected.contains(50) and protected.contains(40) and protected.contains(1));
}
