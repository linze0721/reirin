//! Profile credential store: `~/.reirin/credentials.json`, shaped
//! `{"providers":{"<id>":{"api_key":"..."}},"gateway":{"<url>":{"token":"...",
//! "expires_at":"...","name":"...","label":"..."}}}`. The file is private
//! (0600 inside a 0700 profile directory), replaced atomically, and serialized
//! by an advisory lock. Secrets never enter settings.json, logs, or
//! diagnostics. Each section is rewritten verbatim when the other changes.

const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const configured_provider = @import("../config/configured_provider.zig");
const secret = @import("secret.zig");
const test_env = @import("../shared/test_env.zig");

const Allocator = std.mem.Allocator;

/// Longest accepted API key.
pub const max_key_bytes = 4096;
const max_store_bytes = 256 * 1024;
const lock_file_name = "credentials.lock";
const lock_deadline_ms = 5_000;

const KeyError = error{ MissingApiKey, InvalidApiKey };

/// Keys are sent verbatim as header values, so only visible ASCII is allowed.
pub fn validate_key(key: []const u8) KeyError!void {
    if (key.len == 0) return error.MissingApiKey;
    if (key.len > max_key_bytes) return error.InvalidApiKey;
    for (key) |byte| if (byte <= 0x20 or byte >= 0x7f) return error.InvalidApiKey;
}

/// Read-only snapshot of every stored provider key from one credentials.json
/// read. Caller releases with `deinit`, which securely zeroes every key.
pub const Snapshot = struct {
    store: Store = .{},

    pub fn loadAll(alloc: Allocator) !Snapshot {
        var root = (try openRoot(false)) orelse return .{};
        defer root.close();
        return .{ .store = try readStore(alloc, &root) };
    }

    pub fn get(self: *const Snapshot, id: []const u8) ?[]const u8 {
        const index = self.store.findProvider(id) orelse return null;
        return self.store.providers.items[index].key;
    }

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        self.store.deinit(alloc);
    }
};

/// Returns the stored key for `id`, or null when absent (no profile, no file,
/// or no entry). Caller owns the key and must release it with
/// `secret.zeroAndFree`. Never creates files.
pub fn load(alloc: Allocator, id: []const u8) !?[]u8 {
    var root = (try openRoot(false)) orelse return null;
    defer root.close();
    var store = try readStore(alloc, &root);
    defer store.deinit(alloc);
    const index = store.findProvider(id) orelse return null;
    return try mem_utils.dupe(alloc, store.providers.items[index].key);
}

/// Stores or replaces the key for `id`. The key bytes are borrowed.
pub fn put(alloc: Allocator, id: []const u8, key: []const u8) !void {
    try configured_provider.validate_id(id);
    try validate_key(key);
    var root = (try openRoot(true)).?;
    defer root.close();
    var lock = try io_mod.acquireTimedAdvisoryLock(&root, lock_file_name, lock_deadline_ms);
    defer lock.release();
    var store = try readStore(alloc, &root);
    defer store.deinit(alloc);

    const owned_key = try mem_utils.dupe(alloc, key);
    if (store.findProvider(id)) |index| {
        secret.zeroAndFree(alloc, store.providers.items[index].key);
        store.providers.items[index].key = owned_key;
    } else {
        errdefer secret.zeroAndFree(alloc, owned_key);
        const owned_id = try mem_utils.dupe(alloc, id);
        errdefer mem_utils.free(alloc, owned_id);
        try store.providers.append(alloc, .{ .id = owned_id, .key = owned_key });
    }
    try writeStore(alloc, &root, store);
}

/// Deletes the key for `id`. Returns whether a key was removed.
pub fn remove(alloc: Allocator, id: []const u8) !bool {
    var root = (try openRoot(false)) orelse return false;
    defer root.close();
    var lock = try io_mod.acquireTimedAdvisoryLock(&root, lock_file_name, lock_deadline_ms);
    defer lock.release();
    var store = try readStore(alloc, &root);
    defer store.deinit(alloc);
    const index = store.findProvider(id) orelse return false;
    const removed = store.providers.orderedRemove(index);
    mem_utils.free(alloc, removed.id);
    secret.zeroAndFree(alloc, removed.key);
    try writeStore(alloc, &root, store);
    return true;
}

/// Longest accepted gateway URL key, account name, device label, or expiry.
const max_gateway_url_bytes = 2048;
const max_gateway_field_bytes = 256;

const GatewayError = KeyError || error{InvalidGatewayLogin};

/// One gateway login. Borrowed fields when passed to `putGateway`; owned
/// (release with `deinit`, which wipes the token) when returned by `loadGateway`.
pub const GatewayLogin = struct {
    token: []const u8,
    expires_at: []const u8,
    name: []const u8,
    label: []const u8,

    pub fn deinit(self: GatewayLogin, alloc: Allocator) void {
        secret.zeroAndFree(alloc, @constCast(self.token));
        mem_utils.free(alloc, self.expires_at);
        mem_utils.free(alloc, self.name);
        mem_utils.free(alloc, self.label);
    }

    fn dupe(self: GatewayLogin, alloc: Allocator) Allocator.Error!GatewayLogin {
        const token = try mem_utils.dupe(alloc, self.token);
        errdefer secret.zeroAndFree(alloc, token);
        const expires_at = try mem_utils.dupe(alloc, self.expires_at);
        errdefer mem_utils.free(alloc, expires_at);
        const name = try mem_utils.dupe(alloc, self.name);
        errdefer mem_utils.free(alloc, name);
        return .{ .token = token, .expires_at = expires_at, .name = name, .label = try mem_utils.dupe(alloc, self.label) };
    }

    fn validate(self: GatewayLogin) GatewayError!void {
        try validate_key(self.token);
        for ([_][]const u8{ self.expires_at, self.name, self.label }) |field| {
            if (field.len == 0 or field.len > max_gateway_field_bytes or !std.unicode.utf8ValidateSlice(field)) return error.InvalidGatewayLogin;
            for (field) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidGatewayLogin;
        }
    }
};

fn validateGatewayUrl(url: []const u8) GatewayError!void {
    if (url.len == 0 or url.len > max_gateway_url_bytes) return error.InvalidGatewayLogin;
    for (url) |byte| if (byte <= 0x20 or byte >= 0x7f) return error.InvalidGatewayLogin;
}

/// Returns the stored login for the gateway at `url` (no trailing slash), or
/// null when absent. Caller owns the result. Never creates files.
pub fn loadGateway(alloc: Allocator, url: []const u8) !?GatewayLogin {
    return loadGatewayFromHome(alloc, io_mod.getenv("HOME") orelse return error.HomeNotSet, url);
}

/// Explicit-profile counterpart for concurrent hosts. Never changes the process
/// environment; ownership and private-path checks match `loadGateway`.
pub fn loadGatewayFromHome(alloc: Allocator, home: []const u8, url: []const u8) !?GatewayLogin {
    var root = (try openRootFromHome(home, false)) orelse return null;
    defer root.close();
    var store = try readStore(alloc, &root);
    defer store.deinit(alloc);
    const index = store.findGateway(url) orelse return null;
    return try store.gateways.items[index].login.dupe(alloc);
}

/// Stores or replaces the login for `url`. All bytes are borrowed.
pub fn putGateway(alloc: Allocator, url: []const u8, login: GatewayLogin) !void {
    try validateGatewayUrl(url);
    try login.validate();
    var root = (try openRoot(true)).?;
    defer root.close();
    var lock = try io_mod.acquireTimedAdvisoryLock(&root, lock_file_name, lock_deadline_ms);
    defer lock.release();
    var store = try readStore(alloc, &root);
    defer store.deinit(alloc);

    const owned = try login.dupe(alloc);
    if (store.findGateway(url)) |index| {
        store.gateways.items[index].login.deinit(alloc);
        store.gateways.items[index].login = owned;
    } else {
        errdefer owned.deinit(alloc);
        const owned_url = try mem_utils.dupe(alloc, url);
        errdefer mem_utils.free(alloc, owned_url);
        try store.gateways.append(alloc, .{ .url = owned_url, .login = owned });
    }
    try writeStore(alloc, &root, store);
}

/// Deletes the login for `url`. With `only_token`, deletes only while the
/// stored token still equals it, so a concurrent re-login survives a stale
/// expiry. Returns whether a login was removed.
pub fn removeGateway(alloc: Allocator, url: []const u8, only_token: ?[]const u8) !bool {
    var root = (try openRoot(false)) orelse return false;
    defer root.close();
    var lock = try io_mod.acquireTimedAdvisoryLock(&root, lock_file_name, lock_deadline_ms);
    defer lock.release();
    var store = try readStore(alloc, &root);
    defer store.deinit(alloc);
    const index = store.findGateway(url) orelse return false;
    if (only_token) |expected| {
        if (!std.mem.eql(u8, store.gateways.items[index].login.token, expected)) return false;
    }
    const removed = store.gateways.orderedRemove(index);
    mem_utils.free(alloc, removed.url);
    removed.login.deinit(alloc);
    try writeStore(alloc, &root, store);
    return true;
}

const ProviderEntry = struct { id: []u8, key: []u8 };
const GatewayEntry = struct { url: []u8, login: GatewayLogin };

const Store = struct {
    providers: std.ArrayList(ProviderEntry) = .empty,
    gateways: std.ArrayList(GatewayEntry) = .empty,

    fn deinit(self: *Store, alloc: Allocator) void {
        for (self.providers.items) |entry| {
            mem_utils.free(alloc, entry.id);
            secret.zeroAndFree(alloc, entry.key);
        }
        self.providers.deinit(alloc);
        for (self.gateways.items) |entry| {
            mem_utils.free(alloc, entry.url);
            entry.login.deinit(alloc);
        }
        self.gateways.deinit(alloc);
    }

    fn findProvider(self: Store, id: []const u8) ?usize {
        for (self.providers.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.id, id)) return index;
        }
        return null;
    }

    fn findGateway(self: Store, url: []const u8) ?usize {
        for (self.gateways.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.url, url)) return index;
        }
        return null;
    }
};

fn openRoot(create: bool) !?io_mod.VerifiedDir {
    return openRootFromHome(io_mod.getenv("HOME") orelse return error.HomeNotSet, create);
}

fn openRootFromHome(home: []const u8, create: bool) !?io_mod.VerifiedDir {
    const zio = io_mod.getIo();
    var home_dir = io_mod.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(zio, home, .{ .iterate = true }) };
    defer home_dir.close();
    if (create) return try io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.root_dir_name);
    const dir = home_dir.dir.openDir(zio, profile_paths.root_dir_name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.NotDir, error.SymLinkLoop => return error.DurablePathUnsafe,
        else => return err,
    };
    return .{ .dir = dir };
}

fn readStore(alloc: Allocator, root: *io_mod.VerifiedDir) !Store {
    const zio = io_mod.getIo();
    var file = io_mod.openFileNoFollow(root.dir, profile_paths.provider_credentials_file_name, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        error.SymLinkLoop, error.IsDir, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    defer file.close(zio);
    const stat = try file.stat(zio);
    if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
    if ((@import("builtin").os.tag != .windows and stat.permissions.toMode() & 0o777 != 0o600)) return error.PrivateStatePermissionsUnsupported;
    const bytes = io_mod.readFileToEnd(alloc, &file, max_store_bytes) catch |err| switch (err) {
        error.StreamTooLong => return error.ProviderKeyStoreTooLarge,
        else => return err,
    };
    defer secret.zeroAndFree(alloc, bytes);
    return parseStore(alloc, bytes);
}

fn parseStore(alloc: Allocator, bytes: []const u8) !Store {
    // alloc_always keeps every parsed string a private heap copy, so wiping
    // them never touches the caller's input.
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{
        .duplicate_field_behavior = .@"error",
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProviderKeyStore,
    };
    defer {
        zeroStrings(parsed.value);
        parsed.deinit();
    }
    const root = parsed.value;
    if (root != .object) return error.InvalidProviderKeyStore;
    var store: Store = .{};
    errdefer store.deinit(alloc);
    var root_fields = root.object.iterator();
    while (root_fields.next()) |field| {
        const known = std.mem.eql(u8, field.key_ptr.*, "providers") or std.mem.eql(u8, field.key_ptr.*, "gateway");
        if (!known) return error.InvalidProviderKeyStore;
    }
    if (root.object.get("providers")) |providers| {
        if (providers != .object) return error.InvalidProviderKeyStore;
        var iterator = providers.object.iterator();
        while (iterator.next()) |provider| {
            configured_provider.validate_id(provider.key_ptr.*) catch return error.InvalidProviderKeyStore;
            const value = provider.value_ptr.*;
            if (value != .object or value.object.count() != 1) return error.InvalidProviderKeyStore;
            const key = value.object.get("api_key") orelse return error.InvalidProviderKeyStore;
            if (key != .string) return error.InvalidProviderKeyStore;
            validate_key(key.string) catch return error.InvalidProviderKeyStore;
            const owned_id = try mem_utils.dupe(alloc, provider.key_ptr.*);
            errdefer mem_utils.free(alloc, owned_id);
            const owned_key = try mem_utils.dupe(alloc, key.string);
            errdefer secret.zeroAndFree(alloc, owned_key);
            try store.providers.append(alloc, .{ .id = owned_id, .key = owned_key });
        }
    }
    if (root.object.get("gateway")) |gateways| {
        if (gateways != .object) return error.InvalidProviderKeyStore;
        var iterator = gateways.object.iterator();
        while (iterator.next()) |gateway| {
            validateGatewayUrl(gateway.key_ptr.*) catch return error.InvalidProviderKeyStore;
            const value = gateway.value_ptr.*;
            if (value != .object or value.object.count() != 4) return error.InvalidProviderKeyStore;
            var fields: [4][]const u8 = undefined;
            for ([_][]const u8{ "token", "expires_at", "name", "label" }, &fields) |name, *field| {
                const entry = value.object.get(name) orelse return error.InvalidProviderKeyStore;
                if (entry != .string) return error.InvalidProviderKeyStore;
                field.* = entry.string;
            }
            const login: GatewayLogin = .{ .token = fields[0], .expires_at = fields[1], .name = fields[2], .label = fields[3] };
            login.validate() catch return error.InvalidProviderKeyStore;
            const owned_url = try mem_utils.dupe(alloc, gateway.key_ptr.*);
            errdefer mem_utils.free(alloc, owned_url);
            const owned = try login.dupe(alloc);
            errdefer owned.deinit(alloc);
            try store.gateways.append(alloc, .{ .url = owned_url, .login = owned });
        }
    }
    return store;
}

/// Parsed string values may be heap copies of key bytes; wipe before release.
fn zeroStrings(value: std.json.Value) void {
    switch (value) {
        .string => |text| std.crypto.secureZero(u8, @constCast(@volatileCast(text))),
        .object => |object| {
            var iterator = object.iterator();
            while (iterator.next()) |entry| zeroStrings(entry.value_ptr.*);
        },
        .array => |array| for (array.items) |item| zeroStrings(item),
        else => {},
    }
}

fn writeStore(alloc: Allocator, root: *io_mod.VerifiedDir, store: Store) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer {
        std.crypto.secureZero(u8, @volatileCast(out.writer.buffer));
        mem_utils.deinitWriter(&out);
    }
    try out.writer.writeAll("{\"providers\":{");
    for (store.providers.items, 0..) |entry, index| {
        if (index > 0) try out.writer.writeByte(',');
        try std.json.Stringify.value(entry.id, .{}, &out.writer);
        try out.writer.writeAll(":{\"api_key\":");
        try std.json.Stringify.value(entry.key, .{}, &out.writer);
        try out.writer.writeByte('}');
    }
    try out.writer.writeByte('}');
    if (store.gateways.items.len > 0) {
        try out.writer.writeAll(",\"gateway\":{");
        for (store.gateways.items, 0..) |entry, index| {
            if (index > 0) try out.writer.writeByte(',');
            try std.json.Stringify.value(entry.url, .{}, &out.writer);
            try out.writer.writeByte(':');
            try std.json.Stringify.value(entry.login, .{}, &out.writer);
        }
        try out.writer.writeByte('}');
    }
    try out.writer.writeAll("}\n");
    try io_mod.durableReplaceVerified(alloc, root, profile_paths.provider_credentials_file_name, out.written());
}

const TestHome = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    map: std.process.Environ.Map,

    fn init(alloc: Allocator) !*TestHome {
        _ = try test_env.stableEmptyTestEnviron();
        const self = try alloc.create(TestHome);
        errdefer alloc.destroy(self);
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer mem_utils.free(alloc, self.home);
        self.map = std.process.Environ.Map.init(alloc);
        errdefer self.map.deinit();
        try self.map.put("HOME", self.home);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestHome, alloc: Allocator) void {
        test_env.restoreTestEnviron();
        self.map.deinit();
        mem_utils.free(alloc, self.home);
        self.tmp.cleanup();
        alloc.destroy(self);
    }
};

test "provider key store round-trips privately and atomically" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const home = try TestHome.init(alloc);
    defer home.deinit(alloc);

    try std.testing.expect(try load(alloc, "remote") == null);
    try std.testing.expect(!try remove(alloc, "remote"));
    try put(alloc, "remote", "sk-first");
    try put(alloc, "other", "sk-other");
    try put(alloc, "remote", "sk-second");

    const key = (try load(alloc, "remote")).?;
    defer secret.zeroAndFree(alloc, key);
    try std.testing.expectEqualStrings("sk-second", key);

    const zio = io_mod.getIo();
    var root = try home.tmp.dir.openDir(zio, ".reirin", .{ .iterate = true });
    defer root.close(zio);
    const root_stat = try root.stat(zio);
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), root_stat.permissions.toMode() & 0o777);
    const file_stat = try root.statFile(zio, "credentials.json", .{ .follow_symlinks = false });
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), file_stat.permissions.toMode() & 0o777);

    var file = try root.openFile(zio, "credentials.json", .{});
    const bytes = try io_mod.readFileToEnd(alloc, &file, max_store_bytes);
    file.close(zio);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("{\"providers\":{\"remote\":{\"api_key\":\"sk-second\"},\"other\":{\"api_key\":\"sk-other\"}}}\n", bytes);

    // Replacement leaves no temporary files beside the store.
    var names = root.iterate();
    while (try names.next(zio)) |entry| {
        try std.testing.expect(std.mem.eql(u8, entry.name, "credentials.json") or std.mem.eql(u8, entry.name, lock_file_name));
    }

    try std.testing.expect(try remove(alloc, "remote"));
    try std.testing.expect(try load(alloc, "remote") == null);
    const other = (try load(alloc, "other")).?;
    defer secret.zeroAndFree(alloc, other);
    try std.testing.expectEqualStrings("sk-other", other);
}

test "provider key store rejects shared files, corrupt stores, and invalid keys" {
    const alloc = std.testing.allocator;
    const home = try TestHome.init(alloc);
    defer home.deinit(alloc);
    const zio = io_mod.getIo();

    try std.testing.expectError(error.MissingApiKey, put(alloc, "remote", ""));
    try std.testing.expectError(error.InvalidApiKey, put(alloc, "remote", "has space"));
    try std.testing.expectError(error.InvalidApiKey, put(alloc, "remote", "line\n"));
    try std.testing.expectError(error.InvalidApiKey, put(alloc, "remote", "k" ** (max_key_bytes + 1)));
    try std.testing.expectError(error.InvalidProviderId, put(alloc, "bad/id", "sk-key"));

    try put(alloc, "remote", "sk-key");
    var root = try home.tmp.dir.openDir(zio, ".reirin", .{});
    defer root.close(zio);
    if (@import("builtin").os.tag != .windows) {
        var file = try root.openFile(zio, "credentials.json", .{ .mode = .read_write });
        try file.setPermissions(zio, std.Io.File.Permissions.fromMode(0o644));
        defer file.close(zio);
        try std.testing.expectError(error.PrivateStatePermissionsUnsupported, load(alloc, "remote"));
        try file.setPermissions(zio, std.Io.File.Permissions.fromMode(0o600));
    }

    for ([_][]const u8{
        "[]",
        "{\"providers\":[]}",
        "{\"extra\":{}}",
        "{\"providers\":{\"remote\":{\"api_key\":\"\"}}}",
        "{\"providers\":{\"remote\":{\"api_key\":\"k\",\"note\":1}}}",
        "{\"providers\":{\"remote\":{\"api_key\":1}}}",
        "{\"providers\":{},\"providers\":{\"remote\":{\"api_key\":\"k\"}}}",
        "{\"providers\":{\"remote\":{\"api_key\":\"first\"},\"remote\":{\"api_key\":\"second\"}}}",
        "{",
        "{\"gateway\":[]}",
        "{\"gateway\":{\"https://g\":{\"token\":\"rr_x\",\"expires_at\":\"t\",\"name\":\"n\"}}}",
        "{\"gateway\":{\"https://g\":{\"token\":\"rr x\",\"expires_at\":\"t\",\"name\":\"n\",\"label\":\"l\"}}}",
        "{\"gateway\":{\"https://g\":{\"token\":\"rr_x\",\"expires_at\":\"t\",\"name\":\"n\",\"label\":\"\"}}}",
    }) |json| {
        try root.writeFile(zio, .{ .sub_path = "credentials.json", .data = json });
        try std.testing.expectError(error.InvalidProviderKeyStore, load(alloc, "remote"));
        // A write must not silently replace an unreadable existing store.
        try std.testing.expectError(error.InvalidProviderKeyStore, put(alloc, "other", "sk-new"));
        const retained = try root.readFileAlloc(zio, "credentials.json", alloc, .limited(max_store_bytes));
        defer alloc.free(retained);
        try std.testing.expectEqualStrings(json, retained);
    }
}

test "gateway logins share the credential store without disturbing provider keys" {
    const alloc = std.testing.allocator;
    const home = try TestHome.init(alloc);
    defer home.deinit(alloc);
    const url = "https://rr.example";

    try std.testing.expect(try loadGateway(alloc, url) == null);
    // The update and removal operations are the behavior under test. Seed the
    // existing private store directly instead of durably replaying its history.
    const zio = io_mod.getIo();
    try home.tmp.dir.createDir(zio, ".reirin", io_mod.private_dir_permissions);
    var root = try home.tmp.dir.openDir(zio, ".reirin", .{});
    defer root.close(zio);
    {
        var file = try root.createFile(zio, "credentials.json", .{ .permissions = io_mod.private_file_permissions });
        defer file.close(zio);
        try file.writeStreamingAll(
            zio,
            "{\"providers\":{\"remote\":{\"api_key\":\"sk-remote\"}}," ++
                "\"gateway\":{\"https://rr.example\":{\"token\":\"rr_first\",\"expires_at\":\"2027-01-15T00:00:00Z\",\"name\":\"ann\",\"label\":\"laptop\"}," ++
                "\"http://127.0.0.1:9\":{\"token\":\"rr_local\",\"expires_at\":\"e\",\"name\":\"bob\",\"label\":\"ci\"}}}\n",
        );
    }
    {
        const lock = try root.createFile(zio, lock_file_name, .{ .permissions = io_mod.private_file_permissions });
        lock.close(zio);
    }
    try putGateway(alloc, url, .{ .token = "rr_second", .expires_at = "2027-02-01T00:00:00Z", .name = "ann", .label = "laptop" });
    try put(alloc, "other", "sk-other");

    const read_bytes = struct {
        fn run(dir: std.Io.Dir) ![]u8 {
            var file = try dir.openFile(io_mod.getIo(), "credentials.json", .{});
            defer file.close(io_mod.getIo());
            return io_mod.readFileToEnd(std.testing.allocator, &file, max_store_bytes);
        }
    }.run;
    const bytes = try read_bytes(root);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings(
        "{\"providers\":{\"remote\":{\"api_key\":\"sk-remote\"},\"other\":{\"api_key\":\"sk-other\"}}," ++
            "\"gateway\":{\"https://rr.example\":{\"token\":\"rr_second\",\"expires_at\":\"2027-02-01T00:00:00Z\",\"name\":\"ann\",\"label\":\"laptop\"}," ++
            "\"http://127.0.0.1:9\":{\"token\":\"rr_local\",\"expires_at\":\"e\",\"name\":\"bob\",\"label\":\"ci\"}}}\n",
        bytes,
    );
    const file_stat = try root.statFile(zio, "credentials.json", .{ .follow_symlinks = false });
    if (@import("builtin").os.tag != .windows) try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), file_stat.permissions.toMode() & 0o777);

    const loaded = (try loadGateway(alloc, url)).?;
    defer loaded.deinit(alloc);
    try std.testing.expectEqualStrings("rr_second", loaded.token);
    try std.testing.expectEqualStrings("2027-02-01T00:00:00Z", loaded.expires_at);

    // A stale token never deletes a newer login; the matching one does.
    try std.testing.expect(!try removeGateway(alloc, url, "rr_first"));
    try std.testing.expect(try removeGateway(alloc, url, "rr_second"));
    try std.testing.expect(try loadGateway(alloc, url) == null);
    try std.testing.expect(try removeGateway(alloc, "http://127.0.0.1:9", null));

    const after = try read_bytes(root);
    defer alloc.free(after);
    try std.testing.expectEqualStrings("{\"providers\":{\"remote\":{\"api_key\":\"sk-remote\"},\"other\":{\"api_key\":\"sk-other\"}}}\n", after);
    const key = (try load(alloc, "remote")).?;
    defer secret.zeroAndFree(alloc, key);
    try std.testing.expectEqualStrings("sk-remote", key);

    try std.testing.expectError(error.InvalidApiKey, putGateway(alloc, url, .{ .token = "rr bad", .expires_at = "e", .name = "n", .label = "l" }));
    try std.testing.expectError(error.InvalidGatewayLogin, putGateway(alloc, url, .{ .token = "rr_ok", .expires_at = "e", .name = "n", .label = "a\nb" }));
}

test "gateway lookup accepts an explicit profile without changing process HOME" {
    const alloc = std.testing.allocator;
    var process_home: test_env.LeaseHome = undefined;
    try process_home.install(alloc);
    defer process_home.deinit(alloc);
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, other.dir, ".");
    defer alloc.free(home);
    const zio = io_mod.getIo();
    try other.dir.createDir(zio, ".reirin", io_mod.private_dir_permissions);
    const root = try other.dir.openDir(zio, ".reirin", .{});
    defer root.close(zio);
    {
        var file = try root.createFile(zio, "credentials.json", .{ .permissions = io_mod.private_file_permissions });
        defer file.close(zio);
        try file.writeStreamingAll(zio, "{\"gateway\":{\"https://rr.example\":{\"token\":\"rr_explicit\",\"expires_at\":\"e\",\"name\":\"ann\",\"label\":\"desktop\"}}}");
    }
    const login = (try loadGatewayFromHome(alloc, home, "https://rr.example")).?;
    defer login.deinit(alloc);
    try std.testing.expectEqualStrings("rr_explicit", login.token);
    try std.testing.expect(io_mod.environMap() == &process_home.environ);
    try std.testing.expectEqualStrings(process_home.home, io_mod.environMap().?.get("HOME").?);
    try std.testing.expect(try loadGateway(alloc, "https://rr.example") == null);
}
