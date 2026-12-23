const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const io_mod = @import("../shared/io.zig");
const builtin = @import("builtin");
const contracts = @import("contracts.zig");
const command_environment = @import("../execution/command_environment.zig");

const Allocator = std.mem.Allocator;

pub const ResolveError = error{
    MissingLoginShell,
    RelativeShellPath,
    UnsupportedShell,
};

pub const Profile = command_environment.Profile;
pub const Environment = command_environment.Environment;

const ShellKind = enum { bash, zsh };

fn shellKind(path: []const u8) ?ShellKind {
    const basename = std.fs.path.basename(path);
    if (std.mem.eql(u8, basename, "bash")) return .bash;
    if (std.mem.eql(u8, basename, "zsh")) return .zsh;
    return null;
}

fn fallbackLoginShell() []const u8 {
    return if (builtin.os.tag == .macos) "/bin/zsh" else "/bin/bash";
}

fn supportedLoginShell(configured_login_shell: ?[]const u8) ResolveError![]const u8 {
    const path = configured_login_shell orelse return error.MissingLoginShell;
    if (!std.fs.path.isAbsolute(path)) return error.RelativeShellPath;
    if (shellKind(path) != null) return path;
    return fallbackLoginShell();
}

pub const Invocation = struct {
    path: []const u8,
    values: [6][]const u8 = @splat(""),
    len: usize = 0,

    pub fn argv(self: *const Invocation) []const []const u8 {
        return self.values[0..self.len];
    }

    fn append(self: *Invocation, value: []const u8) void {
        self.values[self.len] = value;
        self.len += 1;
    }

    pub fn setCommand(self: *Invocation, command: []const u8) void {
        self.append("-c");
        self.append(command);
    }
};

pub fn resolve(
    configured_login_shell: ?[]const u8,
    shell: contracts.ShellSpec,
) ResolveError!Invocation {
    const Selection = struct {
        path: []const u8,
        clean_start: bool,
    };
    const selection: Selection = switch (shell) {
        .user_login => .{
            .path = try supportedLoginShell(configured_login_shell),
            .clean_start = false,
        },
        .executable => |value| .{
            .path = value.path,
            .clean_start = value.clean_start,
        },
    };
    if (!std.fs.path.isAbsolute(selection.path)) {
        return error.RelativeShellPath;
    }

    const kind = shellKind(selection.path) orelse return error.UnsupportedShell;

    var result = Invocation{ .path = selection.path };
    result.append(selection.path);
    switch (kind) {
        .bash => {
            if (selection.clean_start) {
                result.append("--noprofile");
                result.append("--norc");
            } else {
                result.append("--login");
            }
            result.append("-i");
        },
        .zsh => {
            if (selection.clean_start) {
                result.append("-f");
            } else {
                result.append("-l");
            }
            result.append("-i");
        },
    }
    return result;
}

pub fn configuredLoginShellInto(buffer: []u8) ?[]const u8 {
    if (comptime !builtin.link_libc or builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        return null;
    }
    var entry: std.c.passwd = undefined;
    var scratch: [4096]u8 = undefined;
    var found: ?*std.c.passwd = null;
    if (std.c.getpwuid_r(
        std.c.getuid(),
        &entry,
        &scratch,
        scratch.len,
        &found,
    ) != 0) return null;
    const record = found orelse return null;
    const shell_ptr = record.shell orelse return null;
    const shell = std.mem.span(shell_ptr);
    if (shell.len == 0 or shell.len > buffer.len) return null;
    @memcpy(buffer[0..shell.len], shell);
    return buffer[0..shell.len];
}

/// Returns an environment whose shell path is owned by the caller. Windows
/// profiles retain their identity but both run PowerShell without profiles.
pub fn environment(
    alloc: Allocator,
    configured_login_shell: ?[]const u8,
    profile: ?Profile,
) !Environment {
    const selected = profile orelse .user;
    if (builtin.os.tag == .windows) {
        const path = try windowsPowerShell(alloc);
        return switch (selected) {
            .clean => .{ .clean = path },
            .user => .{ .user = path },
        };
    }
    const path = try supportedLoginShell(configured_login_shell);
    return switch (selected) {
        .clean => .{ .clean = try mem_utils.dupe(alloc, path) },
        .user => .{ .user = try mem_utils.dupe(alloc, path) },
    };
}

fn windowsPowerShell(alloc: Allocator) ![]const u8 {
    if (io_mod.getenv("PATH")) |path| {
        var directories = std.mem.splitScalar(u8, path, ';');
        while (directories.next()) |entry| {
            const directory = std.mem.trim(u8, entry, "\"");
            if (directory.len == 0) continue;
            const executable = try std.fs.path.join(alloc, &.{ directory, "pwsh.exe" });
            defer alloc.free(executable);
            std.Io.Dir.cwd().access(io_mod.getIo(), executable, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            return io_mod.realpathAlloc(alloc, executable);
        }
    }
    const system_root = io_mod.getenv("SystemRoot") orelse return error.MissingSystemRoot;
    if (system_root.len == 0) return error.MissingSystemRoot;
    if (!std.fs.path.isAbsolute(system_root)) return error.RelativeShellPath;
    const executable = try std.fs.path.join(alloc, &.{ system_root, "System32", "WindowsPowerShell", "v1.0", "powershell.exe" });
    defer alloc.free(executable);
    try std.Io.Dir.cwd().access(io_mod.getIo(), executable, .{});
    return io_mod.realpathAlloc(alloc, executable);
}

pub fn environmentForShellSpec(
    alloc: Allocator,
    configured_login_shell: ?[]const u8,
    shell: contracts.ShellSpec,
) (ResolveError || Allocator.Error)!Environment {
    const invocation = try resolve(configured_login_shell, shell);
    return switch (shell) {
        .user_login => .{ .user = try mem_utils.dupe(alloc, invocation.path) },
        .executable => |value| if (value.clean_start)
            .{ .clean = try mem_utils.dupe(alloc, invocation.path) }
        else
            .{ .user = try mem_utils.dupe(alloc, invocation.path) },
    };
}

pub fn profileShell(
    alloc: Allocator,
    configured_login_shell: ?[]const u8,
    profile: Profile,
) (ResolveError || Allocator.Error)!contracts.ShellSpec {
    return switch (profile) {
        .clean => blk: {
            const path = try supportedLoginShell(configured_login_shell);
            break :blk .{ .executable = .{
                .path = try mem_utils.dupe(alloc, path),
                .clean_start = true,
            } };
        },
        .user => blk: {
            const configured = configured_login_shell orelse
                break :blk .user_login;
            const path = try supportedLoginShell(configured);
            if (std.mem.eql(u8, path, configured)) break :blk .user_login;
            break :blk .{ .executable = .{
                .path = try mem_utils.dupe(alloc, path),
            } };
        },
    };
}

const captured_zsh_user_prelude = "\\builtin trap - TERM; ";

/// Borrows the environment path and allocates any required script in alloc.
pub fn capturedInvocation(
    alloc: Allocator,
    environment_value: Environment,
    command: []const u8,
) (ResolveError || Allocator.Error)!Invocation {
    if (builtin.os.tag == .windows) {
        const path = switch (environment_value) {
            .clean, .user => |shell_path| shell_path,
            .legacy, .workspace_clean => return error.UnsupportedShell,
        };
        if (!std.fs.path.isAbsolute(path)) return error.RelativeShellPath;
        const script = try windowsPowerShellCommand(alloc, command);
        return .{
            .path = path,
            .values = .{ path, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", script },
            .len = 6,
        };
    }
    switch (environment_value) {
        .legacy, .workspace_clean => return error.UnsupportedShell,
        .clean => |path| {
            var invocation = try resolve(null, .{ .executable = .{
                .path = path,
                .clean_start = true,
            } });
            removeInteractiveFlag(&invocation);
            invocation.setCommand(command);
            return invocation;
        },
        .user => |path| {
            var invocation = try resolve(path, .user_login);
            if (std.mem.eql(u8, std.fs.path.basename(path), "bash")) {
                removeInteractiveFlag(&invocation);
                invocation.append("-O");
                invocation.append("expand_aliases");
            }
            const effective_command = if (shellKind(path) == .zsh)
                try std.mem.concat(alloc, u8, &.{ captured_zsh_user_prelude, command })
            else
                command;
            invocation.setCommand(effective_command);
            return invocation;
        },
    }
}

fn windowsPowerShellCommand(alloc: Allocator, command: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(alloc, u8, &.{
        "[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false\n" ++
            "$OutputEncoding = [Console]::OutputEncoding\n" ++
            "$global:LASTEXITCODE = 0\n",
        command,
        "\n\nif (-not $?) { if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; exit 1 }\nexit 0",
    });
}

fn removeInteractiveFlag(invocation: *Invocation) void {
    std.debug.assert(invocation.len > 0);
    std.debug.assert(std.mem.eql(u8, invocation.values[invocation.len - 1], "-i"));
    invocation.len -= 1;
}

pub fn buildBootstrap(
    alloc: Allocator,
    executable: []const u8,
    control_path: []const u8,
    nonce: []const u8,
    command_path: ?[]const u8,
) Allocator.Error![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(alloc);

    try output.appendSlice(alloc, "set +x; ");
    if (command_path) |path| {
        try output.appendSlice(alloc, "reirin_terminal_command=$(< ");
        try appendShellWord(&output, alloc, path);
        try output.appendSlice(alloc, ") || exit 125; ");
    }
    try appendMarker(&output, alloc, executable, control_path, nonce, "shell-ready");
    if (command_path) |_| {
        try output.appendSlice(alloc, " || exit 125; ");
        try appendMarker(
            &output,
            alloc,
            executable,
            control_path,
            nonce,
            "command-started",
        );
        try output.appendSlice(
            alloc,
            " || exit 125; builtin eval -- \"$reirin_terminal_command\"; " ++
                "reirin_terminal_status=$?; exit \"$reirin_terminal_status\"\n",
        );
    } else {
        try output.appendSlice(alloc, " || exit 125\n");
    }
    return output.toOwnedSlice(alloc);
}

pub fn buildSourceCommand(
    alloc: Allocator,
    bootstrap_path: []const u8,
) Allocator.Error![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(alloc);
    try output.appendSlice(alloc, ". ");
    try appendShellWord(&output, alloc, bootstrap_path);
    try output.append(alloc, '\n');
    return output.toOwnedSlice(alloc);
}

fn appendMarker(
    output: *std.ArrayList(u8),
    alloc: Allocator,
    executable: []const u8,
    control_path: []const u8,
    nonce: []const u8,
    event: []const u8,
) Allocator.Error!void {
    try appendShellWord(output, alloc, executable);
    inline for (.{
        "--reirin-internal-terminal-control",
        control_path,
        nonce,
        event,
    }) |word| {
        try output.append(alloc, ' ');
        try appendShellWord(output, alloc, word);
    }
}

fn appendShellWord(
    output: *std.ArrayList(u8),
    alloc: Allocator,
    word: []const u8,
) Allocator.Error!void {
    try output.append(alloc, '\'');
    for (word) |byte| {
        if (byte == '\'') {
            try output.appendSlice(alloc, "'\"'\"'");
        } else {
            try output.append(alloc, byte);
        }
    }
    try output.append(alloc, '\'');
}

test "resolver rejects missing relative and unsupported shells" {
    try std.testing.expectError(
        error.MissingLoginShell,
        resolve(null, .user_login),
    );
    try std.testing.expectError(
        error.RelativeShellPath,
        resolve(null, .{ .executable = .{ .path = "zsh" } }),
    );
    try std.testing.expectError(
        error.UnsupportedShell,
        resolve(null, .{ .executable = .{ .path = "/bin/fish" } }),
    );
}

test "captured clean invocation uses an unprofiled shell with the command as one argv word" {
    if (builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "requires POSIX shell invocation");
    const invocation = try capturedInvocation(std.testing.allocator, .{ .clean = "/bin/zsh" }, "printf '%s' ok");
    try std.testing.expectEqualStrings("/bin/zsh", invocation.path);
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "/bin/zsh", "-f", "-c", "printf '%s' ok" },
        invocation.argv(),
    );
}

test "unsupported login shell profiles fall back for captured and persistent execution" {
    if (builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "requires POSIX shell profiles");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fallback = fallbackLoginShell();
    const user_environment = try environment(arena, "/opt/homebrew/bin/fish", .user);
    const clean_environment = try environment(arena, "/opt/homebrew/bin/fish", .clean);
    try std.testing.expect(user_environment.eql(.{ .user = fallback }));
    try std.testing.expect(clean_environment.eql(.{ .clean = fallback }));

    const user_invocation = try capturedInvocation(arena, user_environment, "printf user");
    const clean_invocation = try capturedInvocation(arena, clean_environment, "printf clean");
    try std.testing.expectEqualStrings(fallback, user_invocation.path);
    try std.testing.expectEqualStrings(fallback, clean_invocation.path);

    try std.testing.expectEqualStrings(
        fallback,
        (try profileShell(arena, "/opt/homebrew/bin/fish", .user)).executable.path,
    );
    try std.testing.expectEqualStrings(
        fallback,
        (try profileShell(arena, "/opt/homebrew/bin/fish", .clean)).executable.path,
    );
}

test "captured Windows invocation rejects unsupported and relative shells" {
    if (builtin.os.tag != .windows) return test_tier.skip(.platform_unsupported, "requires Windows shell invocation");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const command = "Write-Output 'hello 世界'\n# trailing comment";
    try std.testing.expectError(error.UnsupportedShell, capturedInvocation(arena, .legacy, command));
    try std.testing.expectError(error.UnsupportedShell, capturedInvocation(arena, .workspace_clean, command));
    try std.testing.expectError(error.RelativeShellPath, capturedInvocation(arena, .{ .user = "pwsh.exe" }, command));
}

test "Windows environments prefer first PATH pwsh and bind its absolute identity" {
    if (builtin.os.tag != .windows) return test_tier.skip(.platform_unsupported, "requires Windows command environment");
    const test_env = @import("../shared/test_env.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try test_env.writeTempFileRealpath(arena, &tmp, "first shell/pwsh.exe", "");
    const second = try test_env.writeTempFileRealpath(arena, &tmp, "second shell/pwsh.exe", "");
    _ = try test_env.writeTempFileRealpath(arena, &tmp, "system root/System32/WindowsPowerShell/v1.0/powershell.exe", "");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const cwd = try io_mod.dirRealpathAlloc(arena, std.Io.Dir.cwd(), ".");
    const relative_first = try std.fs.path.relative(arena, cwd, std.fs.path.dirname(first).?);
    try std.testing.expect(!std.fs.path.isAbsolute(relative_first));
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    const previous = io_mod.environMap() orelse try test_env.stableEmptyTestEnviron();
    defer io_mod.setEnvironMap(previous);
    try environ.put("PATH", try std.fmt.allocPrint(arena, ";\"{s}\\missing\";\"{s}\";\"{s}\";", .{ root, relative_first, std.fs.path.dirname(second).? }));
    try environ.put("SystemRoot", try std.fs.path.join(arena, &.{ root, "system root" }));
    io_mod.setEnvironMap(&environ);

    const user = try environment(arena, null, null);
    const clean = try environment(arena, "/bin/bash", .clean);
    try std.testing.expect(user.eql(.{ .user = first }));
    try std.testing.expect(clean.eql(.{ .clean = first }));
    try std.testing.expect(!user.eql(clean));
    try std.testing.expect(std.fs.path.isAbsolute(user.user));

    try environ.put("PATH", std.fs.path.dirname(second).?);
    try environ.put("SystemRoot", "");
    try std.testing.expect((try environment(arena, null, .user)).eql(.{ .user = second }));
    const invocation = try capturedInvocation(arena, user, "Write-Output bound");
    try std.testing.expectEqualStrings(first, invocation.path);
    try std.testing.expectEqualStrings(first, invocation.argv()[0]);
}

test "Windows environments fall back only to absolute SystemRoot PowerShell" {
    if (builtin.os.tag != .windows) return test_tier.skip(.platform_unsupported, "requires Windows command environment");
    const test_env = @import("../shared/test_env.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const expected = try test_env.writeTempFileRealpath(arena, &tmp, "System32/WindowsPowerShell/v1.0/powershell.exe", "");
    const other = try test_env.writeTempFileRealpath(arena, &tmp, "bin/powershell.exe", "");
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    const previous = io_mod.environMap() orelse try test_env.stableEmptyTestEnviron();
    defer io_mod.setEnvironMap(previous);
    try environ.put("SystemRoot", root);
    io_mod.setEnvironMap(&environ);

    try std.testing.expect((try environment(arena, null, null)).eql(.{ .user = expected }));
    try environ.put("PATH", std.fs.path.dirname(other).?);
    try std.testing.expect((try environment(arena, null, .clean)).eql(.{ .clean = expected }));
    try std.testing.expect((try environment(arena, "ignored", .user)).eql(.{ .user = expected }));
}

test "Windows environment resolution propagates missing and invalid SystemRoot" {
    if (builtin.os.tag != .windows) return test_tier.skip(.platform_unsupported, "requires Windows command environment");
    const test_env = @import("../shared/test_env.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    const previous = io_mod.environMap() orelse try test_env.stableEmptyTestEnviron();
    defer io_mod.setEnvironMap(previous);
    io_mod.setEnvironMap(&environ);

    try std.testing.expectError(error.MissingSystemRoot, environment(arena, null, null));
    try environ.put("PATH", "");
    try environ.put("SystemRoot", "");
    try std.testing.expectError(error.MissingSystemRoot, environment(arena, null, .clean));
    try environ.put("SystemRoot", "relative-windows");
    try std.testing.expectError(error.RelativeShellPath, environment(arena, null, .user));
    try environ.put("SystemRoot", root);
    try std.testing.expectError(error.FileNotFound, environment(arena, null, .user));
}

test "bootstrap quotes private paths" {
    const commandless = try buildBootstrap(
        std.testing.allocator,
        "/tmp/reirin'bin",
        "/tmp/control",
        "nonce",
        null,
    );
    defer std.testing.allocator.free(commandless);
    try std.testing.expectEqualStrings(
        "set +x; '/tmp/reirin'\"'\"'bin' '--reirin-internal-terminal-control' " ++
            "'/tmp/control' 'nonce' 'shell-ready' || exit 125\n",
        commandless,
    );

    const source = try buildSourceCommand(
        std.testing.allocator,
        "/tmp/bootstrap'file",
    );
    defer std.testing.allocator.free(source);
    try std.testing.expectEqualStrings(
        ". '/tmp/bootstrap'\"'\"'file'\n",
        source,
    );
}

fn checkBootstrapAllocationFailures(alloc: Allocator) !void {
    const bootstrap = try buildBootstrap(
        alloc,
        "/tmp/reirin",
        "/tmp/control",
        "nonce",
        "/tmp/command",
    );
    defer mem_utils.free(alloc, bootstrap);
    const source = try buildSourceCommand(alloc, "/tmp/bootstrap");
    defer mem_utils.free(alloc, source);
}

test "bootstrap construction cleans every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkBootstrapAllocationFailures,
        .{},
    );
}
