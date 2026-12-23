const std = @import("std");
const test_tier = @import("test_tier");
const test_env = @import("../shared/test_env.zig");
const builtin = @import("builtin");
const mcp_auth = @import("mcp_auth.zig");
const native_keychain = @import("../hosts/native_keychain.zig");
const test_config = @import("../config/test_config.zig");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const secret = @import("../auth/secret.zig");
const json_comparison = @import("../shared/json_comparison.zig");

const Allocator = std.mem.Allocator;
const schema_version: i64 = 1;
const max_store_bytes: usize = 1024 * 1024;
const lock_file_name = "credentials.lock";
const lock_deadline_ms: u64 = 2_000;

const StorageBackend = enum {
    profile_file,
    macos_keychain,
};

const ReadDecision = enum {
    use_profile_file,
    migrate_profile_file,
    read_keychain,
};

const KeychainError = Allocator.Error || native_keychain.Error;

const KeychainBackend = struct {
    context: ?*anyopaque = null,
    load_fn: *const fn (
        ?*anyopaque,
        Allocator,
        ?*const std.atomic.Value(bool),
    ) KeychainError!?[]u8,
    store_fn: *const fn (
        ?*anyopaque,
        []const u8,
        ?*const std.atomic.Value(bool),
    ) KeychainError!void,
    delete_fn: *const fn (?*anyopaque, Allocator) KeychainError!bool,

    fn load(
        self: KeychainBackend,
        alloc: Allocator,
        cancel_flag: ?*const std.atomic.Value(bool),
    ) KeychainError!?[]u8 {
        return self.load_fn(self.context, alloc, cancel_flag);
    }

    fn store(
        self: KeychainBackend,
        value: []const u8,
        cancel_flag: ?*const std.atomic.Value(bool),
    ) KeychainError!void {
        return self.store_fn(self.context, value, cancel_flag);
    }

    fn delete(self: KeychainBackend, alloc: Allocator) KeychainError!bool {
        return self.delete_fn(self.context, alloc);
    }
};

const native_keychain_backend: KeychainBackend = .{
    .load_fn = nativeKeychainLoad,
    .store_fn = nativeKeychainStore,
    .delete_fn = nativeKeychainDelete,
};

fn nativeKeychainLoad(
    _: ?*anyopaque,
    alloc: Allocator,
    cancel_flag: ?*const std.atomic.Value(bool),
) KeychainError!?[]u8 {
    return if (cancel_flag) |flag|
        native_keychain.loadMcpCredentialsCancellable(alloc, flag)
    else
        native_keychain.loadMcpCredentials(alloc);
}

fn nativeKeychainStore(
    _: ?*anyopaque,
    value: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) KeychainError!void {
    return if (cancel_flag) |flag|
        native_keychain.storeMcpCredentialsCancellable(value, flag)
    else
        native_keychain.storeMcpCredentials(value);
}

fn nativeKeychainDelete(_: ?*anyopaque, alloc: Allocator) KeychainError!bool {
    return native_keychain.deleteMcpCredentials(alloc);
}

fn selectStorageBackend(
    os_tag: std.Target.Os.Tag,
    keychain_disabled: bool,
    keychain_available: bool,
) StorageBackend {
    if (os_tag == .macos and !keychain_disabled and keychain_available) {
        return .macos_keychain;
    }
    return .profile_file;
}

fn storageBackend(
    alloc: Allocator,
    cancel_flag: ?*const std.atomic.Value(bool),
) !StorageBackend {
    const disabled = native_keychain.isDisabled();
    const available = if (builtin.os.tag == .macos and !disabled) blk: {
        break :blk if (cancel_flag) |flag|
            try native_keychain.userDefaultKeychainAvailableCancellable(alloc, flag)
        else
            try native_keychain.userDefaultKeychainAvailable(alloc);
    } else false;
    return selectStorageBackend(builtin.os.tag, disabled, available);
}

fn selectReadDecision(
    backend: StorageBackend,
    profile_file_present: bool,
) ReadDecision {
    return switch (backend) {
        .profile_file => .use_profile_file,
        .macos_keychain => if (profile_file_present)
            .migrate_profile_file
        else
            .read_keychain,
    };
}

const SaveResult = struct {
    repaired_entries: usize = 0,
};

const DeleteResult = struct {
    removed: usize = 0,
    repaired_entries: usize = 0,
};

const StoredCredential = struct {
    server_identity: []u8,
    credentials: mcp_auth.Credentials,

    fn deinit(self: *StoredCredential, alloc: Allocator) void {
        mem_utils.free(alloc, self.server_identity);
        self.credentials.deinit(alloc);
        self.* = undefined;
    }
};

const Store = struct {
    credentials: std.ArrayList(StoredCredential) = .empty,
    rejected_entries: usize = 0,

    fn deinit(self: *Store, alloc: Allocator) void {
        for (self.credentials.items) |*entry| entry.deinit(alloc);
        self.credentials.deinit(alloc);
        self.* = .{};
    }
};

const LockedDir = struct {
    dir: io_mod.VerifiedDir,
    lock: io_mod.TimedAdvisoryLock,

    fn deinit(self: *LockedDir) void {
        self.lock.release();
        self.dir.close();
        self.* = undefined;
    }
};

pub fn load(
    alloc: Allocator,
    server_identity: []const u8,
    endpoint: []const u8,
    configured_resource: ?[]const u8,
    configured_issuer: ?[]const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !?mcp_auth.Credentials {
    const backend = try storageBackend(alloc, cancel_flag);
    var locked = (try openLockedDirForRead(
        backend,
        cancel_flag,
    )) orelse return null;
    defer locked.deinit();
    var store = try loadStore(
        alloc,
        &locked.dir,
        backend,
        native_keychain_backend,
        cancel_flag,
    );
    defer store.deinit(alloc);

    const canonical_endpoint = try mcp_auth.canonicalResource(alloc, endpoint);
    defer mem_utils.free(alloc, canonical_endpoint);
    const canonical_resource = if (configured_resource) |value|
        try mcp_auth.canonicalResource(alloc, value)
    else
        null;
    defer if (canonical_resource) |value| mem_utils.free(alloc, value);

    var matched: ?*const StoredCredential = null;
    for (store.credentials.items) |*entry| {
        if (!std.mem.eql(u8, entry.server_identity, server_identity) or
            !std.mem.eql(u8, entry.credentials.endpoint, canonical_endpoint))
        {
            continue;
        }
        if (canonical_resource) |resource| {
            if (!std.mem.eql(u8, entry.credentials.resource, resource)) continue;
        }
        if (configured_issuer) |issuer| {
            if (!std.mem.eql(u8, entry.credentials.issuer, issuer)) continue;
        }
        if (matched != null) return null;
        matched = entry;
    }
    return if (matched) |entry| try entry.credentials.clone(alloc) else null;
}

pub fn save(
    alloc: Allocator,
    server_identity: []const u8,
    credentials: mcp_auth.Credentials,
) !SaveResult {
    const backend = try storageBackend(alloc, null);
    var locked = try openOrCreateLockedDir(null);
    defer locked.deinit();
    var store = try loadStore(alloc, &locked.dir, backend, native_keychain_backend, null);
    defer store.deinit(alloc);

    var replacement = StoredCredential{
        .server_identity = try mem_utils.dupe(alloc, server_identity),
        .credentials = try credentials.clone(alloc),
    };
    var transferred = false;
    errdefer if (!transferred) replacement.deinit(alloc);

    for (store.credentials.items) |*entry| {
        if (!sameIdentity(entry.*, server_identity, credentials)) continue;
        entry.deinit(alloc);
        entry.* = replacement;
        transferred = true;
        try writeStore(alloc, &locked.dir, store, backend, native_keychain_backend);
        return .{ .repaired_entries = store.rejected_entries };
    }
    try store.credentials.append(alloc, replacement);
    transferred = true;
    try writeStore(alloc, &locked.dir, store, backend, native_keychain_backend);
    return .{ .repaired_entries = store.rejected_entries };
}

pub fn delete(
    alloc: Allocator,
    server_identity: []const u8,
    endpoint: []const u8,
) !DeleteResult {
    const backend = try storageBackend(alloc, null);
    var locked = (try openLockedDirForRead(backend, null)) orelse return .{};
    defer locked.deinit();
    var store = try loadStore(alloc, &locked.dir, backend, native_keychain_backend, null);
    defer store.deinit(alloc);
    const canonical_endpoint = try mcp_auth.canonicalResource(alloc, endpoint);
    defer mem_utils.free(alloc, canonical_endpoint);

    var removed: usize = 0;
    var index: usize = store.credentials.items.len;
    while (index > 0) {
        index -= 1;
        const entry = store.credentials.items[index];
        if (!std.mem.eql(u8, entry.server_identity, server_identity) or
            !std.mem.eql(u8, entry.credentials.endpoint, canonical_endpoint))
        {
            continue;
        }
        var deleted = store.credentials.orderedRemove(index);
        deleted.deinit(alloc);
        removed += 1;
    }
    if (removed == 0 and store.rejected_entries == 0) return .{};
    if (store.credentials.items.len == 0) {
        try clearStore(alloc, &locked.dir, backend, native_keychain_backend);
    } else {
        try writeStore(alloc, &locked.dir, store, backend, native_keychain_backend);
    }
    return .{
        .removed = removed,
        .repaired_entries = store.rejected_entries,
    };
}

fn sameIdentity(
    entry: StoredCredential,
    server_identity: []const u8,
    credentials: mcp_auth.Credentials,
) bool {
    return std.mem.eql(u8, entry.server_identity, server_identity) and
        std.mem.eql(u8, entry.credentials.endpoint, credentials.endpoint) and
        std.mem.eql(u8, entry.credentials.resource, credentials.resource) and
        std.mem.eql(u8, entry.credentials.issuer, credentials.issuer);
}

fn openOrCreateLockedDir(
    cancel_flag: ?*const std.atomic.Value(bool),
) !LockedDir {
    const home = io_mod.getenv("HOME") orelse return error.HomeNotSet;
    var home_dir = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), home, .{ .iterate = true }),
    };
    defer home_dir.close();
    var root = try io_mod.openOrCreateVerifiedPrivateDir(
        &home_dir,
        profile_paths.root_dir_name,
    );
    defer root.close();
    var credentials_dir = try io_mod.openOrCreateVerifiedPrivateDir(
        &root,
        profile_paths.mcp_credentials_dir_name,
    );
    errdefer credentials_dir.close();
    var lock = if (cancel_flag) |flag|
        try io_mod.acquireTimedAdvisoryLockCancellable(
            &credentials_dir,
            lock_file_name,
            lock_deadline_ms,
            flag,
        )
    else
        try io_mod.acquireTimedAdvisoryLock(
            &credentials_dir,
            lock_file_name,
            lock_deadline_ms,
        );
    errdefer lock.release();
    return .{ .dir = credentials_dir, .lock = lock };
}

fn openExistingLockedDir(
    cancel_flag: ?*const std.atomic.Value(bool),
) !?LockedDir {
    const home = io_mod.getenv("HOME") orelse return error.HomeNotSet;
    var home_dir = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), home, .{
            .iterate = true,
        }),
    };
    defer home_dir.close();
    var root = openExistingPrivateChild(
        &home_dir,
        profile_paths.root_dir_name,
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer root.close();
    var credentials_dir = openExistingPrivateChild(
        &root,
        profile_paths.mcp_credentials_dir_name,
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    errdefer credentials_dir.close();
    var lock = if (cancel_flag) |flag|
        try io_mod.acquireTimedAdvisoryLockCancellable(
            &credentials_dir,
            lock_file_name,
            lock_deadline_ms,
            flag,
        )
    else
        try io_mod.acquireTimedAdvisoryLock(
            &credentials_dir,
            lock_file_name,
            lock_deadline_ms,
        );
    errdefer lock.release();
    return .{ .dir = credentials_dir, .lock = lock };
}

fn openLockedDirForRead(
    backend: StorageBackend,
    cancel_flag: ?*const std.atomic.Value(bool),
) !?LockedDir {
    return switch (backend) {
        .profile_file => openExistingLockedDir(cancel_flag),
        .macos_keychain => try openOrCreateLockedDir(cancel_flag),
    };
}

fn openExistingPrivateChild(
    parent: *io_mod.VerifiedDir,
    name: []const u8,
) !io_mod.VerifiedDir {
    var dir = try parent.dir.openDir(io_mod.getIo(), name, .{
        .iterate = true,
        .follow_symlinks = false,
    });
    errdefer dir.close(io_mod.getIo());
    try normalizeAndVerifyPrivateDir(dir);
    return .{ .dir = dir };
}

fn normalizeAndVerifyPrivateDir(dir: std.Io.Dir) !void {
    const initial = try dir.stat(io_mod.getIo());
    if (initial.kind != .directory) return error.DurablePathUnsafe;
    if (io_mod.filePermissionsReadOnly(initial.permissions)) {
        return error.PrivateStatePermissionsUnsupported;
    }
    try dir.setPermissions(
        io_mod.getIo(),
        io_mod.private_dir_permissions,
    );
    const stat = try dir.stat(io_mod.getIo());
    if (stat.kind != .directory or (builtin.os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o700)) {
        return error.PrivateStatePermissionsUnsupported;
    }
}

fn loadStore(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    backend: StorageBackend,
    keychain: KeychainBackend,
    cancel_flag: ?*const std.atomic.Value(bool),
) !Store {
    try checkCancellation(cancel_flag);
    const from_file = try loadFromDir(alloc, dir);
    switch (selectReadDecision(backend, from_file != null)) {
        .use_profile_file => return from_file orelse .{},
        .migrate_profile_file => {
            var store = from_file.?;
            errdefer store.deinit(alloc);
            try writeStoreToKeychain(
                alloc,
                store,
                keychain,
                cancel_flag,
            );
            if (store.rejected_entries > 0) {
                telemetry.log(
                    .warn,
                    "mcp",
                    .{},
                    "removed unreadable MCP credential entries actor=migration count={d}",
                    .{store.rejected_entries},
                );
            }
            try checkCancellation(cancel_flag);
            try deleteCredentialFile(dir);
            return store;
        },
        .read_keychain => {},
    }

    try checkCancellation(cancel_flag);
    const maybe_bytes = keychain.load(alloc, cancel_flag) catch |err| switch (err) {
        error.KeychainItemNotFound => null,
        else => return err,
    };
    const bytes = maybe_bytes orelse return .{};
    defer secret.zeroAndFree(alloc, bytes);
    if (bytes.len > max_store_bytes) return error.InvalidMcpCredentialStore;
    return parseStore(alloc, bytes);
}

fn loadFromDir(alloc: Allocator, dir: *io_mod.VerifiedDir) !?Store {
    var file = io_mod.openFileNoFollow(
        dir.dir,
        profile_paths.mcp_credentials_file_name,
        .{
            .mode = .read_only,
            .allow_directory = false,
            .follow_symlinks = false,
            .resolve_beneath = true,
        },
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
    if ((builtin.os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o600)) {
        return error.PrivateStatePermissionsUnsupported;
    }
    const bytes = try io_mod.readFileToEnd(alloc, &file, max_store_bytes);
    defer secret.zeroAndFree(alloc, bytes);
    return try parseStore(alloc, bytes);
}

fn parseStore(alloc: Allocator, bytes: []const u8) !Store {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidMcpCredentialStore;
    const version = parsed.value.object.get("version") orelse
        return error.InvalidMcpCredentialStore;
    if (version != .integer or version.integer != schema_version) {
        return error.InvalidMcpCredentialStore;
    }
    const values = parsed.value.object.get("credentials") orelse
        return error.InvalidMcpCredentialStore;
    if (values != .array) return error.InvalidMcpCredentialStore;

    var store: Store = .{};
    errdefer store.deinit(alloc);
    for (values.array.items) |value| {
        if (value != .object) {
            store.rejected_entries += 1;
            continue;
        }
        const object = value.object;
        const server_identity = dupeRequiredString(
            alloc,
            object,
            "server_identity",
        ) catch |err| switch (err) {
            error.InvalidMcpCredentialStore => {
                store.rejected_entries += 1;
                continue;
            },
            else => |other| return other,
        };
        var credentials = parseCredentials(alloc, object) catch |err| {
            mem_utils.free(alloc, server_identity);
            switch (err) {
                error.InvalidMcpCredentialStore => {
                    store.rejected_entries += 1;
                    continue;
                },
                else => |other| return other,
            }
        };
        store.credentials.append(alloc, .{
            .server_identity = server_identity,
            .credentials = credentials,
        }) catch |err| {
            mem_utils.free(alloc, server_identity);
            credentials.deinit(alloc);
            return err;
        };
    }
    return store;
}

fn parseCredentials(
    alloc: Allocator,
    object: std.json.ObjectMap,
) !mcp_auth.Credentials {
    const endpoint = try dupeRequiredString(alloc, object, "endpoint");
    errdefer mem_utils.free(alloc, endpoint);
    const resource = try dupeRequiredString(alloc, object, "resource");
    errdefer mem_utils.free(alloc, resource);
    const issuer = try dupeRequiredString(alloc, object, "issuer");
    errdefer mem_utils.free(alloc, issuer);
    const client_id = try dupeRequiredString(alloc, object, "client_id");
    errdefer mem_utils.free(alloc, client_id);
    const client_secret = try dupeOptionalString(alloc, object, "client_secret");
    errdefer if (client_secret) |value| secret.zeroAndFree(alloc, value);
    const access_token = try dupeRequiredString(alloc, object, "access_token");
    errdefer secret.zeroAndFree(alloc, access_token);
    const refresh_token = try dupeOptionalString(alloc, object, "refresh_token");
    errdefer if (refresh_token) |value| secret.zeroAndFree(alloc, value);
    const scope = try dupeStringAllowEmpty(alloc, object, "scope");
    errdefer mem_utils.free(alloc, scope);
    const token_type = try dupeRequiredString(alloc, object, "token_type");
    errdefer mem_utils.free(alloc, token_type);
    const token_endpoint_auth_method = try dupeRequiredString(
        alloc,
        object,
        "token_endpoint_auth_method",
    );
    errdefer mem_utils.free(alloc, token_endpoint_auth_method);
    const authorization_endpoint = try dupeRequiredString(
        alloc,
        object,
        "authorization_endpoint",
    );
    errdefer mem_utils.free(alloc, authorization_endpoint);
    const token_endpoint = try dupeRequiredString(alloc, object, "token_endpoint");
    errdefer mem_utils.free(alloc, token_endpoint);
    const revocation_endpoint = try dupeOptionalString(
        alloc,
        object,
        "revocation_endpoint",
    );
    errdefer if (revocation_endpoint) |value| mem_utils.free(alloc, value);
    const expires_at_value = object.get("expires_at_ms") orelse
        return error.InvalidMcpCredentialStore;
    const expires_at_ms: i64 = switch (expires_at_value) {
        .integer => |value| value,
        else => return error.InvalidMcpCredentialStore,
    };
    return .{
        .endpoint = endpoint,
        .resource = resource,
        .issuer = issuer,
        .client_id = client_id,
        .client_secret = client_secret,
        .access_token = access_token,
        .refresh_token = refresh_token,
        .scope = scope,
        .token_type = token_type,
        .token_endpoint_auth_method = token_endpoint_auth_method,
        .expires_at_ms = expires_at_ms,
        .authorization_endpoint = authorization_endpoint,
        .token_endpoint = token_endpoint,
        .revocation_endpoint = revocation_endpoint,
    };
}

fn writeStore(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    store: Store,
    backend: StorageBackend,
    keychain: KeychainBackend,
) !void {
    switch (backend) {
        .profile_file => try writeStoreToFile(alloc, dir, store),
        .macos_keychain => try writeStoreToKeychain(alloc, store, keychain, null),
    }
}

fn writeStoreToFile(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    store: Store,
) !void {
    const bytes = try serializeStore(alloc, store);
    defer secret.zeroAndFree(alloc, bytes);
    try io_mod.durableReplaceVerified(
        alloc,
        dir,
        profile_paths.mcp_credentials_file_name,
        bytes,
    );
}

fn writeStoreToKeychain(
    alloc: Allocator,
    store: Store,
    keychain: KeychainBackend,
    cancel_flag: ?*const std.atomic.Value(bool),
) !void {
    const bytes = try serializeStore(alloc, store);
    defer secret.zeroAndFree(alloc, bytes);
    try checkCancellation(cancel_flag);
    try keychain.store(bytes, cancel_flag);
    try checkCancellation(cancel_flag);
    const persisted = keychain.load(alloc, cancel_flag) catch |err| switch (err) {
        error.KeychainItemNotFound => return error.McpCredentialStoreWriteMismatch,
        else => return err,
    } orelse return error.McpCredentialStoreWriteMismatch;
    defer secret.zeroAndFree(alloc, persisted);
    if (!std.mem.eql(u8, bytes, persisted)) {
        return error.McpCredentialStoreWriteMismatch;
    }
}

fn checkCancellation(cancel_flag: ?*const std.atomic.Value(bool)) !void {
    if (cancel_flag) |flag| {
        if (flag.load(.acquire)) return error.Cancelled;
    }
}

fn serializeStore(alloc: Allocator, store: Store) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer {
        @memset(out.written(), 0);
        mem_utils.deinitWriter(&out);
    }
    try out.writer.print("{{\"version\":{d},\"credentials\":[", .{schema_version});
    for (store.credentials.items, 0..) |entry, index| {
        if (index > 0) try out.writer.writeByte(',');
        try writeEntry(&out.writer, entry);
    }
    try out.writer.writeAll("]}");
    if (out.written().len > max_store_bytes) {
        return error.McpCredentialStoreTooLarge;
    }
    return out.toOwnedSlice();
}

fn clearStore(
    alloc: Allocator,
    dir: *io_mod.VerifiedDir,
    backend: StorageBackend,
    keychain: KeychainBackend,
) !void {
    switch (backend) {
        .profile_file => try deleteCredentialFile(dir),
        .macos_keychain => {
            _ = try keychain.delete(alloc);
            try deleteCredentialFile(dir);
        },
    }
}

fn deleteCredentialFile(dir: *io_mod.VerifiedDir) !void {
    dir.dir.deleteFile(
        io_mod.getIo(),
        profile_paths.mcp_credentials_file_name,
    ) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    try io_mod.syncVerifiedDir(dir.dir);
}

fn writeEntry(writer: *std.Io.Writer, entry: StoredCredential) !void {
    const credentials = entry.credentials;
    try writer.writeAll("{\"server_identity\":");
    try std.json.Stringify.value(entry.server_identity, .{}, writer);
    inline for ([_]struct { key: []const u8, value: []const u8 }{
        .{ .key = "endpoint", .value = credentials.endpoint },
        .{ .key = "resource", .value = credentials.resource },
        .{ .key = "issuer", .value = credentials.issuer },
        .{ .key = "client_id", .value = credentials.client_id },
    }) |field| {
        try writer.print(",\"{s}\":", .{field.key});
        try std.json.Stringify.value(field.value, .{}, writer);
    }
    try writer.writeAll(",\"client_secret\":");
    try json_comparison.writeOptionalString(writer, credentials.client_secret);
    try writer.writeAll(",\"access_token\":");
    try std.json.Stringify.value(credentials.access_token, .{}, writer);
    try writer.writeAll(",\"refresh_token\":");
    try json_comparison.writeOptionalString(writer, credentials.refresh_token);
    inline for ([_]struct { key: []const u8, value: []const u8 }{
        .{ .key = "scope", .value = credentials.scope },
        .{ .key = "token_type", .value = credentials.token_type },
        .{
            .key = "token_endpoint_auth_method",
            .value = credentials.token_endpoint_auth_method,
        },
    }) |field| {
        try writer.print(",\"{s}\":", .{field.key});
        try std.json.Stringify.value(field.value, .{}, writer);
    }
    try writer.print(",\"expires_at_ms\":{d}", .{credentials.expires_at_ms});
    try writer.writeAll(",\"authorization_endpoint\":");
    try std.json.Stringify.value(credentials.authorization_endpoint, .{}, writer);
    try writer.writeAll(",\"token_endpoint\":");
    try std.json.Stringify.value(credentials.token_endpoint, .{}, writer);
    try writer.writeAll(",\"revocation_endpoint\":");
    try json_comparison.writeOptionalString(writer, credentials.revocation_endpoint);
    try writer.writeByte('}');
}

fn dupeRequiredString(
    alloc: Allocator,
    object: std.json.ObjectMap,
    key: []const u8,
) ![]u8 {
    const value = object.get(key) orelse return error.InvalidMcpCredentialStore;
    if (value != .string or value.string.len == 0) {
        return error.InvalidMcpCredentialStore;
    }
    return mem_utils.dupe(alloc, value.string);
}

fn dupeStringAllowEmpty(
    alloc: Allocator,
    object: std.json.ObjectMap,
    key: []const u8,
) ![]u8 {
    const value = object.get(key) orelse return error.InvalidMcpCredentialStore;
    if (value != .string) return error.InvalidMcpCredentialStore;
    return mem_utils.dupe(alloc, value.string);
}

fn dupeOptionalString(
    alloc: Allocator,
    object: std.json.ObjectMap,
    key: []const u8,
) !?[]u8 {
    const value = object.get(key) orelse return null;
    if (value == .null) return null;
    if (value != .string or value.string.len == 0) {
        return error.InvalidMcpCredentialStore;
    }
    return try mem_utils.dupe(alloc, value.string);
}

test "credential store round-trip accepts empty OAuth scope" {
    const alloc = std.testing.allocator;
    var credentials = try testCredentials(
        alloc,
        "https://mcp.example/no-scope",
        "empty-scope-secret",
    );
    alloc.free(credentials.scope);
    credentials.scope = try alloc.dupe(u8, "");

    const server_identity = try alloc.dupe(u8, "no-scope");
    var transferred = false;
    defer if (!transferred) {
        alloc.free(server_identity);
        credentials.deinit(alloc);
    };

    var source: Store = .{};
    defer source.deinit(alloc);
    try source.credentials.append(alloc, .{
        .server_identity = server_identity,
        .credentials = credentials,
    });
    transferred = true;

    const bytes = try serializeStore(alloc, source);
    defer secret.zeroAndFree(alloc, bytes);
    var decoded = try parseStore(alloc, bytes);
    defer decoded.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), decoded.credentials.items.len);
    try std.testing.expectEqualStrings(
        "",
        decoded.credentials.items[0].credentials.scope,
    );
}

test "credential store keeps top-level schema version strict" {
    try std.testing.expectError(
        error.InvalidMcpCredentialStore,
        parseStore(
            std.testing.allocator,
            "{\"version\":2,\"credentials\":[]}",
        ),
    );
}

test "credential store rejects invalid expiry and preserves explicit non-expiring grants" {
    const alloc = std.testing.allocator;
    const cases = .{
        .{ ",\"expires_at_ms\":null", @as(?i64, null) },
        .{ ",\"expires_at_ms\":9223372036854775807", @as(?i64, std.math.maxInt(i64)) },
        .{ ",\"expires_at_ms\":456", @as(?i64, 456) },
        .{ ",\"expires_at_ms\":\"soon\"", @as(?i64, null) },
        .{ ",\"expires_at_ms\":1.5", @as(?i64, null) },
        .{ ",\"expires_at_ms\":true", @as(?i64, null) },
        .{ "", @as(?i64, null) },
    };
    inline for (cases) |case| {
        const json = "{\"version\":1,\"credentials\":[{\"server_identity\":\"one\",\"endpoint\":\"https://mcp.example/a\",\"resource\":\"https://mcp.example/\",\"issuer\":\"https://issuer.example\",\"client_id\":\"client\",\"access_token\":\"secret-one\",\"scope\":\"read\",\"token_type\":\"Bearer\",\"token_endpoint_auth_method\":\"none\",\"authorization_endpoint\":\"https://issuer.example/authorize\",\"token_endpoint\":\"https://issuer.example/token\"" ++ case[0] ++ "}]}";
        var store = try parseStore(alloc, json);
        defer store.deinit(alloc);
        if (case[1]) |expected| {
            try std.testing.expectEqual(@as(usize, 1), store.credentials.items.len);
            try std.testing.expectEqual(@as(usize, 0), store.rejected_entries);
            const credentials = store.credentials.items[0].credentials;
            try std.testing.expectEqual(expected, credentials.expires_at_ms);
            if (expected == std.math.maxInt(i64)) try std.testing.expect(!credentials.needsRefresh(4_102_444_800_000));
        } else {
            try std.testing.expectEqual(@as(usize, 0), store.credentials.items.len);
            try std.testing.expectEqual(@as(usize, 1), store.rejected_entries);
        }
    }
}

fn checkCredentialStoreIsolationAllocationFailures(alloc: Allocator) !void {
    const json =
        \\{"version":1,"credentials":[
        \\{},
        \\{"server_identity":"valid","endpoint":"https://mcp.example/a","resource":"https://mcp.example/","issuer":"https://issuer.example","client_id":"client","client_secret":null,"access_token":"secret","refresh_token":null,"scope":"","token_type":"Bearer","token_endpoint_auth_method":"none","expires_at_ms":456,"authorization_endpoint":"https://issuer.example/authorize","token_endpoint":"https://issuer.example/token","revocation_endpoint":null}
        \\]}
    ;
    var store = try parseStore(alloc, json);
    defer store.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), store.credentials.items.len);
    try std.testing.expectEqual(@as(usize, 1), store.rejected_entries);
    try std.testing.expectEqualStrings("valid", store.credentials.items[0].server_identity);
}

test "credential store isolates malformed entries and cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkCredentialStoreIsolationAllocationFailures,
        .{},
    );
}

const TestHome = struct {
    map: std.process.Environ.Map,

    fn init(home: []const u8) !TestHome {
        _ = try test_env.stableEmptyTestEnviron();
        var result = TestHome{
            .map = std.process.Environ.Map.init(std.testing.allocator),
        };
        errdefer result.map.deinit();
        try result.map.put("HOME", home);
        return result;
    }

    fn activate(self: *TestHome) void {
        io_mod.setEnvironMap(&self.map);
        test_config.setForTest(&.{ .disable_keychain = true });
    }

    fn deinit(self: *TestHome) void {
        test_config.restoreForTest();
        test_env.restoreTestEnviron();
        self.map.deinit();
        self.* = undefined;
    }
};

const FakeKeychain = struct {
    alloc: Allocator,
    value: ?[]u8 = null,
    store_calls: usize = 0,
    delete_calls: usize = 0,
    fail_store: bool = false,
    corrupt_store: bool = false,
    stall_load: bool = false,
    stall_store: bool = false,
    load_started: std.Io.Event = .unset,
    store_started: std.Io.Event = .unset,
    cancelled: std.Io.Event = .unset,

    fn deinit(self: *FakeKeychain) void {
        if (self.value) |value| secret.zeroAndFree(self.alloc, value);
        self.* = undefined;
    }

    fn backend(self: *FakeKeychain) KeychainBackend {
        return .{
            .context = self,
            .load_fn = loadCallback,
            .store_fn = storeCallback,
            .delete_fn = deleteCallback,
        };
    }

    fn loadCallback(
        raw_context: ?*anyopaque,
        alloc: Allocator,
        cancel_flag: ?*const std.atomic.Value(bool),
    ) KeychainError!?[]u8 {
        const self: *FakeKeychain = @ptrCast(@alignCast(raw_context.?));
        if (self.stall_load) {
            self.load_started.set(std.testing.io);
            const flag = cancel_flag orelse return error.KeychainReadFailed;
            self.cancelled.waitUncancelable(std.testing.io);
            if (!flag.load(.acquire)) return error.KeychainReadFailed;
            return error.Cancelled;
        }
        const value = self.value orelse return null;
        return try mem_utils.dupe(alloc, value);
    }

    fn storeCallback(
        raw_context: ?*anyopaque,
        value: []const u8,
        cancel_flag: ?*const std.atomic.Value(bool),
    ) KeychainError!void {
        const self: *FakeKeychain = @ptrCast(@alignCast(raw_context.?));
        if (self.stall_store) {
            self.store_started.set(std.testing.io);
            const flag = cancel_flag orelse return error.KeychainWriteFailed;
            self.cancelled.waitUncancelable(std.testing.io);
            if (!flag.load(.acquire)) return error.KeychainWriteFailed;
            return error.Cancelled;
        }
        self.store_calls += 1;
        if (self.fail_store) return error.KeychainWriteFailed;
        const replacement = try self.alloc.dupe(
            u8,
            if (self.corrupt_store and value.len > 0)
                value[0 .. value.len - 1]
            else
                value,
        );
        if (self.value) |previous| secret.zeroAndFree(self.alloc, previous);
        self.value = replacement;
    }

    fn deleteCallback(
        raw_context: ?*anyopaque,
        _: Allocator,
    ) KeychainError!bool {
        const self: *FakeKeychain = @ptrCast(@alignCast(raw_context.?));
        self.delete_calls += 1;
        const previous = self.value orelse return false;
        secret.zeroAndFree(self.alloc, previous);
        self.value = null;
        return true;
    }
};

fn testCredentials(
    alloc: Allocator,
    endpoint: []const u8,
    access_token: []const u8,
) !mcp_auth.Credentials {
    const owned_endpoint = try mem_utils.dupe(alloc, endpoint);
    errdefer mem_utils.free(alloc, owned_endpoint);
    const resource = try mem_utils.dupe(alloc, endpoint);
    errdefer mem_utils.free(alloc, resource);
    const issuer = try mem_utils.dupe(alloc, "https://issuer.example");
    errdefer mem_utils.free(alloc, issuer);
    const client_id = try mem_utils.dupe(alloc, "client");
    errdefer mem_utils.free(alloc, client_id);
    const owned_access_token = try mem_utils.dupe(alloc, access_token);
    errdefer secret.zeroAndFree(alloc, owned_access_token);
    const refresh_token = try mem_utils.dupe(alloc, "refresh-secret");
    errdefer secret.zeroAndFree(alloc, refresh_token);
    const scope = try mem_utils.dupe(alloc, "tools.read");
    errdefer mem_utils.free(alloc, scope);
    const token_type = try mem_utils.dupe(alloc, "Bearer");
    errdefer mem_utils.free(alloc, token_type);
    const auth_method = try mem_utils.dupe(alloc, "none");
    errdefer mem_utils.free(alloc, auth_method);
    const authorization_endpoint = try alloc.dupe(
        u8,
        "https://issuer.example/authorize",
    );
    errdefer mem_utils.free(alloc, authorization_endpoint);
    return .{
        .endpoint = owned_endpoint,
        .resource = resource,
        .issuer = issuer,
        .client_id = client_id,
        .access_token = owned_access_token,
        .refresh_token = refresh_token,
        .scope = scope,
        .token_type = token_type,
        .token_endpoint_auth_method = auth_method,
        .expires_at_ms = 123_456,
        .authorization_endpoint = authorization_endpoint,
        .token_endpoint = try mem_utils.dupe(alloc, "https://issuer.example/token"),
    };
}

fn writeProfileStoreForTest(alloc: Allocator, bytes: []const u8) !void {
    var locked = try openOrCreateLockedDir(null);
    defer locked.deinit();
    try io_mod.durableReplaceVerified(
        alloc,
        &locked.dir,
        profile_paths.mcp_credentials_file_name,
        bytes,
    );
}

test "Keychain migration publishes before deleting portable credentials" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home");
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", alloc);
    defer alloc.free(home);
    var test_home = try TestHome.init(home);
    defer test_home.deinit();
    test_home.activate();

    var credentials = try testCredentials(
        alloc,
        "https://mcp.example/service",
        "migration-secret",
    );
    defer credentials.deinit(alloc);
    _ = try save(alloc, "server-one", credentials);

    var fake = FakeKeychain{ .alloc = alloc };
    defer fake.deinit();
    {
        var locked = (try openExistingLockedDir(null)).?;
        defer locked.deinit();
        var migrated = try loadStore(
            alloc,
            &locked.dir,
            .macos_keychain,
            fake.backend(),
            null,
        );
        defer migrated.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), fake.store_calls);
        try std.testing.expectEqualStrings(
            "migration-secret",
            migrated.credentials.items[0].credentials.access_token,
        );
        try std.testing.expectError(
            error.FileNotFound,
            locked.dir.dir.statFile(
                std.testing.io,
                profile_paths.mcp_credentials_file_name,
                .{},
            ),
        );
    }

    {
        var locked = (try openExistingLockedDir(null)).?;
        defer locked.deinit();
        var loaded = try loadStore(
            alloc,
            &locked.dir,
            .macos_keychain,
            fake.backend(),
            null,
        );
        defer loaded.deinit(alloc);
        try std.testing.expectEqualStrings(
            "migration-secret",
            loaded.credentials.items[0].credentials.access_token,
        );
        try clearStore(
            alloc,
            &locked.dir,
            .macos_keychain,
            fake.backend(),
        );
        try std.testing.expectEqual(@as(usize, 1), fake.delete_calls);
        try std.testing.expect(fake.value == null);
    }

    _ = try save(alloc, "server-one", credentials);
    fake.fail_store = true;
    {
        var locked = (try openExistingLockedDir(null)).?;
        defer locked.deinit();
        try std.testing.expectError(
            error.KeychainWriteFailed,
            loadStore(
                alloc,
                &locked.dir,
                .macos_keychain,
                fake.backend(),
                null,
            ),
        );
        _ = try locked.dir.dir.statFile(
            std.testing.io,
            profile_paths.mcp_credentials_file_name,
            .{},
        );
    }

    fake.fail_store = false;
    fake.corrupt_store = true;
    {
        var locked = (try openExistingLockedDir(null)).?;
        defer locked.deinit();
        try std.testing.expectError(
            error.McpCredentialStoreWriteMismatch,
            loadStore(
                alloc,
                &locked.dir,
                .macos_keychain,
                fake.backend(),
                null,
            ),
        );
        _ = try locked.dir.dir.statFile(
            std.testing.io,
            profile_paths.mcp_credentials_file_name,
            .{},
        );
    }
}

test "Keychain migration sanitizes rejected entries after verified publication" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home");
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", alloc);
    defer alloc.free(home);
    var test_home = try TestHome.init(home);
    defer test_home.deinit();
    test_home.activate();

    const json =
        \\{"version":1,"credentials":[
        \\{},
        \\{"server_identity":"valid","endpoint":"https://mcp.example/a","resource":"https://mcp.example/","issuer":"https://issuer.example","client_id":"client","client_secret":null,"access_token":"secret","refresh_token":null,"scope":"","token_type":"Bearer","token_endpoint_auth_method":"none","expires_at_ms":456,"authorization_endpoint":"https://issuer.example/authorize","token_endpoint":"https://issuer.example/token","revocation_endpoint":null}
        \\]}
    ;
    try writeProfileStoreForTest(alloc, json);

    var fake = FakeKeychain{ .alloc = alloc };
    defer fake.deinit();
    var locked = (try openExistingLockedDir(null)).?;
    defer locked.deinit();
    var migrated = try loadStore(
        alloc,
        &locked.dir,
        .macos_keychain,
        fake.backend(),
        null,
    );
    defer migrated.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), migrated.rejected_entries);
    try std.testing.expectEqual(@as(usize, 1), fake.store_calls);
    try std.testing.expectError(
        error.FileNotFound,
        locked.dir.dir.statFile(
            std.testing.io,
            profile_paths.mcp_credentials_file_name,
            .{},
        ),
    );

    var published = try parseStore(alloc, fake.value.?);
    defer published.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), published.credentials.items.len);
    try std.testing.expectEqual(@as(usize, 0), published.rejected_entries);
}

test "credential store is private atomic and supports restart deletion" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home");
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", alloc);
    defer alloc.free(home);
    var test_home = try TestHome.init(home);
    defer test_home.deinit();
    test_home.activate();

    var credentials = try testCredentials(
        alloc,
        "https://mcp.example/service",
        "access-secret",
    );
    defer credentials.deinit(alloc);
    _ = try save(alloc, "server-one", credentials);

    var loaded = (try load(
        alloc,
        "server-one",
        "https://mcp.example/service",
        null,
        null,
        null,
    )).?;
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings("access-secret", loaded.access_token);

    var root = try tmp.dir.openDir(std.testing.io, "home/.reirin", .{ .iterate = true });
    defer root.close(std.testing.io);
    const root_stat = try root.stat(std.testing.io);
    if (builtin.os.tag != .windows) try std.testing.expectEqual(@as(u32, 0o700), root_stat.permissions.toMode() & 0o777);
    var credentials_dir = try root.openDir(
        std.testing.io,
        profile_paths.mcp_credentials_dir_name,
        .{ .iterate = true },
    );
    defer credentials_dir.close(std.testing.io);
    const dir_stat = try credentials_dir.stat(std.testing.io);
    if (builtin.os.tag != .windows) try std.testing.expectEqual(@as(u32, 0o700), dir_stat.permissions.toMode() & 0o777);
    const file_stat = try credentials_dir.statFile(
        std.testing.io,
        profile_paths.mcp_credentials_file_name,
        .{},
    );
    if (builtin.os.tag != .windows) try std.testing.expectEqual(@as(u32, 0o600), file_stat.permissions.toMode() & 0o777);

    const deleted = try delete(
        alloc,
        "server-one",
        "https://mcp.example/service",
    );
    try std.testing.expectEqual(@as(usize, 1), deleted.removed);
    try std.testing.expect((try load(
        alloc,
        "server-one",
        "https://mcp.example/service",
        null,
        null,
        null,
    )) == null);
}

test "credential delete and save sanitize stores holding only rejected entries" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home");
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", alloc);
    defer alloc.free(home);
    var test_home = try TestHome.init(home);
    defer test_home.deinit();
    test_home.activate();

    const rejected_only = "{\"version\":1,\"credentials\":[{}]}";
    try writeProfileStoreForTest(alloc, rejected_only);
    const deleted = try delete(
        alloc,
        "fixture",
        "https://mcp.example/service",
    );
    try std.testing.expectEqual(@as(usize, 0), deleted.removed);
    try std.testing.expectEqual(@as(usize, 1), deleted.repaired_entries);
    {
        var locked = (try openExistingLockedDir(null)).?;
        defer locked.deinit();
        try std.testing.expectError(
            error.FileNotFound,
            locked.dir.dir.statFile(
                std.testing.io,
                profile_paths.mcp_credentials_file_name,
                .{},
            ),
        );
    }

    try writeProfileStoreForTest(alloc, rejected_only);
    var credentials = try testCredentials(
        alloc,
        "https://mcp.example/service",
        "replacement-secret",
    );
    defer credentials.deinit(alloc);
    const saved = try save(alloc, "fixture", credentials);
    try std.testing.expectEqual(@as(usize, 1), saved.repaired_entries);

    var locked = (try openExistingLockedDir(null)).?;
    defer locked.deinit();
    var store = try loadStore(
        alloc,
        &locked.dir,
        .profile_file,
        native_keychain_backend,
        null,
    );
    defer store.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), store.credentials.items.len);
    try std.testing.expectEqual(@as(usize, 0), store.rejected_entries);
    try std.testing.expectEqualStrings(
        "replacement-secret",
        store.credentials.items[0].credentials.access_token,
    );
}

test "credential load cancellation interrupts a held advisory lock" {
    const Waiter = struct {
        cancel: *std.atomic.Value(bool),
        base: std.Io,
        vtable: std.Io.VTable,
        contended: std.Io.Event = .unset,
        cancelled: std.Io.Event = .unset,
        saw_contention: bool = false,
        result_error: ?anyerror = null,

        var installed: ?*@This() = null;

        fn waitForCancellation(_: ?*anyopaque, _: std.Io.Timeout) std.Io.Cancelable!void {
            const self = installed.?;
            self.saw_contention = true;
            self.contended.set(self.base);
            self.cancelled.waitUncancelable(self.base);
        }

        fn run(self: *@This()) void {
            defer self.contended.set(self.base);
            var credentials = load(
                std.heap.smp_allocator,
                "fixture",
                "https://mcp.example/service",
                null,
                null,
                self.cancel,
            ) catch |err| {
                self.result_error = err;
                return;
            };
            if (credentials) |*owned| owned.deinit(std.heap.smp_allocator);
        }
    };

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home");
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", alloc);
    defer alloc.free(home);
    var test_home = try TestHome.init(home);
    defer test_home.deinit();
    test_home.activate();

    var held = try openOrCreateLockedDir(null);
    defer held.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const base = io_mod.getIo();
    var waiter = Waiter{ .cancel = &cancel, .base = base, .vtable = base.vtable.* };
    // The real lock attempt must contend before the retry wait signals us.
    // Only the clock and retry delay are injected; flock remains real.
    waiter.vtable.now = std.Io.noNow;
    waiter.vtable.sleep = Waiter.waitForCancellation;
    Waiter.installed = &waiter;
    io_mod.setIo(.{ .userdata = base.userdata, .vtable = &waiter.vtable });
    defer {
        io_mod.setIo(base);
        Waiter.installed = null;
    }
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    waiter.contended.waitUncancelable(base);
    cancel.store(true, .release);
    waiter.cancelled.set(base);
    thread.join();

    // Completion while `held` is still locked proves cancellation interrupts
    // contention without a wall-clock assertion or unlocking the fixture.
    try std.testing.expect(waiter.saw_contention);
    try std.testing.expectEqual(error.Cancelled, waiter.result_error.?);
}

test "credential cancellation interrupts Keychain read and preserves migration source" {
    const Canceller = struct {
        started: *std.Io.Event,
        cancelled: *std.Io.Event,
        cancel: *std.atomic.Value(bool),

        fn run(self: *@This()) void {
            self.started.waitUncancelable(std.testing.io);
            self.cancel.store(true, .release);
            self.cancelled.set(std.testing.io);
        }
    };

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home");
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", alloc);
    defer alloc.free(home);
    var test_home = try TestHome.init(home);
    defer test_home.deinit();
    test_home.activate();

    {
        var locked = try openOrCreateLockedDir(null);
        defer locked.deinit();
        var fake = FakeKeychain{ .alloc = alloc, .stall_load = true };
        defer fake.deinit();
        var cancel = std.atomic.Value(bool).init(false);
        var canceller = Canceller{
            .started = &fake.load_started,
            .cancelled = &fake.cancelled,
            .cancel = &cancel,
        };
        const thread = try std.Thread.spawn(.{}, Canceller.run, .{&canceller});
        defer {
            fake.load_started.set(std.testing.io);
            thread.join();
        }
        try std.testing.expectError(
            error.Cancelled,
            loadStore(
                alloc,
                &locked.dir,
                .macos_keychain,
                fake.backend(),
                &cancel,
            ),
        );
    }

    var credentials = try testCredentials(
        alloc,
        "https://mcp.example/service",
        "migration-secret",
    );
    defer credentials.deinit(alloc);
    _ = try save(alloc, "fixture", credentials);
    {
        var locked = (try openExistingLockedDir(null)).?;
        defer locked.deinit();
        var fake = FakeKeychain{ .alloc = alloc, .stall_store = true };
        defer fake.deinit();
        var cancel = std.atomic.Value(bool).init(false);
        var canceller = Canceller{
            .started = &fake.store_started,
            .cancelled = &fake.cancelled,
            .cancel = &cancel,
        };
        const thread = try std.Thread.spawn(.{}, Canceller.run, .{&canceller});
        defer {
            fake.store_started.set(std.testing.io);
            thread.join();
        }
        try std.testing.expectError(
            error.Cancelled,
            loadStore(
                alloc,
                &locked.dir,
                .macos_keychain,
                fake.backend(),
                &cancel,
            ),
        );
        var preserved = (try loadFromDir(alloc, &locked.dir)).?;
        defer preserved.deinit(alloc);
        try std.testing.expectEqualStrings("migration-secret", preserved.credentials.items[0].credentials.access_token);
    }
}

test "credential load and delete isolate server endpoint resource and issuer identities" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home");
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", alloc);
    defer alloc.free(home);
    var test_home = try TestHome.init(home);
    defer test_home.deinit();
    test_home.activate();

    var first = try testCredentials(
        alloc,
        "https://mcp.example/service",
        "access-one",
    );
    defer first.deinit(alloc);
    _ = try save(alloc, "server-one", first);

    var migrated = try first.clone(alloc);
    defer migrated.deinit(alloc);
    alloc.free(migrated.issuer);
    migrated.issuer = try alloc.dupe(u8, "https://issuer-two.example");
    secret.zeroAndFree(alloc, migrated.access_token);
    migrated.access_token = try alloc.dupe(u8, "access-two");
    _ = try save(alloc, "server-one", migrated);

    var other_server = try first.clone(alloc);
    defer other_server.deinit(alloc);
    secret.zeroAndFree(alloc, other_server.access_token);
    other_server.access_token = try alloc.dupe(u8, "other-server-secret");
    _ = try save(alloc, "server-two", other_server);

    const Case = struct {
        server: []const u8 = "server-one",
        endpoint: []const u8 = "https://mcp.example/service",
        resource: ?[]const u8 = null,
        issuer: ?[]const u8 = null,
        token: ?[]const u8 = null,
    };
    const cases = [_]Case{
        .{},
        .{ .server = "missing", .issuer = first.issuer },
        .{ .endpoint = "https://mcp.example/service-other", .issuer = first.issuer },
        .{ .resource = "https://mcp.example/other", .issuer = first.issuer },
        .{ .issuer = "https://issuer.example/" },
        .{ .issuer = first.issuer, .token = "access-one" },
        .{ .issuer = migrated.issuer, .token = "access-two" },
        .{ .endpoint = "HTTPS://MCP.Example:443/service?tenant=one", .resource = "https://mcp.example:443/service?ignored=one", .issuer = first.issuer, .token = "access-one" },
        .{ .server = "server-two", .token = "other-server-secret" },
    };
    for (cases) |case| {
        var selected = try load(alloc, case.server, case.endpoint, case.resource, case.issuer, null);
        defer if (selected) |*credentials| credentials.deinit(alloc);
        if (case.token) |token| {
            try std.testing.expect(selected != null);
            try std.testing.expectEqualStrings(token, selected.?.access_token);
            try std.testing.expectEqualStrings(first.resource, selected.?.resource);
        } else {
            try std.testing.expect(selected == null);
        }
    }
    const deleted = try delete(alloc, "server-one", first.endpoint);
    try std.testing.expectEqual(@as(usize, 2), deleted.removed);
    try std.testing.expect((try load(alloc, "server-one", first.endpoint, null, first.issuer, null)) == null);
    var preserved = (try load(alloc, "server-two", first.endpoint, null, null, null)).?;
    defer preserved.deinit(alloc);
    try std.testing.expectEqualStrings("other-server-secret", preserved.access_token);
}

test "credential store serializes concurrent writers without dropping identities" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home");
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", alloc);
    defer alloc.free(home);
    var test_home = try TestHome.init(home);
    defer test_home.deinit();
    test_home.activate();

    const Writer = struct {
        server: []const u8,
        endpoint: []const u8,
        token: []const u8,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            const thread_alloc = std.heap.c_allocator;
            var credentials = testCredentials(
                thread_alloc,
                self.endpoint,
                self.token,
            ) catch |err| {
                self.failure = err;
                return;
            };
            defer credentials.deinit(thread_alloc);
            _ = save(thread_alloc, self.server, credentials) catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    var first = Writer{
        .server = "one",
        .endpoint = "https://mcp.example/one",
        .token = "one-secret",
    };
    var second = Writer{
        .server = "two",
        .endpoint = "https://mcp.example/two",
        .token = "two-secret",
    };
    {
        const first_thread = try std.Thread.spawn(.{}, Writer.run, .{&first});
        defer first_thread.join();
        const second_thread = try std.Thread.spawn(.{}, Writer.run, .{&second});
        defer second_thread.join();
    }
    if (first.failure) |err| return err;
    if (second.failure) |err| return err;

    var loaded_first = (try load(
        alloc,
        "one",
        first.endpoint,
        null,
        null,
        null,
    )).?;
    defer loaded_first.deinit(alloc);
    var loaded_second = (try load(
        alloc,
        "two",
        second.endpoint,
        null,
        null,
        null,
    )).?;
    defer loaded_second.deinit(alloc);
    try std.testing.expectEqualStrings("one-secret", loaded_first.access_token);
    try std.testing.expectEqualStrings("two-secret", loaded_second.access_token);
}

test "credential load refuses public permissions and symlinked secrets" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        return test_tier.skip(.platform_unsupported, "credential permission and symlink boundaries require POSIX files");
    }
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home");
    const home = try tmp.dir.realPathFileAlloc(io, "home", alloc);
    defer alloc.free(home);
    var test_home = try TestHome.init(home);
    defer test_home.deinit();
    test_home.activate();
    var credentials = try testCredentials(alloc, "https://mcp.example/service", "private-secret");
    defer credentials.deinit(alloc);
    _ = try save(alloc, "server", credentials);

    var dir = try tmp.dir.openDir(io, "home/" ++ profile_paths.root_dir_name ++ "/" ++ profile_paths.mcp_credentials_dir_name, .{});
    defer dir.close(io);
    var file = try dir.openFile(io, profile_paths.mcp_credentials_file_name, .{ .mode = .read_write });
    defer file.close(io);
    try file.setPermissions(io, .fromMode(0o644));
    try std.testing.expectError(error.PrivateStatePermissionsUnsupported, load(alloc, "server", credentials.endpoint, null, null, null));
    try file.setPermissions(io, .fromMode(0o600));
    try dir.rename(profile_paths.mcp_credentials_file_name, dir, "retained-secrets.json", io);
    try dir.symLink(io, "retained-secrets.json", profile_paths.mcp_credentials_file_name, .{});
    try std.testing.expectError(error.SymLinkLoop, load(alloc, "server", credentials.endpoint, null, null, null));
    try dir.deleteFile(io, profile_paths.mcp_credentials_file_name);
    try dir.rename("retained-secrets.json", dir, profile_paths.mcp_credentials_file_name, io);
    var preserved = (try load(alloc, "server", credentials.endpoint, null, null, null)).?;
    defer preserved.deinit(alloc);
    try std.testing.expectEqualStrings("private-secret", preserved.access_token);
}
