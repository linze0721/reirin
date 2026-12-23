//! Local computer-use status snapshots.
const std = @import("std");
const builtin = @import("builtin");
const machines = @import("machines.zig");
const local_endpoint = @import("local_endpoint.zig");
const client_mod = @import("client.zig");
const protocol = @import("protocol.zig");
const config_runtime = @import("../config/config_runtime.zig");
const io_mod = @import("../shared/io.zig");
const Allocator = std.mem.Allocator;

pub const Operation = enum { status, machines };
pub const Options = struct {
    operation: Operation = .status,
    probe: bool = false,
    name: ?[]const u8 = null,
    workspace_root: ?[]const u8 = null,
    /// Live application override, applied before any probe opens its session.
    virtual_desktop: ?bool = null,
};

pub const MachineSnapshot = struct {
    name: []const u8,
    machine_id: []const u8,
    public_key_b64: []const u8,
    platform: []const u8,
    paired_at: i64,
    online: ?bool = null,
    last_seen: ?i64 = null,
    revoked: ?bool = null,
    hello: ?protocol.HelloResult = null,
    desktop: ?protocol.DesktopMode = null,
    probe_error: ?[]const u8 = null,
};

pub const Snapshot = struct {
    operation: Operation = .status,
    computer_use: bool = false,
    computer_virtual_desktop: bool = false,
    changed_machine: ?[]const u8 = null,
    probed: bool = false,
    machines: []const MachineSnapshot = &.{},
};

/// Owns all borrowed snapshot data, registry pins, config and probe sessions.
pub const Collected = struct {
    arena: std.heap.ArenaAllocator,
    registry: machines.Registry = .{},
    clients: []client_mod.Client = &.{},
    client_count: usize = 0,
    snapshot: Snapshot = .{},

    pub fn deinit(self: *Collected, _: Allocator) void {
        for (self.clients[0..self.client_count]) |*client| client.deinit();
        self.registry.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn collect(alloc: Allocator, result: *Collected, options: Options) !void {
    result.* = .{ .arena = .init(alloc), .snapshot = .{ .operation = options.operation, .probed = options.probe } };
    errdefer result.deinit(alloc);
    const arena = result.arena.allocator();
    const workspace_root = options.workspace_root orelse try io_mod.realpathAlloc(arena, ".");
    const preferences = try config_runtime.loadComputerPreferences(arena, workspace_root);
    result.snapshot.computer_use = preferences.computer_use;
    result.snapshot.computer_virtual_desktop = options.virtual_desktop orelse preferences.virtual_desktop;
    if (options.name) |name| result.snapshot.changed_machine = try arena.dupe(u8, name);
    if (!local_endpoint.supported()) return;
    const entries = try arena.alloc(MachineSnapshot, 1);
    entries[0] = .{
        .name = machines.local_machine_name,
        .machine_id = machines.local_machine_name,
        .public_key_b64 = "",
        .platform = @tagName(builtin.os.tag),
        .paired_at = 0,
    };
    result.snapshot.machines = entries;
    if (!options.probe) return;
    result.clients = try arena.alloc(client_mod.Client, 1);
    const client = &result.clients[0];
    client.* = client_mod.Client.init(alloc, .{
        .target = .{ .local = .{ .auto_launch = false } },
        .machine_id = machines.local_machine_name,
        .virtual_desktop = result.snapshot.computer_virtual_desktop,
    });
    result.client_count = 1;
    client.ensureStarted(.{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        entries[0].online = false;
        entries[0].probe_error = if (err == error.ComputerVirtualDesktopUnavailable) client_mod.virtual_desktop_unavailable_message else @errorName(err);
        return;
    };
    entries[0].online = true;
    entries[0].hello = client.hello;
    entries[0].desktop = client.hello.?.desktop orelse .real;
    entries[0].platform = @tagName(client.hello.?.platform);
}

test "computer status resolves the profile and workspace flag without prerequisites" {
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    for (std.enums.values(Operation)) |operation| {
        var initial: Collected = undefined;
        try collect(alloc, &initial, .{ .workspace_root = home.root, .operation = operation });
        defer initial.deinit(alloc);
        try std.testing.expectEqual(operation, initial.snapshot.operation);
        try std.testing.expect(!initial.snapshot.computer_use);
    }
    for ([_]bool{ true, false }) |enabled| {
        try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", if (enabled) "{\"computer_use\":true}" else "{\"computer_use\":false}");
        var profile: Collected = undefined;
        try collect(alloc, &profile, .{ .workspace_root = home.root });
        defer profile.deinit(alloc);
        try std.testing.expectEqual(enabled, profile.snapshot.computer_use);
        const expected_machines: usize = if (local_endpoint.supported()) 1 else 0;
        try std.testing.expectEqual(expected_machines, profile.snapshot.machines.len);
    }
    const workspace_profile = try std.fmt.allocPrint(alloc, "{{\"computer_use\":true,\"workspaces\":{{\"{s}\":{{\"computer_use\":false}}}}}}", .{home.root});
    defer alloc.free(workspace_profile);
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", workspace_profile);
    var workspace: Collected = undefined;
    try collect(alloc, &workspace, .{ .workspace_root = home.root });
    defer workspace.deinit(alloc);
    try std.testing.expect(!workspace.snapshot.computer_use);
}

test "computer status resolves virtual desktop without provider setup and honors live overrides" {
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const profile = try std.fmt.allocPrint(alloc, "{{\"provider\":\"fake\",\"model\":\"fake/not-configured\",\"computer_virtual_desktop\":false,\"workspaces\":{{\"{s}\":{{\"computer_virtual_desktop\":true}}}}}}", .{home.root});
    defer alloc.free(profile);
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", profile);
    var configured: Collected = undefined;
    try collect(alloc, &configured, .{ .workspace_root = home.root });
    defer configured.deinit(alloc);
    try std.testing.expect(configured.snapshot.computer_virtual_desktop);
    var live: Collected = undefined;
    try collect(alloc, &live, .{ .workspace_root = home.root, .virtual_desktop = false });
    defer live.deinit(alloc);
    try std.testing.expect(!live.snapshot.computer_virtual_desktop);
}
