const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const settings_store = @import("../config/settings_store.zig");
const test_env = @import("../shared/test_env.zig");
const test_tier = @import("test_tier");

const Allocator = std.mem.Allocator;
const unit_name = "reirin-daemon.service";
const launchd_label = "dev.reirin.daemon";
const run_key = "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Run";
const run_value = "ReirinDaemon";

pub const Snapshot = struct {
    enabled: bool,
    /// Owned by the caller, including on Windows where this names a registry value.
    unit_path: []const u8,
};

/// Reads the profile preference without spawning a service manager. Suitable
/// for the daemon's keep-alive observations; status() queries OS registration.
pub fn configuredEnabled(alloc: Allocator) !bool {
    return settings_store.readDaemonAutostart(alloc);
}

/// The caller owns the returned unit_path and frees it with alloc.
pub fn status(alloc: Allocator) !Snapshot {
    const path = try unitPath(alloc);
    errdefer alloc.free(path);
    const enabled = switch (builtin.os.tag) {
        .linux => try systemdEnabled(alloc, path),
        .macos => try launchdEnabled(alloc, path),
        .windows => try windowsEnabled(alloc),
        else => return error.NotSupported,
    };
    return .{ .enabled = enabled, .unit_path = path };
}

/// Registers the absolute executable with "daemon run" and persists the
/// profile-only preference. Failed enables restore the previous registration,
/// remove directories they created, and never leave the preference true. The
/// caller owns the returned unit_path.
pub fn set(alloc: Allocator, enabled: bool) !Snapshot {
    // Clear a stale true preference before any fallible preparation or OS
    // mutation. A failed enable must never keep the daemon alive as enabled.
    if (enabled) try clearPreference(alloc);
    const path = try unitPath(alloc);
    errdefer alloc.free(path);
    if (enabled) {
        var attempt: EnableAttempt = .{};
        defer if (attempt.original_file) |data| alloc.free(data);
        enable(alloc, path, &attempt) catch |err| {
            rollbackEnable(alloc, path, &attempt) catch return error.AutostartRollbackFailed;
            return err;
        };
        savePreference(alloc, true) catch {
            // A persistence error may occur after its rename. Try both parts
            // of rollback even if one fails, rather than abandoning cleanup.
            var failed = false;
            rollbackEnable(alloc, path, &attempt) catch {
                failed = true;
            };
            clearPreference(alloc) catch {
                failed = true;
            };
            if (failed) return error.AutostartRollbackFailed;
            return error.AutostartSettingsWriteFailed;
        };
    } else {
        switch (builtin.os.tag) {
            .linux => try disableSystemd(alloc, path),
            .macos => try setLaunchd(alloc, path, false, null),
            .windows => try setWindows(alloc, false, null),
            else => return error.NotSupported,
        }
        try savePreference(alloc, false);
    }
    return .{ .enabled = enabled, .unit_path = path };
}

/// Writes false only over a stored true, so a failed enable on a profile
/// without the preference creates no settings file or key. An unreadable
/// preference may still be true: attempt the write and report its failure.
fn clearPreference(alloc: Allocator) !void {
    if (configuredEnabled(alloc) catch true) try savePreference(alloc, false);
}

fn savePreference(alloc: Allocator, enabled: bool) !void {
    if (comptime builtin.is_test) {
        if (test_boundary) |boundary| {
            if (enabled and boundary.fail_settings_enable) {
                if (boundary.fail_settings_after_write) {
                    settings_store.writeDaemonAutostart(alloc, true) catch return error.AutostartSettingsWriteFailed;
                }
                return error.AutostartSettingsWriteFailed;
            }
        }
    }
    settings_store.writeDaemonAutostart(alloc, enabled) catch return error.AutostartSettingsWriteFailed;
}

const EnableAttempt = struct {
    original_file: ?[]u8 = null,
    wrote_file: bool = false,
    /// Length of the shallowest unit directory prefix this attempt created.
    created_dir: ?usize = null,
    was_enabled: bool = false,
    manager_enable_attempted: bool = false,
    registry_write_attempted: bool = false,
};

fn enable(alloc: Allocator, path: []const u8, attempt: *EnableAttempt) !void {
    switch (builtin.os.tag) {
        .linux => {
            const data = try systemdUnit(alloc);
            defer alloc.free(data);
            // Reach the user manager before any file I/O. show-environment
            // only reads its environment: a missing executable fails to spawn,
            // and a manager without a reachable user bus (containers, non
            // systemd init) exits nonzero, while a degraded but running
            // manager still succeeds, unlike is-system-running.
            try require(alloc, &.{ "systemctl", "--user", "show-environment" }, error.SystemdUserManagerUnavailable);
            try readOriginal(alloc, path, attempt);
            if (attempt.original_file != null) attempt.was_enabled = try systemdEnabled(alloc, path);
            try enableSystemd(alloc, path, data, attempt);
        },
        .macos => {
            try readOriginal(alloc, path, attempt);
            try setLaunchd(alloc, path, true, attempt);
        },
        .windows => try setWindows(alloc, true, attempt),
        else => return error.NotSupported,
    }
}

fn readOriginal(alloc: Allocator, path: []const u8, attempt: *EnableAttempt) !void {
    // Refuse symlinks, hardlinks and nonregular files. A failed
    // registration must not destroy an unrelated target or its data.
    var file = io_mod.openExistingRegularFile(.cwd(), path, .read_only) catch |err| switch (@as(anyerror, err)) {
        error.FileNotFound => return,
        error.DurablePathUnsafe => return error.AutostartRegistrationConflict,
        else => return error.AutostartUnitWriteFailed,
    };
    defer file.close(io_mod.getIo());
    attempt.original_file = io_mod.readFileToEnd(alloc, &file, 64 * 1024) catch return error.AutostartUnitWriteFailed;
}

fn rollbackEnable(alloc: Allocator, path: []const u8, attempt: *const EnableAttempt) !void {
    // Service-manager cleanup is best effort: an unavailable user bus must
    // not prevent removing the login file. Never disable an existing enabled
    // registration, or bootout the daemon handling this request on macOS.
    switch (builtin.os.tag) {
        .linux => if (attempt.manager_enable_attempted and !attempt.was_enabled) {
            require(alloc, &.{ "systemctl", "--user", "disable", unit_name }, error.AutostartCommandFailed) catch {};
        },
        .macos => if (attempt.manager_enable_attempted and !attempt.was_enabled) {
            var service_buf: [128]u8 = undefined;
            const service = std.fmt.bufPrint(&service_buf, "gui/{d}/" ++ launchd_label, .{std.c.getuid()}) catch unreachable;
            require(alloc, &.{ "/bin/launchctl", "disable", service }, error.AutostartCommandFailed) catch {};
        },
        .windows => if (attempt.registry_write_attempted and try windowsEnabled(alloc)) {
            const reg = try registryExecutable(alloc);
            defer alloc.free(reg);
            try require(alloc, &.{ reg, "delete", run_key, "/v", run_value, "/f" }, error.AutostartRollbackFailed);
        },
        else => {},
    }
    if (attempt.wrote_file) {
        if (comptime builtin.is_test) {
            if (test_boundary) |boundary| {
                if (boundary.fail_file_rollback) return error.AutostartRollbackFailed;
            }
        }
        if (attempt.original_file) |data| {
            try write(alloc, path, data);
        } else {
            try remove(path);
        }
        if (builtin.os.tag == .linux) require(alloc, &.{ "systemctl", "--user", "daemon-reload" }, error.AutostartCommandFailed) catch {};
    }
    if (attempt.created_dir) |created| try removeCreatedDirs(path, created);
}

fn unitPath(alloc: Allocator) ![]u8 {
    return switch (builtin.os.tag) {
        .linux => std.fs.path.join(alloc, &.{ try home(), ".config", "systemd", "user", unit_name }),
        .macos => std.fs.path.join(alloc, &.{ try home(), "Library", "LaunchAgents", launchd_label ++ ".plist" }),
        .windows => alloc.dupe(u8, run_key ++ "\\" ++ run_value),
        else => error.NotSupported,
    };
}

fn home() ![]const u8 {
    const path = io_mod.getenv("HOME") orelse return error.HomeNotSet;
    if (!std.fs.path.isAbsolute(path)) return error.InvalidHome;
    return path;
}

const CommandResult = struct {
    code: u8,
    stdout: []const u8,
};

// Only tests replace the OS boundary; production always invokes the native
// executable and service manager, with no configurable fallback.
var test_boundary: ?*TestBoundary = null;

fn command(alloc: Allocator, argv: []const []const u8) !CommandResult {
    return nativeCommand(alloc, argv) catch |err| switch (@as(anyerror, err)) {
        error.FileNotFound => {
            if (std.mem.eql(u8, argv[0], "systemctl")) return error.SystemctlNotFound;
            if (std.mem.eql(u8, argv[0], "/bin/launchctl")) return error.LaunchctlNotFound;
            if (builtin.os.tag == .windows) return error.RegistryExecutableNotFound;
            return err;
        },
        else => return err,
    };
}

fn nativeCommand(alloc: Allocator, argv: []const []const u8) !CommandResult {
    if (comptime builtin.is_test) {
        if (test_boundary) |boundary| return boundary.command(alloc, argv);
    }
    const result = try std.process.run(alloc, io_mod.getIo(), .{
        .argv = argv,
        .environ_map = io_mod.environMap(),
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer alloc.free(result.stderr);
    errdefer alloc.free(result.stdout);
    const code = switch (result.term) {
        .exited => |code| code,
        else => return error.AutostartCommandFailed,
    };
    return .{ .code = code, .stdout = result.stdout };
}

fn require(alloc: Allocator, argv: []const []const u8, failure: anyerror) !void {
    const result = command(alloc, argv) catch |err| switch (@as(anyerror, err)) {
        error.SystemctlNotFound, error.LaunchctlNotFound, error.RegistryExecutableNotFound, error.OutOfMemory => return err,
        else => return failure,
    };
    defer alloc.free(result.stdout);
    if (result.code != 0) return failure;
}

fn exists(path: []const u8) !bool {
    std.Io.Dir.cwd().access(io_mod.getIo(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn remove(path: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(io_mod.getIo(), path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Returns the length of the shallowest missing ancestor of the directory
/// holding path, or null when that directory already exists.
fn firstMissingDir(path: []const u8) !?usize {
    var missing: ?usize = null;
    var dir = std.fs.path.dirname(path).?;
    while (!try exists(dir)) {
        missing = dir.len;
        dir = std.fs.path.dirname(dir) orelse break;
    }
    return missing;
}

/// Removes the directories an enable created, deepest first, keeping any
/// that gained other entries and every directory that existed before.
fn removeCreatedDirs(path: []const u8, created: usize) !void {
    var dir = std.fs.path.dirname(path).?;
    while (dir.len >= created) {
        std.Io.Dir.cwd().deleteDir(io_mod.getIo(), dir) catch |err| switch (err) {
            error.DirNotEmpty => return,
            error.FileNotFound => {},
            else => return err,
        };
        dir = std.fs.path.dirname(dir) orelse return;
    }
}

fn writeUnit(alloc: Allocator, path: []const u8, data: []const u8, attempt: *EnableAttempt) !void {
    attempt.created_dir = firstMissingDir(path) catch return error.AutostartUnitWriteFailed;
    write(alloc, path, data) catch return error.AutostartUnitWriteFailed;
    attempt.wrote_file = true;
}

fn write(alloc: Allocator, path: []const u8, data: []const u8) !void {
    if (comptime builtin.is_test) {
        if (test_boundary) |boundary| {
            if (boundary.fail_unit_write) return error.AccessDenied;
        }
    }
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), std.fs.path.dirname(path).?);
    try io_mod.writeFileAtomic(alloc, path, data);
}

fn executable(alloc: Allocator) ![]u8 {
    // Autostart must survive this process: never persist /proc/<pid>/exe or
    // the Linux pathForReexec helper's process-local /proc/self/exe.
    const path = if (comptime builtin.is_test)
        if (test_boundary) |boundary|
            try alloc.dupe(u8, boundary.executable_path)
        else
            try std.process.executablePathAlloc(io_mod.getIo(), alloc)
    else
        try std.process.executablePathAlloc(io_mod.getIo(), alloc);
    errdefer alloc.free(path);
    if (!std.fs.path.isAbsolute(path)) return error.InvalidAutostartPath;
    return path;
}

fn systemdEnabled(alloc: Allocator, path: []const u8) !bool {
    if (!try exists(path)) return false;
    const result = try command(alloc, &.{ "systemctl", "--user", "is-enabled", unit_name });
    defer alloc.free(result.stdout);
    const state = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (result.code == 0 and std.mem.eql(u8, state, "enabled")) return true;
    for ([_][]const u8{
        "disabled",        "not-found", "masked",    "masked-runtime", "static",
        "indirect",        "generated", "transient", "linked",         "linked-runtime",
        "enabled-runtime", "alias",
    }) |disabled| {
        if (std.mem.eql(u8, state, disabled)) return false;
    }
    // A missing user bus is not a disabled unit. Do not hide registration
    // failures behind the same answer as a deliberately disabled service.
    return error.AutostartCommandFailed;
}

fn systemdUnit(alloc: Allocator) ![]u8 {
    const exe = try executable(alloc);
    defer alloc.free(exe);
    const quoted = try escape(alloc, exe, .systemd);
    defer alloc.free(quoted);
    return std.fmt.allocPrint(
        alloc,
        "[Unit]\nDescription=Reirin daemon\n\n" ++
            "[Service]\nType=simple\nExecStart={s} daemon run\n" ++
            "Restart=on-failure\nRestartSec=2\n\n" ++
            "[Install]\nWantedBy=default.target\n",
        .{quoted},
    );
}

fn enableSystemd(alloc: Allocator, path: []const u8, data: []const u8, attempt: *EnableAttempt) !void {
    try writeUnit(alloc, path, data, attempt);
    try require(alloc, &.{ "systemctl", "--user", "daemon-reload" }, error.SystemdReloadFailed);
    // Do not start a competing foreground daemon from inside the existing
    // daemon's settings request. The unit starts at the next user login.
    attempt.manager_enable_attempted = true;
    try require(alloc, &.{ "systemctl", "--user", "enable", unit_name }, error.SystemdEnableFailed);
}

fn disableSystemd(alloc: Allocator, path: []const u8) !void {
    if (!try exists(path)) return;
    try require(alloc, &.{ "systemctl", "--user", "disable", unit_name }, error.AutostartCommandFailed);
    try remove(path);
    try require(alloc, &.{ "systemctl", "--user", "daemon-reload" }, error.AutostartCommandFailed);
}

fn launchdService(alloc: Allocator) ![]u8 {
    return std.fmt.allocPrint(alloc, "gui/{d}/" ++ launchd_label, .{std.c.getuid()});
}

fn launchdLoaded(alloc: Allocator, service: []const u8) !bool {
    const result = try command(alloc, &.{ "/bin/launchctl", "print", service });
    defer alloc.free(result.stdout);
    return switch (result.code) {
        0 => true,
        113 => false, // launchctl: service not found in this domain.
        else => error.AutostartCommandFailed,
    };
}

fn launchdEnabled(alloc: Allocator, path: []const u8) !bool {
    if (!try exists(path)) return false;
    const service = try launchdService(alloc);
    defer alloc.free(service);
    return launchdLoaded(alloc, service);
}

fn setLaunchd(alloc: Allocator, path: []const u8, enabled: bool, attempt: ?*EnableAttempt) !void {
    const service = try launchdService(alloc);
    defer alloc.free(service);
    if (enabled) {
        const loaded = try launchdLoaded(alloc, service);
        attempt.?.was_enabled = loaded;
        const exe = try executable(alloc);
        defer alloc.free(exe);
        const escaped = try escape(alloc, exe, .xml);
        defer alloc.free(escaped);
        const data = try std.fmt.allocPrint(
            alloc,
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
                "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
                "<plist version=\"1.0\"><dict>\n" ++
                "<key>Label</key><string>" ++ launchd_label ++ "</string>\n" ++
                "<key>ProgramArguments</key><array><string>{s}</string>" ++
                "<string>daemon</string><string>run</string></array>\n" ++
                "<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>\n" ++
                "<key>ProcessType</key><string>Background</string>\n" ++
                "</dict></plist>\n",
            .{escaped},
        );
        defer alloc.free(data);
        try writeUnit(alloc, path, data, attempt.?);
        attempt.?.manager_enable_attempted = true;
        try require(alloc, &.{ "/bin/launchctl", "enable", service }, error.LaunchdEnableFailed);
        if (!loaded) {
            const domain = try std.fmt.allocPrint(alloc, "gui/{d}", .{std.c.getuid()});
            defer alloc.free(domain);
            try require(alloc, &.{ "/bin/launchctl", "bootstrap", domain, path }, error.LaunchdBootstrapFailed);
        }
    } else {
        // bootout would terminate the daemon handling this request before it
        // can reply. Disable future launches and let the current job retire
        // under the normal idle policy instead.
        try require(alloc, &.{ "/bin/launchctl", "disable", service }, error.AutostartCommandFailed);
        try remove(path);
    }
}

fn registryExecutable(alloc: Allocator) ![]u8 {
    const root = io_mod.getenv("SystemRoot") orelse return error.SystemRootNotSet;
    if (!std.fs.path.isAbsolute(root)) return error.InvalidAutostartPath;
    return std.fs.path.join(alloc, &.{ root, "System32", "reg.exe" });
}

fn windowsEnabled(alloc: Allocator) !bool {
    const reg = try registryExecutable(alloc);
    defer alloc.free(reg);
    const result = try command(alloc, &.{ reg, "query", run_key, "/v", run_value });
    defer alloc.free(result.stdout);
    return switch (result.code) {
        0 => true,
        1 => false, // reg.exe query: the key or named value is absent.
        else => error.AutostartCommandFailed,
    };
}

fn windowsValueMatches(alloc: Allocator, expected: []const u8) !bool {
    if (comptime builtin.is_test) {
        if (test_boundary) |boundary| {
            if (boundary.windows_value_type != 1) return false;
            const value = boundary.windows_value orelse if (boundary.windows_registered) boundary.run_data[0..boundary.run_len] else return false;
            return std.mem.eql(u8, value, expected);
        }
    }
    const Native = struct {
        extern "advapi32" fn RegGetValueW(usize, [*:0]const u16, ?[*:0]const u16, u32, ?*u32, ?*anyopaque, *u32) callconv(.winapi) i32;
    };
    const key = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Run");
    const name = std.unicode.utf8ToUtf16LeStringLiteral(run_value);
    var kind: u32 = 0;
    var bytes: u32 = 0;
    // Read the original type without expanding REG_EXPAND_SZ. reg.exe's
    // redirected output uses a Windows code page, not necessarily UTF-8.
    const flags = 0x1000ffff; // RRF_NOEXPAND | RRF_RT_ANY
    const current_user: usize = @bitCast(@as(isize, -2147483647)); // HKEY_CURRENT_USER
    const queried = Native.RegGetValueW(current_user, key, name, flags, &kind, null, &bytes);
    if (queried == 2 or queried == 3) return false;
    if (queried != 0) return error.AutostartCommandFailed;
    if (kind != 1) return false; // Only REG_SZ can match our registration.
    const expected_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, expected);
    defer alloc.free(expected_w);
    if (bytes != (expected_w.len + 1) * @sizeOf(u16)) return false;
    const value = try alloc.alloc(u16, expected_w.len + 1);
    defer alloc.free(value);
    const read = Native.RegGetValueW(current_user, key, name, flags, &kind, @ptrCast(value.ptr), &bytes);
    if (read == 2 or read == 3 or read == 234) return false;
    if (read != 0) return error.AutostartCommandFailed;
    return kind == 1 and bytes == value.len * @sizeOf(u16) and value[expected_w.len] == 0 and
        std.mem.eql(u16, value[0..expected_w.len], expected_w);
}

fn setWindows(alloc: Allocator, enabled: bool, attempt: ?*EnableAttempt) !void {
    const reg = try registryExecutable(alloc);
    defer alloc.free(reg);
    if (enabled) {
        const exe = try executable(alloc);
        defer alloc.free(exe);
        const quoted = try escape(alloc, exe, .windows);
        defer alloc.free(quoted);
        const data = try std.fmt.allocPrint(alloc, "{s} daemon run", .{quoted});
        defer alloc.free(data);
        const existing = try command(alloc, &.{ reg, "query", run_key, "/v", run_value });
        defer alloc.free(existing.stdout);
        switch (existing.code) {
            0 => {
                // Do not overwrite an unrelated Run value: unlike a regular
                // unit file it may have a different registry data type.
                if (try windowsValueMatches(alloc, data)) return;
                return error.AutostartRegistrationConflict;
            },
            1 => {},
            else => return error.AutostartCommandFailed,
        }
        // Even a nonzero reg.exe exit may follow a partial registry write.
        attempt.?.registry_write_attempted = true;
        require(alloc, &.{ reg, "add", run_key, "/v", run_value, "/t", "REG_SZ", "/d", data, "/f" }, error.WindowsRunWriteFailed) catch |err| {
            // No process ran when its executable was missing, so there is no
            // new Run value to remove and no reason to obscure this error.
            if (err == error.RegistryExecutableNotFound) attempt.?.registry_write_attempted = false;
            return err;
        };
    } else if (try windowsEnabled(alloc)) {
        try require(alloc, &.{ reg, "delete", run_key, "/v", run_value, "/f" }, error.AutostartCommandFailed);
    }
}

const Escaping = enum { systemd, xml, windows };

fn escape(alloc: Allocator, value: []const u8, style: Escaping) ![]u8 {
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidAutostartPath;
    var output: std.Io.Writer.Allocating = .init(alloc);
    errdefer output.deinit();
    const writer = &output.writer;
    if (style != .xml) try writer.writeByte('"');
    var backslashes: usize = 0;
    for (value) |char| {
        if (char < 0x20) return error.InvalidAutostartPath;
        if (style == .windows) {
            if (char == '\\') {
                backslashes += 1;
                continue;
            }
            try writer.splatByteAll('\\', if (char == '"') backslashes * 2 + 1 else backslashes);
            backslashes = 0;
            try writer.writeByte(char);
            continue;
        }
        switch (style) {
            .xml => switch (char) {
                '&' => try writer.writeAll("&amp;"),
                '<' => try writer.writeAll("&lt;"),
                '>' => try writer.writeAll("&gt;"),
                '"' => try writer.writeAll("&quot;"),
                '\'' => try writer.writeAll("&apos;"),
                else => try writer.writeByte(char),
            },
            .systemd => switch (char) {
                '%' => try writer.writeAll("%%"),
                '$' => try writer.writeAll("$$"),
                '"', '\\' => {
                    try writer.writeByte('\\');
                    try writer.writeByte(char);
                },
                else => try writer.writeByte(char),
            },
            .windows => unreachable,
        }
    }
    if (style == .windows) try writer.splatByteAll('\\', backslashes * 2);
    if (style != .xml) try writer.writeByte('"');
    return output.toOwnedSlice();
}

test "daemon autostart registers an escaped user unit and preserves profile settings" {
    if (builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "systemd fixture requires Linux");
    const alloc = std.testing.allocator;
    var fixture: test_env.LeaseHome = undefined;
    try fixture.install(alloc);
    defer fixture.deinit(alloc);
    var boundary: TestBoundary = .{ .commands = .init(alloc) };
    defer boundary.commands.deinit();
    test_boundary = &boundary;
    defer test_boundary = null;
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), ".reirin");
    try fixture.tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = ".reirin/settings.json",
        .data = "{\"language\":\"ja\"}\n",
    });

    const initial = try status(alloc);
    defer alloc.free(initial.unit_path);
    try std.testing.expect(!initial.enabled);
    try std.testing.expect(!try configuredEnabled(alloc));

    const enabled = try set(alloc, true);
    defer alloc.free(enabled.unit_path);
    try std.testing.expect(enabled.enabled);
    try std.testing.expect(try configuredEnabled(alloc));
    const observed = try status(alloc);
    defer alloc.free(observed.unit_path);
    try std.testing.expect(observed.enabled);
    try std.testing.expectEqualStrings(enabled.unit_path, observed.unit_path);
    const unit = try test_env.readAbsoluteFile(alloc, enabled.unit_path, 16 * 1024);
    defer alloc.free(unit);
    try std.testing.expect(std.mem.find(u8, unit, "ExecStart=\"/opt/Reirin \\\"app\\\"/$$bin%%/reirin\\\\daemon\" daemon run\n") != null);
    const persisted = try fixture.tmp.dir.readFileAlloc(io_mod.getIo(), ".reirin/settings.json", alloc, .limited(16 * 1024));
    defer alloc.free(persisted);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, persisted, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ja", parsed.value.object.get("language").?.string);
    try std.testing.expect(parsed.value.object.get("daemon_autostart").?.bool);

    const disabled = try set(alloc, false);
    defer alloc.free(disabled.unit_path);
    try std.testing.expect(!disabled.enabled);
    try std.testing.expect(!try configuredEnabled(alloc));
    try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io_mod.getIo(), ".config/systemd/user/" ++ unit_name, .{}));
    const repeated = try set(alloc, false);
    defer alloc.free(repeated.unit_path);
    try std.testing.expect(!repeated.enabled);
    try std.testing.expectEqualStrings(
        "systemctl --user show-environment\nsystemctl --user daemon-reload\nsystemctl --user enable " ++ unit_name ++ "\n" ++
            "systemctl --user is-enabled " ++ unit_name ++ "\nsystemctl --user disable " ++ unit_name ++ "\n" ++
            "systemctl --user daemon-reload\n",
        boundary.commands.written(),
    );
}

test "daemon autostart does not persist a failed registration or hide a broken user bus" {
    if (builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "systemd fixture requires Linux");
    const alloc = std.testing.allocator;
    var fixture: test_env.LeaseHome = undefined;
    try fixture.install(alloc);
    defer fixture.deinit(alloc);
    var boundary: TestBoundary = .{ .commands = .init(alloc), .fail_action = "daemon-reload", .state = "" };
    defer boundary.commands.deinit();
    test_boundary = &boundary;
    defer test_boundary = null;
    try std.testing.expectError(error.SystemdReloadFailed, set(alloc, true));
    try std.testing.expect(!try configuredEnabled(alloc));
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), ".config/systemd/user");
    try fixture.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".config/systemd/user/" ++ unit_name, .data = "unrelated unit\n" });
    try std.testing.expectError(error.AutostartCommandFailed, status(alloc));
}

test "systemd autostart rolls back every failed enable stage and clears a stale true preference" {
    try test_tier.requireSlow();
    if (builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "systemd fixture requires Linux");
    const alloc = std.testing.allocator;
    const Case = struct {
        action: ?[]const u8 = null,
        command_error: ?anyerror = null,
        write_failure: bool = false,
        settings_failure: bool = false,
        settings_after_write: bool = false,
        expected: anyerror,
    };
    for ([_]Case{
        .{ .write_failure = true, .expected = error.AutostartUnitWriteFailed },
        .{ .action = "daemon-reload", .command_error = error.FileNotFound, .expected = error.SystemctlNotFound },
        .{ .action = "daemon-reload", .expected = error.SystemdReloadFailed },
        .{ .action = "enable", .command_error = error.FileNotFound, .expected = error.SystemctlNotFound },
        .{ .action = "enable", .expected = error.SystemdEnableFailed },
        .{ .settings_failure = true, .expected = error.AutostartSettingsWriteFailed },
        .{ .settings_failure = true, .settings_after_write = true, .expected = error.AutostartSettingsWriteFailed },
    }) |case| {
        var fixture: test_env.LeaseHome = undefined;
        try fixture.install(alloc);
        defer fixture.deinit(alloc);
        try settings_store.writeDaemonAutostart(alloc, true);
        var boundary: TestBoundary = .{
            .commands = .init(alloc),
            .fail_action = case.action,
            .fail_error = case.command_error,
            .fail_unit_write = case.write_failure,
            .fail_settings_enable = case.settings_failure,
            .fail_settings_after_write = case.settings_after_write,
        };
        defer boundary.commands.deinit();
        test_boundary = &boundary;
        defer test_boundary = null;
        try std.testing.expectError(case.expected, set(alloc, true));
        try std.testing.expect(!try configuredEnabled(alloc));
        try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io_mod.getIo(), ".config/systemd/user/" ++ unit_name, .{}));
        const observed = try status(alloc);
        defer alloc.free(observed.unit_path);
        try std.testing.expect(!observed.enabled);
    }
}

test "systemd autostart preflights the user manager before touching settings or unit directories" {
    if (builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "systemd fixture requires Linux");
    const alloc = std.testing.allocator;
    const messages = @import("../i18n/messages/daemon.zig");
    const Case = struct { command_error: ?anyerror, expected: anyerror, settings: ?[]const u8 };
    for ([_]Case{
        .{ .command_error = error.FileNotFound, .expected = error.SystemctlNotFound, .settings = null },
        .{ .command_error = null, .expected = error.SystemdUserManagerUnavailable, .settings = null },
        .{ .command_error = null, .expected = error.SystemdUserManagerUnavailable, .settings = "{\"language\":\"ja\"}\n" },
    }) |case| {
        var fixture: test_env.LeaseHome = undefined;
        try fixture.install(alloc);
        defer fixture.deinit(alloc);
        if (case.settings) |data| try test_env.writeTempFile(&fixture.tmp, ".reirin/settings.json", data);
        var boundary: TestBoundary = .{ .commands = .init(alloc), .fail_action = "show-environment", .fail_error = case.command_error };
        defer boundary.commands.deinit();
        test_boundary = &boundary;
        defer test_boundary = null;
        try std.testing.expectError(case.expected, set(alloc, true));
        try std.testing.expectEqualStrings("systemctl --user show-environment\n", boundary.commands.written());
        try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io_mod.getIo(), ".config", .{}));
        if (case.settings) |data| {
            const persisted = try fixture.tmp.dir.readFileAlloc(io_mod.getIo(), ".reirin/settings.json", alloc, .limited(16 * 1024));
            defer alloc.free(persisted);
            try std.testing.expectEqualStrings(data, persisted);
        } else {
            try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io_mod.getIo(), ".reirin", .{}));
        }
        try std.testing.expect(messages.autostartFailure(case.expected) != .autostart_failed);
        try std.testing.expect(messages.autostartFailure(case.expected) != .not_supported);
    }
    try std.testing.expect(std.mem.find(u8, messages.text(.en, .autostart_user_manager_unavailable), "systemctl --user") != null);
}

test "systemd failed enable removes only the unit directories it created" {
    if (builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "systemd fixture requires Linux");
    const alloc = std.testing.allocator;
    for ([_]?[]const u8{ null, ".config", ".config/systemd", ".config/systemd/user" }) |existing| {
        var fixture: test_env.LeaseHome = undefined;
        try fixture.install(alloc);
        defer fixture.deinit(alloc);
        if (existing) |dir| try fixture.tmp.dir.createDirPath(io_mod.getIo(), dir);
        var boundary: TestBoundary = .{ .commands = .init(alloc), .fail_action = "enable" };
        defer boundary.commands.deinit();
        test_boundary = &boundary;
        defer test_boundary = null;
        try std.testing.expectError(error.SystemdEnableFailed, set(alloc, true));
        try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io_mod.getIo(), ".reirin", .{}));
        for ([_][]const u8{ ".config", ".config/systemd", ".config/systemd/user" }) |dir| {
            const kept = if (existing) |prior| std.mem.startsWith(u8, prior, dir) else false;
            if (kept) {
                try fixture.tmp.dir.access(io_mod.getIo(), dir, .{});
            } else {
                try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io_mod.getIo(), dir, .{}));
            }
        }
    }
}

test "systemd failed enable restores preexisting registration without disabling an enabled service" {
    try test_tier.requireSlow();
    if (builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "systemd fixture requires Linux");
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |was_enabled| {
        for ([_]bool{ false, true }) |settings_failure| {
            var fixture: test_env.LeaseHome = undefined;
            try fixture.install(alloc);
            defer fixture.deinit(alloc);
            try settings_store.writeDaemonAutostart(alloc, true);
            try fixture.tmp.dir.createDirPath(io_mod.getIo(), ".config/systemd/user");
            const original = "[Unit]\nDescription=An existing user registration\n";
            try fixture.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".config/systemd/user/" ++ unit_name, .data = original });
            var boundary: TestBoundary = .{
                .commands = .init(alloc),
                .state = if (was_enabled) "enabled" else "disabled",
                .fail_action = if (settings_failure) null else "enable",
                .fail_settings_enable = settings_failure,
            };
            defer boundary.commands.deinit();
            test_boundary = &boundary;
            defer test_boundary = null;
            try std.testing.expectError(if (settings_failure) error.AutostartSettingsWriteFailed else error.SystemdEnableFailed, set(alloc, true));
            try std.testing.expect(!try configuredEnabled(alloc));
            const restored = try fixture.tmp.dir.readFileAlloc(io_mod.getIo(), ".config/systemd/user/" ++ unit_name, alloc, .limited(16 * 1024));
            defer alloc.free(restored);
            try std.testing.expectEqualStrings(original, restored);
            try std.testing.expectEqual(was_enabled, std.mem.find(u8, boundary.commands.written(), "systemctl --user disable ") == null);
            const observed = try status(alloc);
            defer alloc.free(observed.unit_path);
            try std.testing.expectEqual(was_enabled, observed.enabled);
        }
    }
}

test "daemon autostart reports cleanup failure while still keeping its preference false" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "login file fixtures require Unix");
    const alloc = std.testing.allocator;
    var fixture: test_env.LeaseHome = undefined;
    try fixture.install(alloc);
    defer fixture.deinit(alloc);
    try settings_store.writeDaemonAutostart(alloc, true);
    var boundary: TestBoundary = .{ .commands = .init(alloc), .fail_settings_enable = true, .fail_settings_after_write = true, .fail_file_rollback = true };
    defer boundary.commands.deinit();
    test_boundary = &boundary;
    defer test_boundary = null;
    try std.testing.expectError(error.AutostartRollbackFailed, set(alloc, true));
    try std.testing.expect(!try configuredEnabled(alloc));
}

test "daemon autostart reports OS disablement and preserves preference on a failed disable" {
    if (builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "systemd fixture requires Linux");
    const alloc = std.testing.allocator;
    var fixture: test_env.LeaseHome = undefined;
    try fixture.install(alloc);
    defer fixture.deinit(alloc);
    var boundary: TestBoundary = .{ .commands = .init(alloc) };
    defer boundary.commands.deinit();
    test_boundary = &boundary;
    defer test_boundary = null;
    const enabled = try set(alloc, true);
    defer alloc.free(enabled.unit_path);
    boundary.code = 1;
    boundary.state = "disabled";
    const observed = try status(alloc);
    defer alloc.free(observed.unit_path);
    try std.testing.expect(!observed.enabled);
    try std.testing.expect(try configuredEnabled(alloc));
    try std.testing.expectError(error.AutostartCommandFailed, set(alloc, false));
    try std.testing.expect(try configuredEnabled(alloc));
    try fixture.tmp.dir.access(io_mod.getIo(), ".config/systemd/user/" ++ unit_name, .{});
}

test "daemon autostart rejects nonabsolute executables and unit injection before mutation" {
    try test_tier.requireSlow();
    if (builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "systemd fixture requires Linux");
    const alloc = std.testing.allocator;
    var fixture: test_env.LeaseHome = undefined;
    try fixture.install(alloc);
    defer fixture.deinit(alloc);
    var boundary: TestBoundary = .{ .commands = .init(alloc) };
    defer boundary.commands.deinit();
    test_boundary = &boundary;
    defer test_boundary = null;
    for ([_][]const u8{ "relative/reirin", "/opt/reirin\nExecStart=bad", "/opt/reirin\r", "/opt/reirin\x00tail" }) |invalid| {
        try settings_store.writeDaemonAutostart(alloc, true);
        boundary.executable_path = invalid;
        try std.testing.expectError(error.InvalidAutostartPath, set(alloc, true));
    }
    try std.testing.expectEqualStrings("", boundary.commands.written());
    try std.testing.expect(!try configuredEnabled(alloc));
    try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io_mod.getIo(), ".config/systemd/user/" ++ unit_name, .{}));
}

test "launchd autostart disables future launches without terminating the responding daemon" {
    if (builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "launchd fixture requires macOS");
    const alloc = std.testing.allocator;
    var fixture: test_env.LeaseHome = undefined;
    try fixture.install(alloc);
    defer fixture.deinit(alloc);
    var boundary: TestBoundary = .{ .commands = .init(alloc) };
    defer boundary.commands.deinit();
    test_boundary = &boundary;
    defer test_boundary = null;

    const enabled = try set(alloc, true);
    defer alloc.free(enabled.unit_path);
    try std.testing.expect(try configuredEnabled(alloc));
    try std.testing.expect(boundary.launchd_loaded);
    const plist = try test_env.readAbsoluteFile(alloc, enabled.unit_path, 16 * 1024);
    defer alloc.free(plist);
    try std.testing.expect(std.mem.find(u8, plist, "<string>/opt/Reirin &quot;app&quot;/$bin%/reirin\\daemon</string><string>daemon</string><string>run</string>") != null);
    const repeated = try set(alloc, true);
    defer alloc.free(repeated.unit_path);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, boundary.commands.written(), "/bin/launchctl bootstrap "));

    boundary.code = 1;
    try std.testing.expectError(error.AutostartCommandFailed, set(alloc, false));
    try std.testing.expect(try configuredEnabled(alloc));
    boundary.code = 0;
    const disabled = try set(alloc, false);
    defer alloc.free(disabled.unit_path);
    try std.testing.expect(!disabled.enabled);
    try std.testing.expect(!try configuredEnabled(alloc));
    try std.testing.expect(boundary.launchd_loaded);
    try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io_mod.getIo(), "Library/LaunchAgents/" ++ launchd_label ++ ".plist", .{}));
    const observed = try status(alloc);
    defer alloc.free(observed.unit_path);
    try std.testing.expect(!observed.enabled);
    try std.testing.expect(std.mem.find(u8, boundary.commands.written(), "/bin/launchctl disable gui/") != null);
    try std.testing.expect(std.mem.find(u8, boundary.commands.written(), "bootout") == null);
}

test "launchd autostart rolls back every failed enable stage and keeps its preference false" {
    try test_tier.requireSlow();
    if (builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "launchd fixture requires macOS");
    const alloc = std.testing.allocator;
    const Case = struct {
        action: ?[]const u8 = null,
        command_error: ?anyerror = null,
        write_failure: bool = false,
        settings_failure: bool = false,
        settings_after_write: bool = false,
        expected: anyerror,
    };
    for ([_]Case{
        .{ .action = "print", .command_error = error.FileNotFound, .expected = error.LaunchctlNotFound },
        .{ .action = "print", .expected = error.AutostartCommandFailed },
        .{ .write_failure = true, .expected = error.AutostartUnitWriteFailed },
        .{ .action = "enable", .command_error = error.FileNotFound, .expected = error.LaunchctlNotFound },
        .{ .action = "enable", .expected = error.LaunchdEnableFailed },
        .{ .action = "bootstrap", .command_error = error.FileNotFound, .expected = error.LaunchctlNotFound },
        .{ .action = "bootstrap", .expected = error.LaunchdBootstrapFailed },
        .{ .settings_failure = true, .expected = error.AutostartSettingsWriteFailed },
        .{ .settings_failure = true, .settings_after_write = true, .expected = error.AutostartSettingsWriteFailed },
    }) |case| {
        var fixture: test_env.LeaseHome = undefined;
        try fixture.install(alloc);
        defer fixture.deinit(alloc);
        try settings_store.writeDaemonAutostart(alloc, true);
        var boundary: TestBoundary = .{
            .commands = .init(alloc),
            .fail_action = case.action,
            .fail_error = case.command_error,
            .fail_unit_write = case.write_failure,
            .fail_settings_enable = case.settings_failure,
            .fail_settings_after_write = case.settings_after_write,
        };
        defer boundary.commands.deinit();
        test_boundary = &boundary;
        defer test_boundary = null;
        try std.testing.expectError(case.expected, set(alloc, true));
        try std.testing.expect(!try configuredEnabled(alloc));
        try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io_mod.getIo(), "Library/LaunchAgents/" ++ launchd_label ++ ".plist", .{}));
        try std.testing.expect(std.mem.find(u8, boundary.commands.written(), "bootout") == null);
        if (case.settings_failure) {
            try std.testing.expect(boundary.launchd_loaded);
            try std.testing.expect(boundary.launchd_disabled);
        }
    }
}

test "launchd failed enable restores an existing loaded registration without disabling or terminating it" {
    if (builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "launchd fixture requires macOS");
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |settings_failure| {
        var fixture: test_env.LeaseHome = undefined;
        try fixture.install(alloc);
        defer fixture.deinit(alloc);
        try fixture.tmp.dir.createDirPath(io_mod.getIo(), "Library/LaunchAgents");
        const original = "An existing LaunchAgent registration\n";
        try fixture.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "Library/LaunchAgents/" ++ launchd_label ++ ".plist", .data = original });
        var boundary: TestBoundary = .{
            .commands = .init(alloc),
            .launchd_loaded = true,
            .fail_action = if (settings_failure) null else "enable",
            .fail_settings_enable = settings_failure,
        };
        defer boundary.commands.deinit();
        test_boundary = &boundary;
        defer test_boundary = null;
        try std.testing.expectError(if (settings_failure) error.AutostartSettingsWriteFailed else error.LaunchdEnableFailed, set(alloc, true));
        try std.testing.expect(!try configuredEnabled(alloc));
        const restored = try fixture.tmp.dir.readFileAlloc(io_mod.getIo(), "Library/LaunchAgents/" ++ launchd_label ++ ".plist", alloc, .limited(16 * 1024));
        defer alloc.free(restored);
        try std.testing.expectEqualStrings(original, restored);
        try std.testing.expect(boundary.launchd_loaded);
        try std.testing.expect(!boundary.launchd_disabled);
        try std.testing.expect(std.mem.find(u8, boundary.commands.written(), "bootout") == null);
    }
}

test "Windows autostart removes partial Run writes at every failed enable stage" {
    try test_tier.requireSlow();
    if (builtin.os.tag != .windows) return test_tier.skip(.platform_unsupported, "Run registry fixture requires Windows");
    const alloc = std.testing.allocator;
    const Case = struct {
        action: ?[]const u8 = null,
        command_error: ?anyerror = null,
        partial_write: bool = false,
        settings_failure: bool = false,
        settings_after_write: bool = false,
        expected: anyerror,
    };
    for ([_]Case{
        .{ .action = "query", .command_error = error.FileNotFound, .expected = error.RegistryExecutableNotFound },
        .{ .action = "add", .command_error = error.FileNotFound, .expected = error.RegistryExecutableNotFound },
        .{ .action = "add", .expected = error.WindowsRunWriteFailed },
        .{ .action = "add", .partial_write = true, .expected = error.WindowsRunWriteFailed },
        .{ .settings_failure = true, .expected = error.AutostartSettingsWriteFailed },
        .{ .settings_failure = true, .settings_after_write = true, .expected = error.AutostartSettingsWriteFailed },
    }) |case| {
        var fixture: test_env.LeaseHome = undefined;
        try fixture.install(alloc);
        defer fixture.deinit(alloc);
        try fixture.environ.put("SystemRoot", "C:\\Windows");
        try settings_store.writeDaemonAutostart(alloc, true);
        var boundary: TestBoundary = .{
            .commands = .init(alloc),
            .executable_path = "C:\\Program Files\\Reirin\\reirin.exe",
            .fail_action = case.action,
            .fail_error = case.command_error,
            .partial_registry_write = case.partial_write,
            .fail_settings_enable = case.settings_failure,
            .fail_settings_after_write = case.settings_after_write,
        };
        defer boundary.commands.deinit();
        test_boundary = &boundary;
        defer test_boundary = null;
        try std.testing.expectError(case.expected, set(alloc, true));
        try std.testing.expect(!try configuredEnabled(alloc));
        try std.testing.expect(!boundary.windows_registered);
    }
}

test "Windows failed enable preserves unrelated and already correct Run values" {
    if (builtin.os.tag != .windows) return test_tier.skip(.platform_unsupported, "Run registry fixture requires Windows");
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |already_correct| {
        var fixture: test_env.LeaseHome = undefined;
        try fixture.install(alloc);
        defer fixture.deinit(alloc);
        try fixture.environ.put("SystemRoot", "C:\\Windows");
        const original = if (already_correct) "\"C:\\Reirin\\reirin.exe\" daemon run" else "Unrelated application";
        var boundary: TestBoundary = .{
            .commands = .init(alloc),
            .executable_path = "C:\\Reirin\\reirin.exe",
            .windows_value = original,
            .fail_settings_enable = true,
        };
        defer boundary.commands.deinit();
        test_boundary = &boundary;
        defer test_boundary = null;
        try std.testing.expectError(if (already_correct) error.AutostartSettingsWriteFailed else error.AutostartRegistrationConflict, set(alloc, true));
        try std.testing.expect(!try configuredEnabled(alloc));
        try std.testing.expectEqualStrings(original, boundary.windows_value.?);
        try std.testing.expect(std.mem.find(u8, boundary.commands.written(), " add ") == null);
        try std.testing.expect(std.mem.find(u8, boundary.commands.written(), " delete ") == null);
    }
}

test "Windows failed enable preserves existing Run values with other registry types" {
    if (builtin.os.tag != .windows) return test_tier.skip(.platform_unsupported, "Run registry fixture requires Windows");
    const alloc = std.testing.allocator;
    var fixture: test_env.LeaseHome = undefined;
    try fixture.install(alloc);
    defer fixture.deinit(alloc);
    try fixture.environ.put("SystemRoot", "C:\\Windows");
    const original = "\"C:\\Reirin\\reirin.exe\" daemon run";
    var boundary: TestBoundary = .{
        .commands = .init(alloc),
        .executable_path = "C:\\Reirin\\reirin.exe",
        .windows_value = original,
        .windows_value_type = 2, // REG_EXPAND_SZ is not our REG_SZ registration.
    };
    defer boundary.commands.deinit();
    test_boundary = &boundary;
    defer test_boundary = null;
    try std.testing.expectError(error.AutostartRegistrationConflict, set(alloc, true));
    try std.testing.expect(!try configuredEnabled(alloc));
    try std.testing.expectEqualStrings(original, boundary.windows_value.?);
    try std.testing.expectEqual(@as(u32, 2), boundary.windows_value_type);
    try std.testing.expect(std.mem.find(u8, boundary.commands.written(), " add ") == null);
    try std.testing.expect(std.mem.find(u8, boundary.commands.written(), " delete ") == null);
}

test "Windows autostart reports registry rollback failures and still clears its preference" {
    try test_tier.requireSlow();
    if (builtin.os.tag != .windows) return test_tier.skip(.platform_unsupported, "Run registry fixture requires Windows");
    const alloc = std.testing.allocator;
    for ([_]?anyerror{ null, error.FileNotFound }) |command_error| {
        var fixture: test_env.LeaseHome = undefined;
        try fixture.install(alloc);
        defer fixture.deinit(alloc);
        try fixture.environ.put("SystemRoot", "C:\\Windows");
        var boundary: TestBoundary = .{
            .commands = .init(alloc),
            .executable_path = "C:\\Reirin\\reirin.exe",
            .fail_action = "delete",
            .fail_error = command_error,
            .fail_settings_enable = true,
            .fail_settings_after_write = true,
        };
        defer boundary.commands.deinit();
        test_boundary = &boundary;
        defer test_boundary = null;
        try std.testing.expectError(error.AutostartRollbackFailed, set(alloc, true));
        try std.testing.expect(!try configuredEnabled(alloc));
        try std.testing.expect(boundary.windows_registered);
    }
}

test "Windows autostart reuses Unicode Run values and removes only its own registration" {
    if (builtin.os.tag != .windows) return test_tier.skip(.platform_unsupported, "Run registry fixture requires Windows");
    const alloc = std.testing.allocator;
    var fixture: test_env.LeaseHome = undefined;
    try fixture.install(alloc);
    defer fixture.deinit(alloc);
    try fixture.environ.put("SystemRoot", "C:\\Windows");
    var boundary: TestBoundary = .{ .commands = .init(alloc), .executable_path = "C:\\令和\\reirin.exe" };
    defer boundary.commands.deinit();
    test_boundary = &boundary;
    defer test_boundary = null;
    const enabled = try set(alloc, true);
    defer alloc.free(enabled.unit_path);
    try std.testing.expect(enabled.enabled);
    const repeated = try set(alloc, true);
    defer alloc.free(repeated.unit_path);
    try std.testing.expect(repeated.enabled);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, boundary.commands.written(), " add "));
    const disabled = try set(alloc, false);
    defer alloc.free(disabled.unit_path);
    try std.testing.expect(!disabled.enabled);
    try std.testing.expect(!boundary.windows_registered);
    try std.testing.expect(!try configuredEnabled(alloc));
}

const TestBoundary = struct {
    commands: std.Io.Writer.Allocating,
    code: u8 = 0,
    state: []const u8 = "enabled",
    executable_path: []const u8 = "/opt/Reirin \"app\"/$bin%/reirin\\daemon",
    launchd_loaded: bool = false,
    launchd_disabled: bool = false,
    fail_action: ?[]const u8 = null,
    fail_error: ?anyerror = null,
    fail_unit_write: bool = false,
    fail_settings_enable: bool = false,
    fail_settings_after_write: bool = false,
    fail_file_rollback: bool = false,
    partial_registry_write: bool = false,
    windows_registered: bool = false,
    windows_value: ?[]const u8 = null,
    windows_value_type: u32 = 1,
    run_data: [4096]u8 = undefined,
    run_len: usize = 0,

    fn command(self: *TestBoundary, alloc: Allocator, argv: []const []const u8) !CommandResult {
        if (argv.len < 3) return error.UnexpectedAutostartCommand;
        for (argv, 0..) |arg, index| {
            if (index != 0) try self.commands.writer.writeByte(' ');
            try self.commands.writer.writeAll(arg);
        }
        try self.commands.writer.writeByte('\n');
        const action = if (std.mem.eql(u8, argv[0], "systemctl")) argv[2] else argv[1];
        const fail = if (self.fail_action) |selected| std.mem.eql(u8, action, selected) else false;
        if (fail) {
            if (self.fail_error) |err| return err;
        }
        var code: u8 = if (fail) 1 else self.code;
        var stdout: []const u8 = "";
        var owned_stdout: ?[]u8 = null;
        defer if (owned_stdout) |data| alloc.free(data);
        if (std.mem.eql(u8, argv[0], "systemctl")) {
            if (!std.mem.eql(u8, argv[1], "--user")) return error.UnexpectedAutostartCommand;
            if (std.mem.eql(u8, action, "is-enabled")) {
                stdout = self.state;
            } else if (std.mem.eql(u8, action, "enable")) {
                if (code == 0) self.state = "enabled";
            } else if (std.mem.eql(u8, action, "disable")) {
                if (code == 0) self.state = "disabled";
            } else if (!std.mem.eql(u8, action, "daemon-reload") and !std.mem.eql(u8, action, "show-environment")) return error.UnexpectedAutostartCommand;
        } else if (std.mem.eql(u8, argv[0], "/bin/launchctl")) {
            if (std.mem.eql(u8, action, "print")) {
                if (code == 0 and !self.launchd_loaded) code = 113;
            } else if (std.mem.eql(u8, action, "bootstrap")) {
                if (code == 0) self.launchd_loaded = true;
            } else if (std.mem.eql(u8, action, "enable")) {
                if (code == 0) self.launchd_disabled = false;
            } else if (std.mem.eql(u8, action, "disable")) {
                if (code == 0) self.launchd_disabled = true;
            } else return error.UnexpectedAutostartCommand;
        } else if (std.mem.eql(u8, std.fs.path.basename(argv[0]), "reg.exe")) {
            if (std.mem.eql(u8, action, "query")) {
                if (code == 0) {
                    if (self.windows_value orelse (if (self.windows_registered) self.run_data[0..self.run_len] else null)) |value| {
                        owned_stdout = try std.fmt.allocPrint(alloc, "{s}\r\n    " ++ run_value ++ "    REG_SZ    {s}\r\n", .{ run_key, value });
                        stdout = owned_stdout.?;
                    } else code = 1;
                }
            } else if (std.mem.eql(u8, action, "add")) {
                if (code == 0 or self.partial_registry_write) {
                    if (argv[8].len > self.run_data.len) return error.UnexpectedAutostartCommand;
                    @memcpy(self.run_data[0..argv[8].len], argv[8]);
                    self.run_len = argv[8].len;
                    self.windows_registered = true;
                    self.windows_value = null;
                }
            } else if (std.mem.eql(u8, action, "delete")) {
                if (code == 0) {
                    self.windows_registered = false;
                    self.windows_value = null;
                }
            } else return error.UnexpectedAutostartCommand;
        } else return error.UnexpectedAutostartCommand;
        return .{ .code = code, .stdout = try alloc.dupe(u8, stdout) };
    }
};
