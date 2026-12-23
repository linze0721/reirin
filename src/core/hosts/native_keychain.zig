const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const cancel_wait = @import("../shared/cancel_wait.zig");
const builtin = @import("builtin");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const test_config = @import("../config/test_config.zig");
const secret = @import("../auth/secret.zig");
const test_tier = @import("test_tier");

const mcp_credentials_service_name = "REIRIN_MCP_OAUTH_CREDENTIALS_V1";

/// Backing store for a resolved account name. Must outlive any argv built from it.
const AccountBuffer = [256]u8;

const passwd_scratch_bytes = 2048;
const max_mcp_credentials_bytes: usize = 1024 * 1024;
const keychain_process_timeout: std.Io.Timeout = .{
    .duration = .{
        .raw = .{ .nanoseconds = 10 * std.time.ns_per_s },
        .clock = .awake,
    },
};

pub const Error = error{
    Cancelled,
    UnsupportedPlatform,
    UserNotSet,
    KeychainItemNotFound,
    KeychainReadFailed,
    KeychainWriteFailed,
    KeychainDeleteFailed,
};

pub fn isAvailable() bool {
    return builtin.os.tag == .macos;
}

pub fn isDisabled() bool {
    return test_config.get().disable_keychain orelse false;
}

pub fn userDefaultKeychainAvailable(alloc: std.mem.Allocator) Error!bool {
    return userDefaultKeychainAvailableControlled(alloc, null);
}

pub fn userDefaultKeychainAvailableCancellable(
    alloc: std.mem.Allocator,
    cancel_flag: *const std.atomic.Value(bool),
) Error!bool {
    return userDefaultKeychainAvailableControlled(alloc, cancel_flag);
}

fn userDefaultKeychainAvailableControlled(
    alloc: std.mem.Allocator,
    cancel_flag: ?*const std.atomic.Value(bool),
) Error!bool {
    if (!isAvailable()) return false;
    const result = runMcpKeychainProcess(
        alloc,
        &.{ "/usr/bin/security", "default-keychain", "-d", "user" },
        cancel_flag,
        .limited(4096),
    ) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        telemetry.log(.err, "keychain", .{}, "availability failed step=spawn err={s}", .{@errorName(err)});
        return error.KeychainReadFailed;
    };
    defer mem_utils.free(alloc, result.stdout);
    defer mem_utils.free(alloc, result.stderr);
    switch (result.term) {
        .exited => |code| {
            if (code == 0) return true;
            telemetry.log(.warn, "keychain", .{}, "availability unavailable exit_code={d}", .{code});
            return false;
        },
        else => {},
    }
    telemetry.log(.err, "keychain", .{}, "availability failed step=default term={t}", .{result.term});
    return error.KeychainReadFailed;
}

/// Returns a slice borrowing `buf`. `USER` stays authoritative when set, because it
/// is the only way to target a non-login account. ACP clients launched by GUI editors
/// inherit a thinner environment than a shell, so the operating system supplies the
/// account when `USER` is absent instead of failing the read.
fn accountName(buf: *AccountBuffer) Error![]const u8 {
    if (io_mod.getenv("USER")) |user| {
        if (user.len > 0 and user.len <= buf.len) {
            @memcpy(buf[0..user.len], user);
            return buf[0..user.len];
        }
    }
    if (osAccountName(buf)) |name| {
        telemetry.log(.warn, "keychain", .{}, "account resolved from os; step=env unavailable", .{});
        return name;
    }
    telemetry.log(.err, "keychain", .{}, "account failed step=resolve err=UserNotSet", .{});
    return error.UserNotSet;
}

fn osAccountName(buf: *AccountBuffer) ?[]const u8 {
    if (comptime builtin.os.tag == .macos) return posixAccountName(buf);
    return null;
}

fn posixAccountName(buf: *AccountBuffer) ?[]const u8 {
    var entry: std.c.passwd = undefined;
    var scratch: [passwd_scratch_bytes]u8 = undefined;
    var found: ?*std.c.passwd = null;
    if (std.c.getpwuid_r(std.c.getuid(), &entry, &scratch, scratch.len, &found) != 0) return null;

    const record = found orelse return null;
    const name_ptr = record.name orelse return null;
    const name = std.mem.span(name_ptr);
    if (name.len == 0 or name.len > buf.len) return null;
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

pub fn loadMcpCredentials(alloc: std.mem.Allocator) !?[]u8 {
    return loadMcpValueMacControlled(alloc, mcp_credentials_service_name, null);
}

pub fn loadMcpCredentialsCancellable(
    alloc: std.mem.Allocator,
    cancel_flag: *const std.atomic.Value(bool),
) !?[]u8 {
    return loadMcpValueMacControlled(
        alloc,
        mcp_credentials_service_name,
        cancel_flag,
    );
}

// `security add-generic-password -w` uses a 128-byte interactive buffer. MCP's
// aggregate credential store is larger, so use the native Security API through
// the stable system osascript host. Account and service are non-secret argv;
// credential bytes travel only through stdin/stdout.
const mcp_keychain_script =
    \\ObjC.import("Security");
    \\ObjC.import("Foundation");
    \\const object = (value) => ObjC.castRefToObject(value);
    \\function query(account, service) {
    \\    const value = $.NSMutableDictionary.alloc.init;
    \\    value.setObjectForKey(object($.kSecClassGenericPassword), object($.kSecClass));
    \\    value.setObjectForKey($(account), object($.kSecAttrAccount));
    \\    value.setObjectForKey($(service), object($.kSecAttrService));
    \\    return value;
    \\}
    \\function failed(status) {
    \\    throw new Error("keychain status=" + status);
    \\}
    \\function run(argv) {
    \\    const operation = argv[0];
    \\    // A system launchd job can inherit an implicit Keychain from the
    \\    // system security session, even when this user has a writable default.
    \\    const keychain = Ref();
    \\    const status = $.SecKeychainCopyDomainDefault($.kSecPreferencesDomainUser, keychain);
    \\    if (status !== 0) throw new Error("user default keychain status=" + status);
    \\    const target = object(keychain[0]);
    \\    const value = query(argv[1], argv[2]);
    \\    value.setObjectForKey($.NSArray.arrayWithObject(target), object($.kSecMatchSearchList));
    \\    if (operation === "load") {
    \\        value.setObjectForKey($.NSNumber.numberWithBool(true), object($.kSecReturnData));
    \\        value.setObjectForKey(object($.kSecMatchLimitOne), object($.kSecMatchLimit));
    \\        const result = Ref();
    \\        const status = $.SecItemCopyMatching(value, result);
    \\        if (status === -25300) return;
    \\        if (status !== 0) failed(status);
    \\        $.NSFileHandle.fileHandleWithStandardOutput.writeData(
    \\            ObjC.castRefToObject(result[0]),
    \\        );
    \\        return;
    \\    }
    \\    if (operation === "store") {
    \\        const secret = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
    \\        if (secret.length === 0) failed(-50);
    \\        const update = $.NSMutableDictionary.alloc.init;
    \\        update.setObjectForKey(secret, object($.kSecValueData));
    \\        const updateStatus = $.SecItemUpdate(value, update);
    \\        if (updateStatus === 0) return;
    \\        if (updateStatus !== -25300) failed(updateStatus);
    \\        value.removeObjectForKey(object($.kSecMatchSearchList));
    \\        value.setObjectForKey(target, object($.kSecUseKeychain));
    \\        value.setObjectForKey(secret, object($.kSecValueData));
    \\        const addStatus = $.SecItemAdd(value, null);
    \\        if (addStatus !== 0) failed(addStatus);
    \\        return;
    \\    }
    \\    if (operation === "delete") {
    \\        const status = $.SecItemDelete(value);
    \\        if (status === 0) return "1";
    \\        if (status === -25300) return "0";
    \\        failed(status);
    \\    }
    \\    failed(-50);
    \\}
;

pub fn storeMcpCredentials(value: []const u8) Error!void {
    return storeMcpCredentialsControlled(value, null);
}

pub fn storeMcpCredentialsCancellable(
    value: []const u8,
    cancel_flag: *const std.atomic.Value(bool),
) Error!void {
    return storeMcpCredentialsControlled(value, cancel_flag);
}

fn storeMcpCredentialsControlled(
    value: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) Error!void {
    if (!isAvailable()) return error.UnsupportedPlatform;
    if (value.len == 0 or value.len > max_mcp_credentials_bytes) {
        return error.KeychainWriteFailed;
    }

    if (comptime builtin.os.tag == .macos) {
        return storeMcpValueMacControlled(
            mcp_credentials_service_name,
            value,
            cancel_flag,
        );
    }
    return error.UnsupportedPlatform;
}

pub fn deleteMcpCredentials(alloc: std.mem.Allocator) Error!bool {
    return deleteMcpValueMac(alloc, mcp_credentials_service_name);
}

fn writeFailed(step: []const u8, err: anyerror) Error {
    telemetry.log(.err, "keychain", .{}, "store failed step={s} err={s}", .{ step, @errorName(err) });
    return error.KeychainWriteFailed;
}

fn writeFailedTerm(step: []const u8, term: std.process.Child.Term) Error {
    telemetry.log(.err, "keychain", .{}, "store failed step={s} term={t}", .{ step, term });
    return error.KeychainWriteFailed;
}

fn mcpScriptArgv(
    operation: []const u8,
    account: []const u8,
    service: []const u8,
) [8][]const u8 {
    return .{
        "/usr/bin/osascript",
        "-l",
        "JavaScript",
        "-e",
        mcp_keychain_script,
        operation,
        account,
        service,
    };
}

fn loadMcpValueMacControlled(
    alloc: std.mem.Allocator,
    service: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) Error!?[]u8 {
    if (!isAvailable()) return error.UnsupportedPlatform;

    var account_buf: AccountBuffer = undefined;
    const account = try accountName(&account_buf);
    const argv = mcpScriptArgv("load", account, service);
    const result = runMcpKeychainProcess(
        alloc,
        &argv,
        cancel_flag,
        .limited(max_mcp_credentials_bytes + 1),
    ) catch |err| {
        if (err == error.Cancelled) return error.Cancelled;
        telemetry.log(.err, "keychain", .{}, "load failed step=native err={s}", .{@errorName(err)});
        return error.KeychainReadFailed;
    };
    defer mem_utils.free(alloc, result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        secret.zeroAndFree(alloc, result.stdout);
        telemetry.log(.err, "keychain", .{}, "load failed step=native term={t}", .{result.term});
        return error.KeychainReadFailed;
    }
    if (result.stdout.len == 0) {
        mem_utils.free(alloc, result.stdout);
        return error.KeychainItemNotFound;
    }
    if (result.stdout.len > max_mcp_credentials_bytes) {
        secret.zeroAndFree(alloc, result.stdout);
        return error.KeychainReadFailed;
    }
    return result.stdout;
}

const McpKeychainRunContext = struct {
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    stdout_limit: std.Io.Limit,
};

const McpKeychainRunEvent = union(enum) {
    process: anyerror!std.process.RunResult,
    cancelled: anyerror!void,
};

fn runMcpKeychainChild(
    context: *const McpKeychainRunContext,
) anyerror!std.process.RunResult {
    return std.process.run(context.alloc, io_mod.getIo(), .{
        .argv = context.argv,
        .stdout_limit = context.stdout_limit,
        .stderr_limit = .limited(4096),
        .timeout = keychain_process_timeout,
    });
}

fn runMcpKeychainProcess(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    stdout_limit: std.Io.Limit,
) anyerror!std.process.RunResult {
    const flag = cancel_flag orelse return runMcpKeychainChild(&.{
        .alloc = alloc,
        .argv = argv,
        .stdout_limit = stdout_limit,
    });
    var context = McpKeychainRunContext{
        .alloc = alloc,
        .argv = argv,
        .stdout_limit = stdout_limit,
    };
    var select_buffer: [2]McpKeychainRunEvent = undefined;
    var select: std.Io.Select(McpKeychainRunEvent) = .init(
        io_mod.getIo(),
        &select_buffer,
    );
    io_mod.selectConcurrent(&select, .process, runMcpKeychainChild, .{&context}) catch |err|
        return err;
    io_mod.selectConcurrent(
        &select,
        .cancelled,
        cancel_wait.waitForCancellation,
        .{flag},
    ) catch |err| {
        select.cancelDiscard();
        return err;
    };
    const event = select.await() catch |err| {
        select.cancelDiscard();
        return err;
    };
    return switch (event) {
        .process => |result| blk: {
            select.cancelDiscard();
            break :blk result catch |err| return err;
        },
        .cancelled => |result| {
            result catch |err| {
                select.cancelDiscard();
                return err;
            };
            select.cancelDiscard();
            return error.Cancelled;
        },
    };
}

const McpStoreEvent = union(enum) {
    wait: anyerror!std.process.Child.Term,
    timeout: anyerror!void,
    cancelled: anyerror!void,
};

const McpStoreWaitContext = struct {
    child: *std.process.Child,
    reaped: std.atomic.Value(bool) = .init(false),
};

fn waitForMcpStoreChild(context: *McpStoreWaitContext) anyerror!std.process.Child.Term {
    const term = try context.child.wait(io_mod.getIo());
    context.reaped.store(true, .release);
    return term;
}

/// Ensures an un-reaped child is terminated and reaped after a cancelled wait.
/// Zig 0.16's `childWaitPosix` runs `defer childCleanupPosix(child)` even on
/// `error.Canceled`, clearing `child.id` without killing the process.
fn reapCancelledChild(child: *std.process.Child, saved_id: ?std.process.Child.Id, reaped: bool) void {
    if (reaped) return;
    if (child.id == null) child.id = saved_id;
    child.kill(io_mod.getIo());
}

fn waitForMcpStoreTimeout(timeout: std.Io.Timeout) anyerror!void {
    return std.Io.Timeout.sleep(timeout, io_mod.getIo());
}

fn waitForMcpStore(
    child: *std.process.Child,
    cancel_flag: ?*const std.atomic.Value(bool),
) Error!std.process.Child.Term {
    return waitForMcpStoreWithTimeout(child, cancel_flag, keychain_process_timeout);
}

fn waitForMcpStoreWithTimeout(
    child: *std.process.Child,
    cancel_flag: ?*const std.atomic.Value(bool),
    timeout: std.Io.Timeout,
) Error!std.process.Child.Term {
    const saved_id = child.id;
    var wait_ctx: McpStoreWaitContext = .{ .child = child };
    var select_buffer: [3]McpStoreEvent = undefined;
    var select: std.Io.Select(McpStoreEvent) = .init(io_mod.getIo(), &select_buffer);
    io_mod.selectConcurrent(&select, .wait, waitForMcpStoreChild, .{&wait_ctx}) catch |err|
        return writeFailed("native_wait_start", err);
    defer {
        select.cancelDiscard();
        reapCancelledChild(child, saved_id, wait_ctx.reaped.load(.acquire));
    }
    io_mod.selectConcurrent(&select, .timeout, waitForMcpStoreTimeout, .{timeout}) catch |err|
        return writeFailed("native_timeout_start", err);
    if (cancel_flag) |flag| {
        io_mod.selectConcurrent(
            &select,
            .cancelled,
            cancel_wait.waitForCancellation,
            .{flag},
        ) catch |err| return writeFailed("native_cancel_start", err);
    }
    const event = select.await() catch |err|
        return writeFailed("native_wait", err);
    return switch (event) {
        .wait => |result| result catch |err| writeFailed("native_wait", err),
        .timeout => |result| {
            result catch |err| return writeFailed("native_timeout", err);
            return writeFailed("native_wait", error.Timeout);
        },
        .cancelled => |result| {
            result catch |err| return writeFailed("native_cancel", err);
            return error.Cancelled;
        },
    };
}

fn storeMcpValueMacControlled(
    service: []const u8,
    value: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) Error!void {
    var account_buf: AccountBuffer = undefined;
    const account = try accountName(&account_buf);
    const argv = mcpScriptArgv("store", account, service);
    var child = std.process.spawn(io_mod.getIo(), .{
        .argv = &argv,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| return writeFailed("native_spawn", err);
    defer child.kill(io_mod.getIo());

    var input = child.stdin orelse return writeFailed("native_stdin", error.BrokenPipe);
    child.stdin = null;
    var input_open = true;
    defer if (input_open) input.close(io_mod.getIo());
    input.writeStreamingAll(io_mod.getIo(), value) catch |err|
        return writeFailed("native_write", err);
    input.close(io_mod.getIo());
    input_open = false;

    const term = try waitForMcpStore(&child, cancel_flag);
    if (term != .exited or term.exited != 0) {
        return writeFailedTerm("native_exit", term);
    }
}

fn deleteMcpValueMac(
    alloc: std.mem.Allocator,
    service: []const u8,
) Error!bool {
    if (!isAvailable()) return error.UnsupportedPlatform;

    var account_buf: AccountBuffer = undefined;
    const account = try accountName(&account_buf);
    const argv = mcpScriptArgv("delete", account, service);
    const result = std.process.run(alloc, io_mod.getIo(), .{
        .argv = &argv,
        .stdout_limit = .limited(16),
        .stderr_limit = .limited(4096),
        .timeout = keychain_process_timeout,
    }) catch |err| {
        telemetry.log(.err, "keychain", .{}, "delete failed step=native err={s}", .{@errorName(err)});
        return error.KeychainDeleteFailed;
    };
    defer mem_utils.free(alloc, result.stdout);
    defer mem_utils.free(alloc, result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        telemetry.log(.err, "keychain", .{}, "delete failed step=native term={t}", .{result.term});
        return error.KeychainDeleteFailed;
    }
    const marker = std.mem.trim(u8, result.stdout, "\r\n");
    if (std.mem.eql(u8, marker, "1")) return true;
    if (std.mem.eql(u8, marker, "0")) return false;
    return error.KeychainDeleteFailed;
}

test "account name resolves from the operating system when USER is unset" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "macOS account lookup required");
    try std.testing.expect(io_mod.getenv("USER") == null);

    var buf: AccountBuffer = undefined;
    const account = try accountName(&buf);
    var os_buf: AccountBuffer = undefined;
    try std.testing.expectEqualStrings(posixAccountName(&os_buf) orelse return error.UserNotSet, account);
    try std.testing.expectEqual(@intFromPtr(&buf), @intFromPtr(account.ptr));
}

/// A headless account can have no default Keychain: `security
/// show-keychain-info` then names `<NULL>`, and every write fails with
/// errSecNoSuchKeychain (-61). The round trip needs a real default Keychain.
fn defaultKeychainMissingForTest() !bool {
    const alloc = std.testing.allocator;
    const result = try std.process.run(alloc, std.testing.io, .{
        .argv = &.{ "/usr/bin/security", "show-keychain-info" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = keychain_process_timeout,
    });
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    const marker = "Keychain \"<NULL>\"";
    return std.mem.find(u8, result.stdout, marker) != null or
        std.mem.find(u8, result.stderr, marker) != null;
}

test "MCP Keychain storage round-trips values beyond the security prompt limit" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "macOS Keychain required");
    if (isDisabled()) return test_tier.skip(.missing_tool, "Keychain is disabled");
    const available = userDefaultKeychainAvailable(std.testing.allocator) catch
        return test_tier.skip(.missing_tool, "user default Keychain cannot be probed");
    if (!available) {
        return test_tier.skip(.missing_tool, "user default Keychain is unavailable");
    }
    if (try defaultKeychainMissingForTest()) {
        return test_tier.skip(.missing_fixture, "account has no default Keychain");
    }

    const alloc = std.testing.allocator;
    // Login Keychain items survive CI runs and retain their creating host's ACL.
    // Use OS randomness, not the test runner's reproducible seed, to avoid reusing
    // an item that could require an interactive authorization prompt to update.
    var nonce: [16]u8 = undefined;
    try std.Io.randomSecure(io_mod.getIo(), &nonce);
    const nonce_hex = std.fmt.bytesToHex(nonce, .lower);
    var service_buf: [96]u8 = undefined;
    const test_mcp_service = try std.fmt.bufPrint(&service_buf, "REIRIN_TEST_MCP_OAUTH_CREDENTIALS_V1_{s}", .{nonce_hex});
    const written = "mcp-credential-section-" ** 32;

    // Register cleanup before the write: a failed child may still create an item.
    defer _ = deleteMcpValueMac(alloc, test_mcp_service) catch false;
    try storeMcpValueMacControlled(test_mcp_service, written, null);

    const read_back = (try loadMcpValueMacControlled(alloc, test_mcp_service, null)) orelse
        return error.KeychainItemNotFound;
    defer secret.zeroAndFree(alloc, read_back);
    try std.testing.expectEqualStrings(written, read_back);
    try std.testing.expect(try deleteMcpValueMac(alloc, test_mcp_service));
    try std.testing.expectError(
        error.KeychainItemNotFound,
        loadMcpValueMacControlled(alloc, test_mcp_service, null),
    );
}

// The child announces that it is running, then blocks opening a second FIFO.
// Cancellation therefore cannot race ahead of spawn, and needs no timing margin.
const KeychainChildFixture = struct {
    tmp: std.testing.TmpDir,
    ready_path: []u8,
    blocked_path: []u8,
    ready: std.Io.File,
    cancel: std.atomic.Value(bool) = .init(false),
    observed_ready: bool = false,
    thread: ?std.Thread = null,

    fn init() !KeychainChildFixture {
        const alloc = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const ready_path = try std.fs.path.join(alloc, &.{ root, "ready" });
        errdefer alloc.free(ready_path);
        const blocked_path = try std.fs.path.join(alloc, &.{ root, "blocked" });
        errdefer alloc.free(blocked_path);
        const result = std.process.run(alloc, std.testing.io, .{
            .argv = &.{ "/usr/bin/mkfifo", ready_path, blocked_path },
        }) catch |err| switch (err) {
            error.FileNotFound => return test_tier.skip(.missing_tool, "mkfifo is unavailable"),
            else => return err,
        };
        defer alloc.free(result.stdout);
        defer alloc.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        const ready = try tmp.dir.openFile(std.testing.io, "ready", .{ .mode = .read_write });
        return .{ .tmp = tmp, .ready_path = ready_path, .blocked_path = blocked_path, .ready = ready };
    }

    fn argv(self: *const KeychainChildFixture) [6][]const u8 {
        return .{ "/bin/sh", "-c", "printf x > \"$1\"; read token < \"$2\"", "keychain-child", self.ready_path, self.blocked_path };
    }

    fn cancelWhenReady(self: *KeychainChildFixture) void {
        var marker: [1]u8 = undefined;
        const n = self.ready.readStreaming(std.testing.io, &.{&marker}) catch 0;
        self.observed_ready = n == 1 and marker[0] == 'x';
        self.cancel.store(true, .release);
    }

    fn start(self: *KeychainChildFixture) !void {
        self.thread = try std.Thread.spawn(.{}, cancelWhenReady, .{self});
    }

    fn finish(self: *KeychainChildFixture) !void {
        self.thread.?.join();
        self.thread = null;
        try std.testing.expect(self.observed_ready);
    }

    fn deinit(self: *KeychainChildFixture) void {
        if (self.thread) |thread| {
            // Also release the reader if spawning the child failed.
            self.ready.writeStreamingAll(std.testing.io, "x") catch {};
            thread.join();
        }
        self.ready.close(std.testing.io);
        std.testing.allocator.free(self.ready_path);
        std.testing.allocator.free(self.blocked_path);
        self.tmp.cleanup();
    }
};

test "cancellable MCP Keychain runner interrupts and reaps a stalled child" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        return test_tier.skip(.platform_unsupported, "POSIX child process required");
    }
    var fixture = try KeychainChildFixture.init();
    defer fixture.deinit();
    try fixture.start();
    const argv = fixture.argv();
    try std.testing.expectError(
        error.Cancelled,
        runMcpKeychainProcess(
            std.testing.allocator,
            &argv,
            &fixture.cancel,
            .limited(16),
        ),
    );
    try fixture.finish();
}

test "cancellable MCP Keychain store wait interrupts a stalled child" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        return test_tier.skip(.platform_unsupported, "POSIX child process required");
    }
    var fixture = try KeychainChildFixture.init();
    defer fixture.deinit();
    const argv = fixture.argv();
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const child_pid = child.id.?;
    defer child.kill(std.testing.io);
    try fixture.start();
    try std.testing.expectError(
        error.Cancelled,
        waitForMcpStore(&child, &fixture.cancel),
    );
    try std.testing.expect(child.id == null);
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(child_pid, @enumFromInt(0)));
    try fixture.finish();
}

test "MCP Keychain store wait reports an expired deadline without cancellation" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        return test_tier.skip(.platform_unsupported, "POSIX child process required");
    }
    var fixture = try KeychainChildFixture.init();
    defer fixture.deinit();
    const argv = fixture.argv();
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const child_pid = child.id.?;
    defer child.kill(std.testing.io);
    try std.testing.expectError(
        error.KeychainWriteFailed,
        waitForMcpStoreWithTimeout(&child, null, .{
            .deadline = @import("../shared/test_env.zig").awakeTimestamp(0),
        }),
    );
    try std.testing.expect(child.id == null);
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(child_pid, @enumFromInt(0)));
}
