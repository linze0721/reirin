//! Controller pins and identity. All mutations use the profile's verified,
//! private durable-state helpers; corrupt or unsafe state is never replaced.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const config_runtime = @import("../config/config_runtime.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const Allocator = std.mem.Allocator;
pub const local_machine_name = "local";

pub const Machine = struct {
    name: []const u8,
    machine_id: []const u8,
    public_key_b64: []const u8,
    platform: []const u8,
    paired_at: i64,
};
const Document = struct { machines: []const Machine = &.{} };

pub const Registry = struct {
    machines: []const Machine = &.{},
    parsed: ?std.json.Parsed(Document) = null,

    pub fn deinit(self: *Registry) void {
        if (self.parsed) |parsed| parsed.deinit();
        self.* = undefined;
    }
};

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    for (name, 0..) |byte, index| {
        if ((byte >= 'a' and byte <= 'z') or (byte >= '0' and byte <= '9')) continue;
        if (byte == '-' and index != 0) continue;
        return false;
    }
    return true;
}

pub fn isReservedName(name: []const u8) bool {
    return std.mem.eql(u8, name, local_machine_name);
}

fn validMachine(machine: Machine) bool {
    if (!validName(machine.name) or isReservedName(machine.name) or machine.machine_id.len != 18 or !std.mem.startsWith(u8, machine.machine_id, "m_") or machine.platform.len == 0 or machine.platform.len > 32 or machine.paired_at < 0) return false;
    for (machine.machine_id[2..]) |byte| if (!std.ascii.isHex(byte)) return false;
    var key: [32]u8 = undefined;
    if ((std.base64.standard.Decoder.calcSizeForSlice(machine.public_key_b64) catch return false) != key.len) return false;
    std.base64.standard.Decoder.decode(&key, machine.public_key_b64) catch return false;
    return true;
}

pub fn load(alloc: Allocator) !Registry {
    var root = (try openRoot(alloc, false)) orelse return .{};
    defer root.close();
    return readRegistry(alloc, &root);
}

fn readRegistry(alloc: Allocator, root: *io_mod.VerifiedDir) !Registry {
    const bytes = (try readPrivate(alloc, root, "machines.json", 1024 * 1024)) orelse return .{};
    defer alloc.free(bytes);
    var parsed = std.json.parseFromSlice(Document, alloc, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidMachineRegistry,
    };
    errdefer parsed.deinit();
    for (parsed.value.machines, 0..) |machine, index| {
        if (!validMachine(machine)) return error.InvalidMachineRegistry;
        for (parsed.value.machines[0..index]) |previous| {
            if (std.mem.eql(u8, previous.name, machine.name) or std.mem.eql(u8, previous.machine_id, machine.machine_id)) return error.InvalidMachineRegistry;
        }
    }
    return .{ .machines = parsed.value.machines, .parsed = parsed };
}

/// Returns the raw private X25519 key. Caller must wipe its copy after use.
pub fn identity(alloc: Allocator) ![32]u8 {
    var root = (try openRoot(alloc, true)).?;
    defer root.close();
    var lock = try io_mod.acquireTimedAdvisoryLock(&root, "registry.lock", 5000);
    defer lock.release();
    if (try readPrivate(alloc, &root, "identity", 33)) |bytes| {
        defer {
            std.crypto.secureZero(u8, @volatileCast(bytes));
            alloc.free(bytes);
        }
        if (bytes.len != 32) return error.InvalidComputerIdentity;
        return bytes[0..32].*;
    }
    var registry = try readRegistry(alloc, &root);
    defer registry.deinit();
    if (registry.machines.len != 0) return error.ComputerIdentityMissing;
    var key: [32]u8 = undefined;
    try io_mod.getIo().randomSecure(&key);
    errdefer std.crypto.secureZero(u8, @volatileCast(&key));
    try io_mod.durableReplaceVerified(alloc, &root, "identity", &key);
    return key;
}

/// Adds a new unique pin. Existing names and machine IDs are never overwritten.
pub fn add(alloc: Allocator, machine: Machine) !void {
    if (isReservedName(machine.name)) return error.ReservedMachineName;
    if (!validMachine(machine)) return error.InvalidMachine;
    var root = (try openRoot(alloc, true)).?;
    defer root.close();
    var lock = try io_mod.acquireTimedAdvisoryLock(&root, "registry.lock", 5000);
    defer lock.release();
    var registry = try readRegistry(alloc, &root);
    defer registry.deinit();
    for (registry.machines) |existing| {
        if (std.mem.eql(u8, existing.name, machine.name)) return error.MachineNameExists;
        if (std.mem.eql(u8, existing.machine_id, machine.machine_id)) return error.MachineAlreadyPaired;
    }
    const entries = try alloc.alloc(Machine, registry.machines.len + 1);
    defer alloc.free(entries);
    @memcpy(entries[0..registry.machines.len], registry.machines);
    entries[registry.machines.len] = machine;
    try writeRegistry(alloc, &root, entries);
}

/// Removes only the expected pin, so concurrent re-pairing cannot be erased.
pub fn remove(alloc: Allocator, name: []const u8, machine_id: []const u8) !void {
    var root = (try openRoot(alloc, false)) orelse return error.MachineNotFound;
    defer root.close();
    var lock = try io_mod.acquireTimedAdvisoryLock(&root, "registry.lock", 5000);
    defer lock.release();
    var registry = try readRegistry(alloc, &root);
    defer registry.deinit();
    const entries = try alloc.alloc(Machine, registry.machines.len);
    defer alloc.free(entries);
    var count: usize = 0;
    var found = false;
    for (registry.machines) |entry| {
        if (std.mem.eql(u8, entry.name, name) and std.mem.eql(u8, entry.machine_id, machine_id)) {
            found = true;
        } else {
            entries[count] = entry;
            count += 1;
        }
    }
    if (!found) return error.MachineNotFound;
    try writeRegistry(alloc, &root, entries[0..count]);
}

fn writeRegistry(alloc: Allocator, root: *io_mod.VerifiedDir, entries: []const Machine) !void {
    const bytes = try std.json.Stringify.valueAlloc(alloc, Document{ .machines = entries }, .{});
    defer alloc.free(bytes);
    try io_mod.durableReplaceVerified(alloc, root, "machines.json", bytes);
}

fn openRoot(alloc: Allocator, create: bool) !?io_mod.VerifiedDir {
    var paths = try config_runtime.discoverPaths(alloc, ".");
    defer paths.deinit(alloc);
    const home = paths.home_dir orelse return error.HomeNotSet;
    var home_dir: io_mod.VerifiedDir = .{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), home, .{ .iterate = true }) };
    defer home_dir.close();
    var profile = (try openChild(&home_dir, profile_paths.root_dir_name, create)) orelse return null;
    defer profile.close();
    return openChild(&profile, "computer", create);
}

fn openChild(parent: *io_mod.VerifiedDir, name: []const u8, create: bool) !?io_mod.VerifiedDir {
    if (create) return try io_mod.openOrCreateVerifiedPrivateDir(parent, name);
    return .{ .dir = parent.dir.openDir(io_mod.getIo(), name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.NotDir, error.SymLinkLoop => return error.DurablePathUnsafe,
        else => return err,
    } };
}

fn readPrivate(alloc: Allocator, root: *io_mod.VerifiedDir, name: []const u8, limit: usize) !?[]u8 {
    var file = io_mod.openFileNoFollow(root.dir, name, .{ .allow_directory = false, .follow_symlinks = false, .resolve_beneath = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.NotDir, error.IsDir, error.SymLinkLoop => return error.DurablePathUnsafe,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
    if (builtin.os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o600) return error.PrivateStatePermissionsUnsupported;
    return try io_mod.readFileToEnd(alloc, &file, limit);
}

test "computer machine names enforce the pairing namespace" {
    for ([_][]const u8{ "a", "buildbox", "a-", "0", "01234567890123456789012345678901" }) |name| try std.testing.expect(validName(name));
    for ([_][]const u8{ "", "-box", "Buildbox", "a_b", "a/b", "a b", "012345678901234567890123456789012" }) |name| try std.testing.expect(!validName(name));
}

test "computer machine namespace reserves local for built-in local machine while keeping validName true" {
    try std.testing.expect(validName(local_machine_name));
    try std.testing.expect(isReservedName(local_machine_name));
    try std.testing.expect(!isReservedName("buildbox"));
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try std.testing.expectError(error.ReservedMachineName, add(alloc, .{
        .name = local_machine_name,
        .machine_id = "m_0123456789abcdef",
        .public_key_b64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        .platform = "linux",
        .paired_at = 1,
    }));
    var root = (try openRoot(alloc, true)).?;
    defer root.close();
    const reserved_json = "{\"machines\":[{\"name\":\"local\",\"machine_id\":\"m_0123456789abcdef\",\"public_key_b64\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\",\"platform\":\"linux\",\"paired_at\":1}]}";
    try io_mod.durableReplaceVerified(alloc, &root, "machines.json", reserved_json);
    try std.testing.expectError(error.InvalidMachineRegistry, load(alloc));
}

test "computer registry persists private identity and pins without overwriting" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var first = try identity(alloc);
    defer std.crypto.secureZero(u8, @volatileCast(&first));
    var second = try identity(alloc);
    defer std.crypto.secureZero(u8, @volatileCast(&second));
    try std.testing.expectEqualSlices(u8, &first, &second);
    const machine: Machine = .{ .name = "buildbox", .machine_id = "m_0123456789abcdef", .public_key_b64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", .platform = "unknown", .paired_at = 1 };
    try add(alloc, machine);
    try std.testing.expectError(error.MachineNameExists, add(alloc, machine));
    var registry = try load(alloc);
    defer registry.deinit();
    try std.testing.expectEqual(@as(usize, 1), registry.machines.len);
    try std.testing.expectEqualStrings(machine.name, registry.machines[0].name);
    var root = (try openRoot(alloc, false)).?;
    defer root.close();
    for ([_][]const u8{ "identity", "machines.json" }) |name| {
        const stat = try root.dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false });
        if (builtin.os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
    try remove(alloc, machine.name, machine.machine_id);
    var empty = try load(alloc);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.machines.len);
}

test "computer registry rejects malformed state without replacing it" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var root = (try openRoot(alloc, true)).?;
    defer root.close();
    const malformed = "{\"machines\":[{\"name\":\"Bad\",\"machine_id\":\"m_0123456789abcdef\",\"public_key_b64\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\",\"platform\":\"linux\",\"paired_at\":1}]}";
    try io_mod.durableReplaceVerified(alloc, &root, "machines.json", malformed);
    try std.testing.expectError(error.InvalidMachineRegistry, load(alloc));
    try std.testing.expectError(error.InvalidMachineRegistry, add(alloc, .{ .name = "valid", .machine_id = "m_fedcba9876543210", .public_key_b64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", .platform = "unknown", .paired_at = 1 }));
    const bytes = (try readPrivate(alloc, &root, "machines.json", 1024 * 1024)).?;
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings(malformed, bytes);
    try io_mod.durableReplaceVerified(alloc, &root, "identity", "not-a-private-key");
    try std.testing.expectError(error.InvalidComputerIdentity, identity(alloc));
}

test "computer registry refuses readable-by-other-users pins" {
    if (builtin.os.tag == .windows) return @import("test_tier").skip(.platform_unsupported, "private pin permissions require POSIX modes");
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try add(alloc, .{ .name = "buildbox", .machine_id = "m_0123456789abcdef", .public_key_b64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", .platform = "unknown", .paired_at = 1 });
    var root = (try openRoot(alloc, false)).?;
    defer root.close();
    var file = try root.dir.openFile(io_mod.getIo(), "machines.json", .{});
    defer file.close(io_mod.getIo());
    try file.setPermissions(io_mod.getIo(), .fromMode(0o644));
    try std.testing.expectError(error.PrivateStatePermissionsUnsupported, load(alloc));
}

test "computer identity is not silently replaced while machines remain paired" {
    try @import("test_tier").requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var key = try identity(alloc);
    defer std.crypto.secureZero(u8, @volatileCast(&key));
    try add(alloc, .{ .name = "buildbox", .machine_id = "m_0123456789abcdef", .public_key_b64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", .platform = "unknown", .paired_at = 1 });
    var root = (try openRoot(alloc, false)).?;
    defer root.close();
    try root.dir.deleteFile(io_mod.getIo(), "identity");
    try std.testing.expectError(error.ComputerIdentityMissing, identity(alloc));
}
